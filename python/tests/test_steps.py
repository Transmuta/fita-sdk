"""The outgoing requests as breadcrumbs, with the real clients: ``urllib``, ``requests``, ``urllib3`` and
``httpx``."""

from __future__ import annotations

import asyncio
import http.client
import importlib.util
import threading
import unittest
import urllib.error
import urllib.request
from typing import Any
from unittest import mock
from wsgiref.simple_server import WSGIRequestHandler, make_server

from fita import _steps

from .support import Integration

SECRET = "a1b2c3d4e5f6a7b8c9d0"


def has(name: str) -> bool:
    return importlib.util.find_spec(name) is not None


class Quiet(WSGIRequestHandler):
    def log_message(self, *args: Any) -> None:
        pass


class Outgoing(Integration):
    options: dict[str, Any] = {"metrics": "off"}

    def setUp(self) -> None:
        super().setUp()

        def app(environ: dict[str, Any], start_response: Any) -> list[bytes]:
            start_response("404 Not Found" if "gone" in environ["PATH_INFO"] else "200 OK", [])
            return [b"ok"]

        server = make_server("127.0.0.1", 0, app, handler_class=Quiet)
        threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        self.url = f"http://127.0.0.1:{server.server_address[1]}"

    def steps(self) -> list[tuple[Any, ...]]:
        context = self.client._scopes.context
        assert context is not None
        for step in context.trail.values():
            self.assertEqual((step["category"], step["type"]), ("http", "http"))
        return [
            (s["data"]["method"], s["data"]["url"].removeprefix(self.url), s["data"].get("status_code"))
            for s in context.trail.values()
        ]

    def test_urllib(self) -> None:
        urllib.request.urlopen(f"{self.url}/outside", timeout=5).close()
        with self.client.with_user("u_1"):
            urllib.request.urlopen(f"{self.url}/v1/{SECRET}?token=x", data=b"1", timeout=5).close()
            with self.assertRaises(urllib.error.HTTPError) as gone:
                urllib.request.urlopen(f"{self.url}/gone", timeout=5)
            gone.exception.close()
            self.assertEqual(self.steps(), [("POST", "/v1/[redacted]", 200), ("GET", "/gone", 404)])

    def test_a_request_that_never_answers_has_no_status(self) -> None:
        with self.client.with_user("u_1"):
            with self.assertRaises(urllib.error.URLError):
                urllib.request.urlopen("http://127.0.0.1:1/x", timeout=5)
            self.assertEqual(self.steps(), [("GET", "http://127.0.0.1:1/x", None)])

    def test_the_wrapper_of_a_client_closed_out_of_order_does_not_hide_the_answer(self) -> None:
        trail = self.client._trail
        first = _steps.Steps(lambda: None, False)._http_client(http.client)
        second = _steps.Steps(trail, False)._http_client(http.client)
        first()
        self.addCleanup(second)
        with self.client.with_user("u_1"):
            urllib.request.urlopen(f"{self.url}/a", timeout=5).close()
            self.assertEqual([step[2] for step in self.steps()], [200, 200])

    def test_the_sdk_s_own_requests_are_not_steps(self) -> None:
        with self.client.with_user("u_1"):
            self.client.error("x")
            self.client.flush(3)
            context = self.client._scopes.context
            assert context is not None
            self.assertEqual([s["category"] for s in context.trail.values()], ["log"])

    @unittest.skipUnless(has("requests"), "without requests")
    def test_requests_and_urllib3(self) -> None:
        import requests
        import urllib3

        with self.client.with_user("u_1"), requests.Session() as session, urllib3.PoolManager() as pool:
            # the second one goes on the same connection
            for path in ("/a", "/gone"):
                session.get(self.url + path, timeout=5)
            pool.request("PUT", f"{self.url}/b")
            self.assertEqual(self.steps(), [("GET", "/a", 200), ("GET", "/gone", 404), ("PUT", "/b", 200)])

    @unittest.skipUnless(has("httpx"), "without httpx")
    def test_httpx(self) -> None:
        import httpx

        async def main() -> None:
            async with httpx.AsyncClient() as client:
                await client.get(f"{self.url}/gone")

        with self.client.with_user("u_1"):
            httpx.get(f"{self.url}/a?token=x")
            asyncio.run(main())
            self.assertEqual(self.steps(), [("GET", "/a", 200), ("GET", "/gone", 404)])
        self.client.close(0)
        self.assertEqual(httpx.HTTPTransport.handle_request.__module__, "httpx._transports.default")

    def test_aiohttp(self) -> None:
        class Session:
            def _build_url(self, url: str) -> str:
                return f"https://api.example.com{url}"

            async def _request(self, method: str, url: str, **kwargs: Any) -> Any:
                if url == "/fails":
                    raise ConnectionError("down")
                return mock.Mock(status=204)

        steps = _steps.Steps(self.client._trail, False)
        undo = steps._aiohttp(mock.Mock(ClientSession=Session))
        with self.client.with_user("u_1"):
            asyncio.run(Session()._request("get", "/orders/7", json={}))
            with self.assertRaises(ConnectionError):
                asyncio.run(Session()._request("get", "/fails"))
            self.assertEqual(
                self.steps(),
                [("GET", "https://api.example.com/orders/7", 204), ("GET", "https://api.example.com/fails", None)],
            )
        undo()
        self.assertFalse(hasattr(Session._request, "__wrapped__"))

    def test_the_address_of_a_connection(self) -> None:
        def address(conn: Any, url: str = "/x") -> str:
            return _steps._address(conn, url, http.client.HTTPSConnection)

        tunnel = http.client.HTTPSConnection("proxy.internal", 3128)
        tunnel.set_tunnel("api.example.com", 443)
        self.assertEqual(address(tunnel), "https://api.example.com/x")
        self.assertEqual(address(http.client.HTTPConnection("a.example", 8080)), "http://a.example:8080/x")
        self.assertEqual(address(http.client.HTTPConnection("::1", 80)), "http://[::1]/x")
        self.assertEqual(address(tunnel, "http://b.example/y"), "http://b.example/y")

    def test_what_cannot_be_read_does_not_reach_the_app(self) -> None:
        class Broken:
            def __str__(self) -> str:
                raise RuntimeError("no")

        with self.client.with_user("u_1"):
            self.assertIsNone(_steps.Steps(self.client._trail, False).begin("GET", Broken()))


class FullPaths(Outgoing):
    options = {"metrics": "off", "breadcrumbs": {"full_paths": True}}

    def test_urllib(self) -> None:
        with self.client.with_user("u_1"):
            urllib.request.urlopen(f"{self.url}/v1/{SECRET}?token=x", timeout=5).close()
            self.assertEqual(self.steps(), [("GET", f"/v1/{SECRET}", 200)])


if __name__ == "__main__":
    unittest.main()
