"""Where the trace goes and which ones exist: the ``traceparent`` only to the app's addresses and queues, the
address of an outgoing call without what can be a secret, the requests nobody is behind, and ``fita.span``."""

from __future__ import annotations

import asyncio
import importlib.util
import threading
import unittest
import urllib.request
from typing import Any
from wsgiref.simple_server import WSGIRequestHandler, make_server
from wsgiref.util import setup_testing_defaults

from .support import Integration, attrs

HAS_OTEL = importlib.util.find_spec("opentelemetry") is not None
HAS_REQUESTS = importlib.util.find_spec("requests") is not None
HAS_HTTPX = importlib.util.find_spec("httpx") is not None

if HAS_OTEL:
    from fita._otel_export import safe_address

SECRET = "a1b2c3d4e5f6a7b8c9d0"


class Quiet(WSGIRequestHandler):
    def log_message(self, *args: Any) -> None:
        pass


@unittest.skipUnless(HAS_OTEL, "without the tracing extra")
class Outside(Integration):
    """No address named: the trace stays home."""

    def setUp(self) -> None:
        super().setUp()
        self.start_tracing()
        self.seen: list[str | None] = []

        def app(environ: dict[str, Any], start_response: Any) -> list[bytes]:
            self.seen.append(environ.get("HTTP_TRACEPARENT"))
            start_response("200 OK", [])
            return [b"ok"]

        server = make_server("127.0.0.1", 0, app, handler_class=Quiet)
        threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        self.url = f"http://127.0.0.1:{server.server_address[1]}"

    def call(self) -> int:
        """One call through each client. Returns how many."""
        address = f"{self.url}/hooks/{SECRET}?token=x&page=2"
        urllib.request.urlopen(address, timeout=5).close()
        if HAS_REQUESTS:
            import requests

            requests.get(address, timeout=5)
        if HAS_HTTPX:
            import httpx

            httpx.get(address)
        return 1 + HAS_REQUESTS + HAS_HTTPX

    def test_no_traceparent_and_the_call_is_a_span_all_the_same(self) -> None:
        count = self.call()
        self.assertEqual(self.seen, [None] * count)
        spans = [s for s in self.spans() if s["kind"] == 3]
        self.assertGreaterEqual(len(spans), count)
        for span in spans:
            a = attrs(span)
            self.assertEqual(
                a.get("url.full", a.get("http.url")), f"{self.url}/hooks/[redacted]?token=[redacted]&page=2"
            )

    def test_the_app_s_own_propagator_comes_back(self) -> None:
        from opentelemetry import propagate

        from fita._otel_propagator import FitaPropagator

        ours = propagate.get_global_textmap()
        assert isinstance(ours, FitaPropagator)
        self.assertIn("traceparent", ours.fields)
        self.tracing.shutdown()
        self.assertIs(propagate.get_global_textmap(), ours.inner)

    def test_before_init_it_goes_nowhere(self) -> None:
        self.client.close(0.5)
        self.assertEqual(self.seen, [None] * self.call())


class ToTheApp(Outside):
    options = {"trace_propagation_targets": ["127.0.0.1"], "breadcrumbs": {"full_paths": True}}

    def test_no_traceparent_and_the_call_is_a_span_all_the_same(self) -> None:
        count = self.call()
        traces = {s["traceId"] for s in self.spans()}
        self.assertEqual(len(self.seen), count)
        for sent in self.seen:
            assert sent is not None
            self.assertIn(sent.split("-")[1], traces)
        [full] = {attrs(s).get("url.full", attrs(s).get("http.url")) for s in self.spans()}
        self.assertEqual(full, f"{self.url}/hooks/{SECRET}?token=[redacted]&page=2")

    def test_the_app_s_own_propagator_comes_back(self) -> None:
        pass


@unittest.skipUnless(HAS_OTEL, "without the tracing extra")
class Address(unittest.TestCase):
    def test_the_path_alone(self) -> None:
        given = {"http.target": f"/a b/{SECRET}?q=1", "net.peer.name": "api.example.com"}
        self.assertEqual(
            safe_address(given),
            {"http.target": "/a b/[redacted]?q=1", "net.peer.name": "api.example.com"},
        )
        self.assertEqual(
            safe_address({"url.path": "/x", "server.address": "hooks.slack.com"})["url.path"], "/[redacted]"
        )
        self.assertEqual(safe_address({"url.full": 3, "url.path": None}), {"url.full": 3, "url.path": None})
        self.assertEqual(safe_address(None), {})


