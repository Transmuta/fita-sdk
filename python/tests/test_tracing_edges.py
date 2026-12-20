"""The corners of tracing: what goes in each span, the memory limits, and tracing that fails without bringing
down the app's request or call."""

from __future__ import annotations

import asyncio
import io
import sys
import unittest
import urllib.error
import urllib.request
from typing import Any
from unittest import mock

import fita

from .support import Integration, attrs
from .test_tracing import HAS_OTEL

if HAS_OTEL:
    from opentelemetry import trace
    from opentelemetry.trace import NonRecordingSpan, SpanContext, SpanKind, TraceFlags

    from fita import _bridge, _otel_client, _otel_export, _otel_processor, _otel_sampling, _otel_server, _otel_spans

MISSING = "without the tracing extra"


def environ(**more: Any) -> dict[str, Any]:
    return {"REQUEST_METHOD": "GET", "PATH_INFO": "/x", "wsgi.url_scheme": "http", **more}


class WithoutTheExtra(unittest.TestCase):
    """Without OpenTelemetry installed, and when it does not turn on."""

    def setUp(self) -> None:
        from fita import tracing

        for name in ("_started", "_warned"):
            patch = mock.patch.object(tracing, name, None if name == "_started" else False)
            patch.start()
            self.addCleanup(patch.stop)
        self.stderr = io.StringIO()
        patch = mock.patch.object(sys, "stderr", self.stderr)
        patch.start()
        self.addCleanup(patch.stop)

    def test_start_warns_once_how_to_install_and_does_nothing(self) -> None:
        from fita import tracing

        # the module already loaded is also an attribute of the package, and the import would look there first
        loaded = vars(fita).pop("_otel", None)
        self.addCleanup(lambda: vars(fita).update({"_otel": loaded} if loaded else {}))
        with mock.patch.dict(sys.modules, {"fita._otel": None}):
            for _ in range(2):
                tracing.start().shutdown()
        self.assertEqual(self.stderr.getvalue().count("pip install 'fita-sh[tracing]'"), 1)

    @unittest.skipUnless(HAS_OTEL, MISSING)
    def test_a_start_that_fails_says_why_and_the_app_goes_on(self) -> None:
        from fita import tracing

        with mock.patch("fita._otel.start", side_effect=RuntimeError("another version")):
            tracing.start().shutdown()
        self.assertIn("traces did not turn on, and the app carries on: another version", self.stderr.getvalue())

    def test_a_shutdown_that_fails_does_not_raise_and_runs_once(self) -> None:
        from fita import tracing

        stop = mock.Mock(side_effect=RuntimeError("crashed"))
        started = tracing.Tracing(stop)
        started.shutdown()
        started.shutdown()
        stop.assert_called_once_with()


@unittest.skipUnless(HAS_OTEL, MISSING)
class Export(unittest.TestCase):
    def test_each_attribute_goes_with_its_type(self) -> None:
        source = {"t": "x", "b": True, "i": 7, "f": 1.5, "l": ("a", 1, None), "nan": float("nan"), "o": object()}
        got = _otel_export._attributes(source, lambda attributes: attributes)
        self.assertEqual(
            {a["key"]: a["value"] for a in got},
            {
                "t": {"stringValue": "x"},
                "b": {"boolValue": True},
                "i": {"intValue": "7"},
                "f": {"doubleValue": 1.5},
                "l": {"arrayValue": {"values": [{"stringValue": "a"}, {"intValue": "1"}]}},
            },
        )


