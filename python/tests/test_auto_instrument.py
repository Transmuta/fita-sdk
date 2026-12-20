"""The OpenTelemetry instrumentations the app has installed turn on by themselves in
``fita.tracing.start()``: outgoing calls (``requests``, ``httpx``, ``urllib3``) and databases (SQLAlchemy,
Redis), against the real libraries of the ``test`` group."""

from __future__ import annotations

import importlib.util
import os
import threading
import unittest
from typing import Any
from unittest import mock
from wsgiref.simple_server import WSGIRequestHandler, make_server

from .support import Integration, attrs


def has(*names: str) -> bool:
    try:
        return all(importlib.util.find_spec(name) is not None for name in names)
    except ImportError:
        return False


HAS_OTEL = has("opentelemetry.sdk", "opentelemetry.instrumentation")


class Quiet(WSGIRequestHandler):
    def log_message(self, *args: Any) -> None:
        pass


@unittest.skipUnless(HAS_OTEL, "without the tracing extra or the instrumentations")
class AutoInstrument(Integration):
    def setUp(self) -> None:
        super().setUp()

        def app(environ: dict[str, Any], start_response: Any) -> list[bytes]:
            start_response("200 OK", [("content-type", "text/plain")])
            return [b"ok"]

        server = make_server("127.0.0.1", 0, app, handler_class=Quiet)
        threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        self.url = f"http://127.0.0.1:{server.server_address[1]}"

    def scopes(self) -> dict[str, list[dict[str, Any]]]:
        out: dict[str, list[dict[str, Any]]] = {}
        for span in self.spans():
            out.setdefault(span["scope"], []).append(span)
        return out

    @unittest.skipUnless(has("requests", "opentelemetry.instrumentation.requests"), "without requests")
    def test_requests_becomes_a_client_span_with_the_query_redacted(self) -> None:
        import requests

        self.start_tracing()
        self.assertEqual(requests.get(f"{self.url}/order?token=must-not-leak", timeout=5).status_code, 200)
        [span] = self.scopes()["opentelemetry.instrumentation.requests"]
        self.assertEqual(span["kind"], 3)
        self.assertIn("token=[redacted]", str(attrs(span)))
        self.assertNotIn("must-not-leak", str(attrs(span)))

    @unittest.skipUnless(has("urllib3", "opentelemetry.instrumentation.urllib3"), "without urllib3")
    def test_urllib3(self) -> None:
        import urllib3

        self.start_tracing()
        self.assertEqual(urllib3.PoolManager().request("GET", f"{self.url}/y").status, 200)
        [span] = self.scopes()["opentelemetry.instrumentation.urllib3"]
        self.assertEqual(span["kind"], 3)

    @unittest.skipUnless(has("httpx", "opentelemetry.instrumentation.httpx"), "without httpx")
    def test_httpx(self) -> None:
        import httpx

        self.start_tracing()
        self.assertEqual(httpx.get(f"{self.url}/x", timeout=5).status_code, 200)
        [span] = self.scopes()["opentelemetry.instrumentation.httpx"]
        a = attrs(span)
        self.assertEqual(a.get("http.response.status_code", a.get("http.status_code")), 200)

    @unittest.skipUnless(has("sqlalchemy", "opentelemetry.instrumentation.sqlalchemy"), "without SQLAlchemy")
    def test_sqlalchemy(self) -> None:
        import sqlalchemy

        self.start_tracing()
        engine = sqlalchemy.create_engine("sqlite://")
        with engine.connect() as conn:
            conn.execute(sqlalchemy.text("select 1"))
        spans = self.scopes()["opentelemetry.instrumentation.sqlalchemy"]
        self.assertTrue(any(attrs(s).get("db.system") == "sqlite" or "sqlite" in str(attrs(s)) for s in spans))

    @unittest.skipUnless(has("redis", "fakeredis", "opentelemetry.instrumentation.redis"), "without Redis")
    def test_redis(self) -> None:
        import fakeredis

        self.start_tracing()
        fakeredis.FakeStrictRedis().set("order", "1")
        [span] = self.scopes()["opentelemetry.instrumentation.redis"]
        self.assertEqual(span["name"], "SET")

    @unittest.skipUnless(has("requests", "opentelemetry.instrumentation.requests"), "without requests")
    def test_disabled_by_name_and_undone_at_shutdown(self) -> None:
        import requests

        with mock.patch.dict(os.environ, {"OTEL_PYTHON_DISABLED_INSTRUMENTATIONS": "requests, urllib3"}):
            self.start_tracing()
        requests.get(f"{self.url}/x", timeout=5)
        scopes = self.scopes()
        self.assertNotIn("opentelemetry.instrumentation.requests", scopes)
        self.assertNotIn("opentelemetry.instrumentation.urllib3", scopes)
        self.tracing.shutdown()
        self.tracing = None
        from opentelemetry.instrumentation.httpx import HTTPXClientInstrumentor

        self.assertFalse(HTTPXClientInstrumentor()._is_instrumented_by_opentelemetry)

    @unittest.skipUnless(has("requests", "opentelemetry.instrumentation.requests"), "without requests")
    def test_the_sdk_does_not_trace_its_own_sending(self) -> None:
        import requests

        self.start_tracing()
        requests.get(f"{self.url}/x", timeout=5)
        port = self.ingest.url.rsplit(":", 1)[1]
        self.assertFalse(any(port in str(attrs(s)) for s in self.spans()))


if __name__ == "__main__":
    unittest.main()
