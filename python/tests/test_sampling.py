"""Trace sampling, with a request that had an error always going whole. Only runs with the ``tracing``
extra."""

from __future__ import annotations

import io
import os
import threading
import unittest
import urllib.error
import urllib.request
from typing import Any
from unittest import mock
from wsgiref.simple_server import WSGIRequestHandler, make_server

from fita import Client

from .fake_ingest import FakeIngest
from .support import Integration, attrs
from .test_client import KEY
from .test_contract import cases, read

try:
    import opentelemetry.sdk  # noqa: F401

    HAS_OTEL = True
except ImportError:
    HAS_OTEL = False


class Quiet(WSGIRequestHandler):
    def log_message(self, *args: Any) -> None:
        pass


@unittest.skipUnless(HAS_OTEL, "without the tracing extra")
class TailSampling(Integration):
    options = {"sample_rate": 0, "trace_propagation_targets": ["127.0.0.1"]}

    def serve(self) -> str:
        from opentelemetry import trace

        import fita.tracing

        c = self.client
        tracer = trace.get_tracer("test")

        def app(environ: dict[str, Any], start_response: Any) -> list[bytes]:
            with tracer.start_as_current_span("query"):
                c.info("inside", path=environ["PATH_INFO"])
            if environ["PATH_INFO"] == "/error":
                try:
                    raise ConnectionError("gateway down")
                except ConnectionError as err:
                    c.capture_error(err)
                start_response("502 Bad Gateway", [])
            else:
                start_response("200 OK", [])
            return [b"ok"]

        server = make_server("127.0.0.1", 0, fita.tracing.wsgi(app), handler_class=Quiet)
        threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        return f"http://127.0.0.1:{server.server_address[1]}"

    def call(self, url: str) -> int:
        try:
            with urllib.request.urlopen(url, timeout=5) as response:
                return int(response.status)
        except urllib.error.HTTPError as error:
            error.close()
            return int(error.code)

    def test_with_rate_zero_the_request_with_error_arrives_whole_and_the_other_does_not(self) -> None:
        self.start_tracing()
        url = self.serve()
        self.assertEqual(self.call(f"{url}/ok"), 200)
        self.assertEqual(self.call(f"{url}/error"), 502)
        spans = self.spans()
        # the one with an error: the client (the root, from this process), the server and the inner span
        names = sorted((s["kind"], s["name"]) for s in spans)
        self.assertEqual(names, [(1, "query"), (2, "GET"), (3, "GET")])
        self.assertEqual(len({s["traceId"] for s in spans}), 1)
        server = next(s for s in spans if s["kind"] == 2)
        self.assertEqual(attrs(server)["url.path"], "/error")
        # the logs of both requests carry their trace, even the one that was not sent
        logs = {log["path"]: log for log in self.logs()}
        log_ok, log_error = logs["/ok"], logs["/error"]
        self.assertEqual(log_error["trace_id"], server["traceId"])
        self.assertNotEqual(log_ok["trace_id"], server["traceId"])

    def test_rate_one_sends_everything_right_away(self) -> None:
        self.client._config.sample_rate = 1.0  # type: ignore[union-attr]
        self.start_tracing()
        url = self.serve()
        self.call(f"{url}/ok")
        self.assertEqual(len([s for s in self.spans() if s["kind"] == 2]), 1)

    def test_the_init_wins_over_start_and_the_environment_wins_over_both(self) -> None:
        from fita import _otel_sampling

        self.start_tracing(sample_rate=1)
        rate = _otel_sampling.rate_source(1)
        self.assertEqual(rate(), 0.0)
        with mock.patch.dict(os.environ, {"FITA_SAMPLE_RATE": "1"}):
            self.assertEqual(_otel_sampling.rate_source(0.5)(), 1.0)

    def test_a_trace_that_passes_the_span_ceiling_follows_the_draw_and_warns_once(self) -> None:
        from opentelemetry import trace

        from fita import _otel_processor

        self.start_tracing()
        tracer = trace.get_tracer("test")
        with mock.patch.object(_otel_processor, "HELD_SPANS", 3):
            for _ in range(2):
                with tracer.start_as_current_span("root") as root:
                    for i in range(5):
                        with tracer.start_as_current_span(f"child {i}"):
                            pass
                    root.set_status(trace.Status(trace.StatusCode.ERROR))
        self.assertEqual(self.spans(), [])
        self.assertEqual(self.stderr.getvalue().count("went over 3 spans"), 1)

    def test_too_many_traces_waiting_drops_the_oldest(self) -> None:
        from opentelemetry import trace

        from fita import _otel_processor

        self.start_tracing()
        tracer = trace.get_tracer("test")
        with mock.patch.object(_otel_processor, "HELD_TRACES", 2):
            roots = [tracer.start_span(f"root {i}") for i in range(3)]
            children = []
            for root in roots:
                ctx = trace.set_span_in_context(root)
                children.append(tracer.start_span("child", context=ctx))
            for child in children:
                child.end()
            for root in roots:
                root.set_status(trace.Status(trace.StatusCode.ERROR))
                root.end()
        # the first one, with no error so far, left memory; the other two waited for the error and went whole
        sent = sorted(s["name"] for s in self.spans())
        self.assertEqual(sent, ["child", "child", "root 1", "root 2"])
        self.assertIn("more than 2 unsampled traces", self.stderr.getvalue())

    def test_a_trace_that_waits_too_long_is_dropped(self) -> None:
        from opentelemetry import trace

        from fita import _otel_processor

        self.start_tracing()
        tracer = trace.get_tracer("test")
        clock = [1000.0]
        with mock.patch.object(_otel_processor.time, "monotonic", lambda: clock[0]):
            root = tracer.start_span("root")
            child = tracer.start_span("child", context=trace.set_span_in_context(root))
            child.end()
            clock[0] += _otel_processor.HELD_SECONDS + 1
            other = tracer.start_span("other")
            inner = tracer.start_span("inside", context=trace.set_span_in_context(other))
            inner.end()
            root.set_status(trace.Status(trace.StatusCode.ERROR))
            root.end()
            other.end()
        self.assertEqual(self.spans(), [])
        self.assertIn("more than 60 s", self.stderr.getvalue())

    def test_the_sampled_mark_from_outside_does_not_decide(self) -> None:
        from opentelemetry import propagate, trace

        self.start_tracing()
        tracer = trace.get_tracer("test")
        # browsers and phones send every traceparent marked: with a fraction of 0, it does not become a trace
        marked = propagate.extract({"traceparent": "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01"})
        with tracer.start_as_current_span("from outside", context=marked) as span:
            self.assertTrue(span.is_recording())
            self.assertFalse(span.get_span_context().trace_flags.sampled)
        self.assertEqual(self.spans(), [])

    def test_the_child_of_a_local_parent_follows_it(self) -> None:
        from opentelemetry import trace
        from opentelemetry.sdk.trace.sampling import Decision
        from opentelemetry.trace import NonRecordingSpan, SpanContext, TraceFlags

        from fita import _otel_sampling

        sampler = _otel_sampling.FitaSampler(lambda: 0.0)
        trace_id = int("0af7651916cd43dd8448eb211c80319c", 16)
        for flags, decision in [
            (TraceFlags.SAMPLED, Decision.RECORD_AND_SAMPLE),
            (TraceFlags.DEFAULT, Decision.RECORD_ONLY),
        ]:
            parent = SpanContext(trace_id, 0xB7AD6B7169203331, is_remote=False, trace_flags=TraceFlags(flags))
            ctx = trace.set_span_in_context(NonRecordingSpan(parent))
            self.assertEqual(sampler.should_sample(ctx, trace_id, "child").decision, decision)
        # a remote parent, even marked, does not decide: sampling does
        remote = SpanContext(trace_id, 0xB7AD6B7169203331, is_remote=True, trace_flags=TraceFlags(TraceFlags.SAMPLED))
        ctx = trace.set_span_in_context(NonRecordingSpan(remote))
        self.assertEqual(sampler.should_sample(ctx, trace_id, "child").decision, Decision.RECORD_ONLY)
        self.assertEqual(
            _otel_sampling.FitaSampler(lambda: 1.0).should_sample(ctx, trace_id, "child").decision,
            Decision.RECORD_AND_SAMPLE,
        )

    def test_every_kind_of_error_sends_the_trace(self) -> None:
        from opentelemetry import trace
        from opentelemetry.trace import SpanKind

        self.start_tracing()
        tracer = trace.get_tracer("test")
        kinds: list[tuple[str, Any, dict[str, Any], bool]] = [
            ("status", SpanKind.INTERNAL, {}, True),
            ("error.type", SpanKind.INTERNAL, {"error.type": "TimeoutError"}, True),
            ("exception", SpanKind.INTERNAL, {}, True),
            ("server 500", SpanKind.SERVER, {"http.response.status_code": 500}, True),
            ("server 503 old", SpanKind.SERVER, {"http.status_code": 503}, True),
            ("server 404", SpanKind.SERVER, {"http.response.status_code": 404}, False),
            ("client 502", SpanKind.CLIENT, {"http.response.status_code": 502}, False),
            ("client 502 old", SpanKind.CLIENT, {"http.status_code": 502}, False),
        ]
        for name, kind, attributes, _ in kinds:
            with tracer.start_as_current_span(f"root {name}"):
                with tracer.start_as_current_span(name, kind=kind, attributes=attributes) as span:
                    if name == "status":
                        span.set_status(trace.Status(trace.StatusCode.ERROR))
                    if name == "exception":
                        span.add_event("exception", {"exception.type": "ValueError"})
        sent = {s["name"] for s in self.spans()}
        for name, _, _, error in kinds:
            with self.subTest(name):
                self.assertEqual(name in sent and f"root {name}" in sent, error)
                if not error:
                    self.assertNotIn(name, sent)

    def test_too_many_spans_held_in_all_drops_the_oldest_traces(self) -> None:
        from opentelemetry import trace

        from fita import _otel_processor

        self.start_tracing()
        tracer = trace.get_tracer("test")
        with mock.patch.object(_otel_processor, "HELD_TOTAL", 3):
            roots = [tracer.start_span(f"root {i}") for i in range(2)]
            for root in roots:
                ctx = trace.set_span_in_context(root)
                for _ in range(2):
                    tracer.start_span("child", context=ctx).end()
            for root in roots:
                root.set_status(trace.Status(trace.StatusCode.ERROR))
                root.end()
        # the first trace left memory without an error; the second waited and went whole
        sent = sorted(s["name"] for s in self.spans())
        self.assertEqual(sent, ["child", "child", "root 1"])
        self.assertEqual(self.stderr.getvalue().count("more than 3 spans held"), 1)

    def test_a_trace_with_an_error_goes_even_past_a_ceiling(self) -> None:
        from opentelemetry import trace

        from fita import _otel_processor

        self.start_tracing()
        tracer = trace.get_tracer("test")
        clock = [1000.0]

        def failed(ctx: Any) -> None:
            child = tracer.start_span("failed", context=ctx)
            child.set_status(trace.Status(trace.StatusCode.ERROR))
            child.end()

        with (
            mock.patch.object(_otel_processor, "HELD_SPANS", 2),
            mock.patch.object(_otel_processor, "HELD_TRACES", 1),
            mock.patch.object(_otel_processor, "HELD_TOTAL", 2),
            mock.patch.object(_otel_processor.time, "monotonic", lambda: clock[0]),
            # there is one warning per limit in the process: it does not count here, and is left to each limit's test
            mock.patch.object(_otel_processor, "_warn_once"),
        ):
            root = tracer.start_span("root")
            ctx = trace.set_span_in_context(root)
            tracer.start_span("before", context=ctx).end()
            failed(ctx)
            # goes past each limit: spans in the trace, traces waiting, spans in total and time
            for i in range(4):
                tracer.start_span(f"after {i}", context=ctx).end()
            for i in range(3):
                other = tracer.start_span(f"other {i}")
                tracer.start_span("inside", context=trace.set_span_in_context(other)).end()
            clock[0] += _otel_processor.HELD_SECONDS + 1
            late = tracer.start_span("late")
            tracer.start_span("inside", context=trace.set_span_in_context(late)).end()
            tracer.start_span("last", context=ctx).end()
            root.end()
        sent = sorted(s["name"] for s in self.spans() if s["traceId"] == f"{root.get_span_context().trace_id:032x}")
        self.assertEqual(sent, sorted(["before", "failed", *(f"after {i}" for i in range(4)), "last", "root"]))