@unittest.skipUnless(HAS_OTEL, MISSING)
class Rate(unittest.TestCase):
    def test_a_fraction_that_is_not_a_number_does_not_count(self) -> None:
        for value, expected in ((None, None), (True, None), ("x", None), ("inf", None), (3, 1.0), (-1, 0.0)):
            self.assertEqual(_otel_sampling._parse_rate(value), expected, value)

    def test_the_one_of_start_holds_until_the_init_says_another(self) -> None:
        rate = _otel_sampling.rate_source(0.25)
        for sink, expected in (
            (None, 0.25),
            (mock.Mock(**{"sample_rate.return_value": None}), 0.25),
            (mock.Mock(**{"sample_rate.side_effect": RuntimeError}), 0.25),
            (mock.Mock(**{"sample_rate.return_value": 0.5}), 0.5),
        ):
            with mock.patch.object(_bridge, "sink", sink):
                self.assertEqual(rate(), expected)

    def test_a_fraction_that_fails_samples_everything(self) -> None:
        sampler = _otel_sampling.FitaSampler(mock.Mock(side_effect=RuntimeError("crashed")))
        decision = sampler.should_sample(None, (1 << 128) - 1, "x").decision
        self.assertTrue(decision.is_sampled())
        self.assertEqual(sampler.get_description(), "FitaSampler")


@unittest.skipUnless(HAS_OTEL, MISSING)
class ServerSpan(Integration):
    """What the server span says about the request."""

    def wsgi(self, **more: Any) -> dict[str, Any]:
        request = _otel_server.begin_wsgi(environ(**more))
        _otel_server.finish(request, 200, None)
        return attrs(self.spans()[-1])

    def asgi(self, **more: Any) -> dict[str, Any]:
        async def app(scope: Any, receive: Any, send: Any) -> None:
            await send({"type": "http.response.start", "status": 200})

        async def nothing(*args: Any) -> None:
            pass

        scope = {"type": "http", "method": "GET", "path": "/x", "headers": [], **more}
        asyncio.run(_otel_server.asgi_call(app, scope, nothing, nothing))
        return attrs(self.spans()[-1])

    def test_the_wsgi_environ(self) -> None:
        self.start_tracing()
        a = self.wsgi(
            SCRIPT_NAME="/shop",
            QUERY_STRING="id=1&token=x",
            SERVER_NAME="example.com",
            SERVER_PORT="8443",
            REMOTE_ADDR="10.0.0.1",
            HTTP_USER_AGENT="test",
            SERVER_PROTOCOL="HTTP/1.1",
        )
        self.assertEqual(
            {k: a[k] for k in a if k != "http.response.status_code"},
            {
                "http.request.method": "GET",
                "url.path": "/shop/x",
                "url.scheme": "http",
                "url.query": "id=1&token=[redacted]",
                "server.address": "example.com",
                "server.port": 8443,
                "client.address": "10.0.0.1",
                "user_agent.original": "test",
                "network.protocol.version": "1.1",
            },
        )

    def test_a_port_or_a_host_that_is_not_one_is_left_out(self) -> None:
        self.start_tracing()
        a = self.wsgi(HTTP_HOST="example.com", SERVER_PORT="port")
        self.assertEqual((a["server.address"], a.get("server.port")), ("example.com", None))
        a = self.wsgi(HTTP_HOST="example.com:port")
        self.assertEqual((a["server.address"], a.get("server.port")), ("example.com:port", None))

    def test_the_asgi_scope(self) -> None:
        self.start_tracing()
        a = self.asgi(
            headers=[(b"host", b"example.com"), (b"user-agent", b"test"), ("crooked", 3)],
            server=("10.0.0.2", 8443),
            client=("10.0.0.1", 5000),
            http_version="2",
            query_string=b"id=1",
        )
        self.assertEqual((a["server.address"], a["server.port"]), ("example.com", 8443))
        self.assertEqual((a["client.address"], a["user_agent.original"]), ("10.0.0.1", "test"))
        self.assertEqual((a["network.protocol.version"], a["url.query"]), ("2", "id=1"))

    def test_the_asgi_without_the_host_header_uses_the_address_of_the_server(self) -> None:
        self.start_tracing()
        a = self.asgi(server=("10.0.0.2", 8443))
        self.assertEqual((a["server.address"], a["server.port"]), ("10.0.0.2", 8443))
        a = self.asgi(server=("/tmp/app.sock", None))
        self.assertEqual((a["server.address"], a.get("server.port")), ("/tmp/app.sock", None))

    def test_a_request_already_traced_does_not_get_a_second_span(self) -> None:
        self.start_tracing()
        outer = _otel_server.begin_wsgi(environ())
        self.assertIsNotNone(outer)
        self.assertIsNone(_otel_server.begin_wsgi(environ()))
        self.assertIsNone(_otel_server._begin_asgi({"type": "http"}))
        _otel_server.finish(outer, 200, None)
        self.assertEqual(len(self.spans()), 1)

    def test_the_wsgi_app_that_breaks_before_or_in_the_middle_of_the_body(self) -> None:
        self.start_tracing()

        def before(environ: Any, start_response: Any) -> Any:
            raise ValueError("before")

        def middle(environ: Any, start_response: Any) -> Any:
            start_response("crooked", [])
            start_response("200 OK", [])

            def body() -> Any:
                yield b"a"
                raise ValueError("in the middle")

            return body()

        with self.assertRaisesRegex(ValueError, "before"):
            _otel_server.wsgi_call(before, environ(), mock.Mock())
        body = _otel_server.wsgi_call(middle, environ(), mock.Mock())
        with self.assertRaisesRegex(ValueError, "in the middle"):
            list(body)
        spans = self.spans()
        self.assertEqual([s["status"]["code"] for s in spans], [2, 2])
        messages = [attrs(s["events"][0])["exception.message"] for s in spans]
        self.assertEqual(messages, ["before", "in the middle"])

    def test_the_asgi_app_that_breaks_is_a_500(self) -> None:
        self.start_tracing()

        async def app(scope: Any, receive: Any, send: Any) -> None:
            raise ValueError("crashed")

        with self.assertRaisesRegex(ValueError, "crashed"):
            asyncio.run(_otel_server.asgi_call(app, {"type": "http"}, None, None))
        [span] = self.spans()
        self.assertEqual((attrs(span)["http.response.status_code"], span["status"]["code"]), (500, 2))