@unittest.skipUnless(HAS_OTEL, "without the tracing extra")
class Nobody(Integration):
    """The probe, the scrape and the static files: neither a trace nor a point."""

    options: dict[str, Any] = {"ignore_paths": ["/internal"]}
    kept = 3

    def get(self, *paths: str, method: str = "GET", parent: str | None = None) -> None:
        from opentelemetry import trace

        import fita.tracing

        def app(environ: dict[str, Any], start_response: Any) -> list[bytes]:
            with trace.get_tracer("test").start_as_current_span("query"):
                self.client.info("served", path=environ["PATH_INFO"])
            start_response("503 Service Unavailable", [])
            return [b"x"]

        served = fita.tracing.wsgi(app)
        for path in paths:
            environ: dict[str, Any] = {"PATH_INFO": path, "REQUEST_METHOD": method, "SCRIPT_NAME": ""}
            if parent:
                environ["HTTP_TRACEPARENT"] = parent
            setup_testing_defaults(environ)
            result = served(environ, lambda *args: None)
            list(result)
            result.close()  # type: ignore[attr-defined]

    def measured(self) -> int:
        points = 0
        for request in self.ingest.at("/v1/metrics"):
            for resource in request.json()["resourceMetrics"]:
                for scope in resource["scopeMetrics"]:
                    for metric in scope["metrics"]:
                        if metric["name"] == "http.server.request.duration":
                            points += sum(int(p["count"]) for p in metric["histogram"]["dataPoints"])
        return points

    def test_they_are_left_out_with_everything_they_start(self) -> None:
        self.start_tracing()
        self.get("/healthz", "/metrics/", "/internal/x", "/app.css", "/_next/static/a", "/robots.txt")
        self.assertEqual(self.spans(), [])
        self.assertEqual(self.measured(), 0)
        # what the app logs in them still goes
        self.assertEqual(len(self.logs()), 6)

    def test_the_rest_stays_even_in_the_trace_of_one_left_out(self) -> None:
        self.start_tracing()
        parent = f"00-{'ab' * 16}-{'cd' * 8}-01"
        self.get("/healthz", parent=parent)
        self.get("/orders", "/healthy", parent=parent)
        self.get("/app.css", method="POST")
        self.assertEqual(len([s for s in self.spans() if s["kind"] == 2]), self.kept)
        self.assertEqual(self.measured(), self.kept)


class EverythingKept(Nobody):
    options = {"trace_routine": True, "ignore_static_assets": False}
    kept = 4

    def test_they_are_left_out_with_everything_they_start(self) -> None:
        self.start_tracing()
        self.get("/healthz", "/app.css")
        self.assertEqual(len(self.spans()), 4)
        self.assertEqual(self.measured(), 2)


@unittest.skipUnless(HAS_OTEL, "without the tracing extra")
class Spans(Integration):
    def test_a_span_around_the_app_s_own_code(self) -> None:
        self.start_tracing()
        c = self.client

        @c.span("charge card", {"order": 1}, tries=2)
        async def charge() -> int:
            await asyncio.sleep(0)
            with c.span("inside"):
                c.info("charging")
            return 1

        self.assertEqual(asyncio.run(charge()), 1)
        spans = {s["name"]: s for s in self.spans()}
        self.assertEqual(spans["inside"]["parentSpanId"], spans["charge card"]["spanId"])
        self.assertEqual(attrs(spans["charge card"]), {"order": 1, "tries": 2})
        [log] = self.logs()
        self.assertEqual(log["span_id"], spans["inside"]["spanId"])

    def test_tracing_started_again_sends_each_span_once(self) -> None:
        import fita.tracing

        self.start_tracing()
        self.assertIs(fita.tracing.start(), self.tracing)
        self.tracing.shutdown()
        self.start_tracing()
        with self.client.span("once"):
            pass
        self.assertEqual([s["name"] for s in self.spans()], ["once"])

    def test_the_error_that_leaves_it_marks_it_and_keeps_the_trace(self) -> None:
        self.start_tracing()
        try:
            with self.client.span("charge"):
                raise ValueError("refused")
        except ValueError as error:
            self.client.capture_error(error)
        [span] = self.spans()
        self.assertEqual(span["status"], {"code": 2, "message": "refused"})
        self.assertEqual([e["name"] for e in span["events"]], ["exception"])
        [event] = self.errors(1)
        self.assertEqual(event["contexts"]["trace"], {"trace_id": span["traceId"], "span_id": span["spanId"]})

    def test_without_traces_or_a_name_the_code_just_runs(self) -> None:
        with self.client.span("off"):
            pass
        self.start_tracing()
        with self.client.span(""), self.client.span(None):  # type: ignore[arg-type]
            self.client.info("ran")
        self.assertEqual(self.spans(), [])
        self.assertEqual(len(self.logs()), 1)

    def test_a_span_in_a_thread_is_inside_the_one_that_started_it(self) -> None:
        self.start_tracing()

        def work() -> None:
            with self.client.span("in the thread"):
                pass

        with self.client.span("outside"):
            thread = threading.Thread(target=work)
            thread.start()
            thread.join()
        spans = {s["name"]: s for s in self.spans()}
        self.assertEqual(spans["in the thread"]["parentSpanId"], spans["outside"]["spanId"])

    def test_a_block_that_ends_in_another_context_says_nothing(self) -> None:
        self.start_tracing()

        async def rows() -> Any:
            with self.client.span("rows"), self.client.with_user("u_1"):
                yield 1
                yield 2

        async def main() -> None:
            source = rows()
            await source.__anext__()
            # the end runs in another task, with another context
            await asyncio.create_task(source.aclose())

        with self.assertNoLogs("opentelemetry", "WARNING"):
            asyncio.run(main())
        self.assertEqual([s["name"] for s in self.spans()], ["rows"])


if __name__ == "__main__":
    unittest.main()
