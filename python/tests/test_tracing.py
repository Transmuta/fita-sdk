"""Real traces: a WSGI request becomes a trace, with the flag, the user, the log and the error, and the SDK does
not trace itself. Only runs with the ``tracing`` extra installed."""

from __future__ import annotations

import contextlib
import io
import json
import os
import threading
import unittest
import urllib.error
import urllib.request
from typing import Any
from wsgiref.simple_server import WSGIRequestHandler, make_server

from fita import Client, _bridge

from .fake_ingest import FakeIngest
from .support import Integration
from .test_client import EVERYONE, KEY, toggle

try:
    import opentelemetry  # noqa: F401

    HAS_OTEL = True
except ImportError:
    HAS_OTEL = False


class Quiet(WSGIRequestHandler):
    def log_message(self, *args: Any) -> None:
        pass


def attrs(span: dict[str, Any]) -> dict[str, Any]:
    out = {}
    for a in span["attributes"]:
        [(kind, value)] = a["value"].items()
        out[a["key"]] = int(value) if kind == "intValue" else value
    return out


@unittest.skipUnless(HAS_OTEL, "without the tracing extra")
class RealTracing(unittest.TestCase):
    def setUp(self) -> None:
        import fita.tracing

        self.saved = {k: os.environ.pop(k) for k in [k for k in os.environ if k.startswith("FITA_")]}
        self.ingest = FakeIngest().start()
        self.ingest.rules = [toggle("new-checkout", [EVERYONE])]
        self.client = Client(stderr=io.StringIO())
        self.client.init(
            key=KEY,
            host=self.ingest.url,
            logging=False,
            flush_on_exit=False,
            capture_uncaught=False,
            service="shop",
            trace_propagation_targets=["127.0.0.1"],
        )
        self.tracing = fita.tracing.start()
        self.assertTrue(self.client.ready(3))

    def tearDown(self) -> None:
        self.tracing.shutdown()
        self.client.close(0.5)
        self.ingest.close()
        os.environ.update(self.saved)

    def serve(self, app: Any) -> str:
        import fita.tracing

        server = make_server("127.0.0.1", 0, fita.tracing.wsgi(app), handler_class=Quiet)
        threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        return f"http://127.0.0.1:{server.server_address[1]}"

    def spans(self) -> list[dict[str, Any]]:
        out = []
        for req in self.ingest.at("/v1/traces"):
            for rs in req.json()["resourceSpans"]:
                for scope in rs["scopeSpans"]:
                    out.extend(scope["spans"])
        return out

    def test_the_request_becomes_a_trace_with_flag_person_log_and_error_and_the_sdk_does_not_trace_itself(self) -> None:
        c = self.client

        def app(environ: dict[str, Any], start_response: Any) -> list[bytes]:
            with c.with_user("u_4932"):
                c.flag("new-checkout", False)
                c.info("charging order", order=1)
                try:
                    raise ConnectionError("gateway down")
                except ConnectionError as err:
                    c.capture_error(err)
            start_response("502 Bad Gateway", [("content-type", "text/plain")])
            return [b"down"]

        url = self.serve(app)
        with self.assertRaises(urllib.error.HTTPError) as caught:
            urllib.request.urlopen(f"{url}/v1/checkout?token=must-not-leak&id=7", timeout=5)
        self.assertEqual(caught.exception.code, 502)
        caught.exception.close()
        self.assertTrue(c.flush(3))

        spans = self.spans()
        server = next(s for s in spans if s["kind"] == 2)
        client = next(s for s in spans if s["kind"] == 3)
        # the client and the server in the same trace, connected by the traceparent
        self.assertEqual(server["traceId"], client["traceId"])
        self.assertEqual(server["parentSpanId"], client["spanId"])
        sa, ca = attrs(server), attrs(client)
        self.assertEqual(sa["enduser.id"], "u_4932")
        self.assertEqual(sa["flag.new-checkout"], "on")
        self.assertEqual(sa["http.request.method"], "GET")
        self.assertEqual(sa["url.path"], "/v1/checkout")
        self.assertEqual(sa["url.query"], "token=[redacted]&id=7")
        self.assertEqual(sa["http.response.status_code"], 502)
        # the trace's root span (the client's, here) also carries the user and the variant
        self.assertEqual(ca["enduser.id"], "u_4932")
        self.assertEqual(ca["flag.new-checkout"], "on")
        self.assertEqual(ca["url.full"], f"{url}/v1/checkout?token=[redacted]&id=7")
        self.assertEqual(server["status"], {"code": 2, "message": "gateway down"})
        [exception] = [e for e in server["events"] if e["name"] == "exception"]
        ea = attrs(exception)
        self.assertEqual(ea["exception.type"], "ConnectionError")
        self.assertNotIn('raise ConnectionError("gateway down")', ea["exception.stacktrace"])
        self.assertNotIn("must-not-leak", json.dumps(spans))

        [log] = self.ingest.items("/v1/logs")
        self.assertEqual(log["trace_id"], server["traceId"])
        self.assertEqual(log["span_id"], server["spanId"])
        event = json.loads(self.ingest.wait_for("/api/1/envelope/")[0].body.split("\n")[2])
        self.assertEqual(event["contexts"]["trace"]["trace_id"], server["traceId"])

        # the SDK does not trace itself: no span for the ingest
        ingest_port = self.ingest.url.rsplit(":", 1)[1]
        self.assertFalse(any(str(attrs(s).get("server.port")) == ingest_port for s in spans))

        [resource] = [rs["resource"] for req in self.ingest.at("/v1/traces") for rs in req.json()["resourceSpans"]][:1]
        ra = attrs(resource)
        self.assertEqual(ra["service.name"], "shop")
        self.assertEqual(ra["telemetry.sdk.language"], "python")

    def test_an_exception_that_escapes_the_app_marks_the_span(self) -> None:
        def app(environ: dict[str, Any], start_response: Any) -> list[bytes]:
            raise RuntimeError("escaped")

        url = self.serve(app)
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(urllib.error.HTTPError) as caught:
            urllib.request.urlopen(f"{url}/", timeout=5)
        caught.exception.close()
        self.client.flush(3)
        server = next(s for s in self.spans() if s["kind"] == 2)
        self.assertEqual(server["status"]["code"], 2)
        self.assertEqual(
            attrs(next(e for e in server["events"] if e["name"] == "exception"))["exception.type"], "RuntimeError"
        )

    def test_shutdown_unties_everything(self) -> None:
        self.tracing.shutdown()
        self.assertIsNone(_bridge.tracing)
        original = urllib.request.OpenerDirector._open
        self.assertFalse(hasattr(original, "_fita_original"))


class WithoutTracing(unittest.TestCase):
    def test_wsgi_passes_the_request_straight_when_tracing_is_off(self) -> None:
        import fita.tracing

        calls = []

        def app(environ: dict[str, Any], start_response: Any) -> list[bytes]:
            calls.append(environ["PATH_INFO"])
            start_response("200 OK", [])
            return [b"ok"]

        wrapped = fita.tracing.wsgi(app)
        self.assertEqual(wrapped({"PATH_INFO": "/x"}, lambda *a: None), [b"ok"])
        self.assertEqual(calls, ["/x"])


@unittest.skipUnless(HAS_OTEL, "without the tracing extra")
class SendInTheAirWhenTracingStarts(Integration):
    def test_the_sdk_s_own_send_is_never_a_span(self) -> None:
        def send() -> None:
            # the request started with traces off, and the connection only opens once they are on
            self.start_tracing()
            with urllib.request.urlopen(urllib.request.Request(self.ingest.url + "/x", data=b"1")) as r:
                r.read()

        _bridge.quiet(send)
        self.assertEqual(self.spans(), [])


if __name__ == "__main__":
    unittest.main()