@unittest.skipUnless(HAS_OTEL, MISSING)
class NeverBreaksTheRequest(Integration):
    """A defect in tracing: the request and the call go on, without the span."""

    def broken(self) -> Any:
        state = _otel_spans._state
        assert state is not None
        return mock.patch.object(state, "tracer", mock.Mock(**{"start_span.side_effect": RuntimeError("defect")}))

    def test_the_server_span_that_does_not_start(self) -> None:
        self.start_tracing()

        async def app(scope: Any, receive: Any, send: Any) -> None:
            self.calls = 1

        with self.broken():
            self.assertEqual(_otel_server.wsgi_call(lambda e, s: [b"ok"], environ(), mock.Mock()), [b"ok"])
            asyncio.run(_otel_server.asgi_call(app, {"type": "http"}, None, None))
        self.assertEqual(self.calls, 1)

    def test_the_context_that_does_not_attach(self) -> None:
        self.start_tracing()
        with mock.patch.object(_otel_server, "activate", side_effect=RuntimeError("defect")):
            self.assertEqual(_otel_server.wsgi_call(lambda e, s: [b"ok"], environ(), mock.Mock()), [b"ok"])
        # and the span that was left open ends: the trace does not wait for it
        self.assertEqual(len(self.spans()), 1)

    def test_a_span_that_refuses_everything(self) -> None:
        span = mock.Mock(
            **{
                f"{name}.side_effect": RuntimeError("defect")
                for name in ("add_event", "set_status", "set_attribute", "is_recording", "end", "update_name")
            }
        )
        request = _otel_server.Request(span, _otel_spans.activate(trace.INVALID_SPAN), "GET")
        _otel_server.set_route(request, "/x")
        _otel_server.finish(request, 500, ValueError("x"))
        for nothing in (None, "something else"):
            _otel_server.set_route(nothing, "/x")
            _otel_server.finish(nothing, 200, None)

    def test_the_urllib_call_goes_without_the_span_or_without_the_header(self) -> None:
        self.start_tracing()
        url = f"{self.ingest.url}/other"
        with self.broken(), urllib.request.urlopen(url, b"{}", timeout=5) as response:
            self.assertEqual(response.status, 202)
        with (
            mock.patch.object(_otel_client.propagate, "inject", side_effect=RuntimeError("defect")),
            urllib.request.urlopen(url, b"{}", timeout=5) as response,
        ):
            self.assertEqual(response.status, 202)
        self.assertEqual(len(self.ingest.at("/other")), 2)
        self.assertNotIn("traceparent", self.ingest.at("/other")[1].headers)
        self.assertEqual([s["name"] for s in self.spans()], ["POST"])

    def test_the_urllib_call_that_fails_gives_the_same_error_and_marks_the_span(self) -> None:
        self.start_tracing()
        with self.assertRaises(urllib.error.URLError):
            urllib.request.urlopen("http://127.0.0.1:9/x", timeout=1)
        [span] = self.spans()
        self.assertEqual((span["kind"], span["status"]["code"]), (3, 2))
        self.assertEqual((attrs(span)["server.address"], attrs(span)["server.port"]), ("127.0.0.1", 9))