@unittest.skipUnless(HAS_OTEL, "without the tracing extra")
class TraceIdCut(unittest.TestCase):
    """The sampling cut by ``trace_id``, from ``contract/traces.json``."""


def _check_cut(self: unittest.TestCase, case: dict[str, Any]) -> None:
    from fita import _otel_sampling

    self.assertEqual(_otel_sampling.drawn(int(case["trace_id"], 16), case["rate"]), case["expected"], case.get("note"))


@unittest.skipUnless(HAS_OTEL, "without the tracing extra")
class Names(unittest.TestCase):
    """The span name, the event name and the status message, from ``contract/traces.json``, up to the request body."""

    def test_the_names_leave_redacted(self) -> None:
        from opentelemetry import trace

        import fita.tracing

        contract = read("traces.json")["names"]
        self.assertGreater(len(contract), 3)
        ingest = FakeIngest().start()
        self.addCleanup(ingest.close)
        client = Client(stderr=io.StringIO())
        client.init(
            key=KEY, host=ingest.url, logging=False, flush_on_exit=False, capture_uncaught=False, service="names"
        )
        tracing = fita.tracing.start()
        try:
            for case in contract:
                span = trace.get_tracer("names").start_span(case["input"])
                span.add_event(case["input"])
                span.set_status(trace.Status(trace.StatusCode.ERROR, case["input"]))
                span.end()
            self.assertTrue(client.flush(5))
        finally:
            tracing.shutdown()
            client.close(0.5)
        got = [
            (s["name"], s["events"][0]["name"], s["status"]["message"])
            for r in ingest.at("/v1/traces")
            for rs in r.json()["resourceSpans"]
            for ss in rs["scopeSpans"]
            for s in ss["spans"]
        ]
        self.assertEqual(sorted(got), sorted((c["expected"],) * 3 for c in contract))


if HAS_OTEL:
    cases(
        TraceIdCut,
        "cut",
        read("traces.json")["cases"],
        lambda c: c.get("note") or f"{c['trace_id']} at {c['rate']}",
        _check_cut,
    )

if __name__ == "__main__":
    unittest.main()