@unittest.skipUnless(HAS_OTEL, MISSING)
class Processor(Integration):
    def test_the_spans_before_init_wait_up_to_a_ceiling(self) -> None:
        processor = _otel_processor.FitaProcessor()
        sink = mock.Mock(**{"resource.return_value": {"service": "shop"}, "clean.side_effect": lambda a: a})
        self.start_tracing()
        tracer = trace.get_tracer("test")
        spans = [tracer.start_span(f"t{i}") for i in range(4)]
        with mock.patch.object(_otel_processor, "MAX_WAITING", 3):
            with mock.patch.object(_bridge, "sink", None):
                for span in spans:
                    processor.on_end(span)  # type: ignore[arg-type]
                self.assertTrue(processor.force_flush())
            with mock.patch.object(_bridge, "sink", sink):
                self.assertTrue(processor.force_flush())
                processor.flush_waiting()
        [call] = sink.send_spans.call_args_list
        # the oldest ones go first
        names = [s["name"] for s in call.args[0]["scopeSpans"][0]["spans"]]
        self.assertEqual(names, ["t1", "t2", "t3"])

    def test_a_span_that_does_not_convert_is_left_out_and_the_next_one_goes(self) -> None:
        self.start_tracing()
        tracer = trace.get_tracer("test")
        with mock.patch.object(_otel_processor, "resource_spans", side_effect=RuntimeError("defect")):
            tracer.start_span("lost").end()
        tracer.start_span("sent").end()
        self.assertEqual([s["name"] for s in self.spans()], ["sent"])

    def test_the_memory_of_the_roots_and_of_the_decisions_has_a_ceiling(self) -> None:
        self.start_tracing()
        processor = _otel_spans._state.processor  # type: ignore[union-attr]
        tracer = trace.get_tracer("test")
        with mock.patch.object(_otel_processor, "MAX_ROOTS", 2):
            nobody = trace.set_span_in_context(trace.INVALID_SPAN)
            open_spans = [tracer.start_span(f"r{i}", context=nobody) for i in range(5)]
        self.assertLessEqual(len(processor._roots), 2)
        for span in open_spans:
            span.end()
        with mock.patch.object(_otel_processor, "DECIDED", 2):
            for trace_id in range(5):
                processor._decide(trace_id, False)
        self.assertEqual(list(processor._decided), [3, 4])

    def test_a_defect_never_reaches_the_app_s_span(self) -> None:
        processor = _otel_processor.FitaProcessor()
        processor.on_start(object())
        processor.on_end(object())  # type: ignore[arg-type]
        processor.on_end(mock.Mock(**{"get_span_context.return_value": None}))
        processor.enabled = False
        processor.on_start(None)
        processor.on_end(None)  # type: ignore[arg-type]

    def test_a_strange_status_code_is_not_an_error(self) -> None:
        span = mock.Mock(status=None, attributes={"http.status_code": "five hundred"}, events=[], kind=SpanKind.SERVER)
        self.assertFalse(_otel_processor._is_error(span))

    def test_each_warning_goes_once_and_before_init_to_stderr(self) -> None:
        done: set[str] = set()
        stderr = io.StringIO()
        with mock.patch.object(_bridge, "sink", None), mock.patch.object(sys, "stderr", stderr):
            for _ in range(2):
                _otel_processor._warn_once("limit", "exceeded", done)
        self.assertEqual(stderr.getvalue(), "[fita] exceeded\n")
        with mock.patch.object(_bridge, "sink", mock.Mock(**{"warn.side_effect": RuntimeError})):
            _otel_processor._warn_once("other", "exceeded", done)


@unittest.skipUnless(HAS_OTEL, MISSING)
class TheBridge(Integration):
    def test_the_span_of_another_process_gets_no_attribute(self) -> None:
        self.start_tracing()
        remote = SpanContext(1, 2, is_remote=True, trace_flags=TraceFlags(1))
        with trace.use_span(NonRecordingSpan(remote)), self.client.with_user("u_1"):
            self.client.info("inside")
            self.client.capture_error(ValueError("x"))
        [log] = self.logs()
        self.assertEqual(log["trace_id"], f"{1:032x}")

    def test_an_instrumentation_the_app_passed_turns_on_and_off_and_the_one_that_breaks_is_ignored(self) -> None:
        good, off, bad = mock.Mock(), mock.Mock(), mock.Mock()
        off.uninstrument.side_effect = RuntimeError("does not turn off")
        bad.instrument.side_effect = RuntimeError("does not turn on")
        with mock.patch.object(_otel_client, "entry_points", return_value=[]):
            self.start_tracing(instrumentations=[bad, off, good])
        self.assertIn("tracer_provider", good.instrument.call_args.kwargs)
        self.tracing.shutdown()
        good.uninstrument.assert_called_once_with()
        bad.uninstrument.assert_not_called()

    def test_stopping_the_old_one_does_not_turn_the_new_one_off(self) -> None:
        self.start_tracing()
        state = _otel_spans._state
        _otel_spans.switch(None, only=_otel_spans.State(mock.Mock(), mock.Mock()))
        self.assertIs(_otel_spans._state, state)


@unittest.skipUnless(HAS_OTEL, MISSING)
class Libraries(unittest.TestCase):
    """The installed instrumentations, through a fake registry."""

    class Good:
        _is_instrumented_by_opentelemetry = False

        def instrumentation_dependencies(self) -> list[str]:
            return []

        def instrument(self, **options: Any) -> None:
            self._is_instrumented_by_opentelemetry = True

    def entry(self, name: str, kind: Any) -> Any:
        entry = mock.Mock(dist=None, **{"load.return_value": kind})
        entry.name = name
        return entry

    def on(self, *entries: Any, explicit: tuple[Any, ...] = ()) -> list[str]:
        with mock.patch.object(_otel_client, "entry_points", return_value=list(entries)):
            return [type(i).__name__ for i in _otel_client.instrument_libraries(None, explicit)]

    def test_the_good_one_turns_on_and_ours_the_disabled_and_the_broken_do_not(self) -> None:
        class Already(self.Good):  # type: ignore[name-defined,misc]
            _is_instrumented_by_opentelemetry = True

        class Refuses(self.Good):  # type: ignore[name-defined,misc]
            def instrument(self, **options: Any) -> None:
                pass

        broken = self.entry("broken", None)
        broken.load.side_effect = ImportError("without the library")
        with mock.patch.dict("os.environ", {"OTEL_PYTHON_DISABLED_INSTRUMENTATIONS": "redis, other"}):
            found = self.on(
                broken,
                self.entry("redis", self.Good),
                self.entry("django", self.Good),
                self.entry("already_on", Already),
                self.entry("refuses", Refuses),
                self.entry("good", self.Good),
            )
        self.assertEqual(found, ["Good"])

    def test_the_one_the_app_passed_does_not_turn_on_twice(self) -> None:
        given = self.Good()
        self.assertEqual(self.on(self.entry("good", self.Good), explicit=(given,)), ["Good"])

    def test_without_the_registry_or_the_version_checks(self) -> None:
        with mock.patch.object(_otel_client, "entry_points", side_effect=RuntimeError("broken registry")):
            self.assertEqual(_otel_client.instrument_libraries(None, []), [])
        with mock.patch.dict(sys.modules, {"opentelemetry.instrumentation.dependencies": None}):
            self.assertEqual(self.on(self.entry("good", self.Good)), ["Good"])


if __name__ == "__main__":
    unittest.main()
