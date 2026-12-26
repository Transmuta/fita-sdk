"""The real FastAPI and Starlette (the ``test`` group in ``uv.lock``): the 500, what the app handles, the user
from ``AuthenticationMiddleware``, the flags and the ASGI trace."""

from __future__ import annotations

import asyncio
import unittest
import warnings
from typing import Any

from .support import EVERYONE, Integration, attrs, toggle
from .test_metrics import DURATION, durations, points

# Starlette's TestClient warns that it prefers httpx2; httpx still works, and here it is just noise
warnings.filterwarnings("ignore", message=".*httpx2.*")

try:
    import fastapi
    from fastapi.testclient import TestClient
    from starlette.authentication import AuthCredentials, AuthenticationBackend, SimpleUser
    from starlette.middleware.authentication import AuthenticationMiddleware

    HAS_FASTAPI = True
except ImportError:
    HAS_FASTAPI = False

try:
    import opentelemetry.sdk  # noqa: F401

    HAS_OTEL = True
except ImportError:
    HAS_OTEL = False


class Treated(Exception):
    pass


def make_app() -> Any:
    import fita
    from fita.fastapi import FitaMiddleware

    class Header(AuthenticationBackend):  # type: ignore[misc]
        async def authenticate(self, conn: Any) -> Any:
            who = conn.headers.get("x-user")
            return (AuthCredentials(["auth"]), SimpleUser(who)) if who else None

    app = fastapi.FastAPI()

    @app.exception_handler(Treated)
    async def treated(request: Any, error: Exception) -> Any:
        return fastapi.responses.PlainTextResponse("handled", status_code=409)

    @app.get("/orders/{id}")
    async def order(id: int, crash: int = 0, handle: int = 0) -> Any:
        fita.flag("new-checkout", False)
        fita.info("order", id=id)
        if crash:
            raise ValueError(f"crashed on order {id}")
        if handle:
            raise Treated("the app handles it")
        if id == 404:
            raise fastapi.HTTPException(status_code=404)
        return fastapi.responses.JSONResponse({"id": id}, status_code=201, headers={"x-app": "1"})

    @app.get("/orders/{id}/seen")
    async def seen(id: int, crash: int = 0) -> Any:
        fita.track("order seen", order=id)
        fita.info(f"step {id}", phone=fita.flag("phones", False))
        if crash:
            raise ValueError("crashed")
        return {}

    @app.get("/sync/{id}")
    def sync(id: int) -> Any:
        fita.info("in the thread", id=id)
        raise KeyError("thread crash")

    shops = fastapi.APIRouter()

    @shops.get("/till/{id}")
    async def till(shop: int, id: int, tasks: fastapi.BackgroundTasks, crash: int = 0) -> Any:
        if crash:
            raise ValueError("crashed at the till")
        tasks.add_task(asyncio.sleep, 0.3)
        return {}

    app.include_router(shops, prefix="/shops/{shop}")
    app.add_middleware(AuthenticationMiddleware, backend=Header())
    app.add_middleware(FitaMiddleware)
    return app


@unittest.skipUnless(HAS_FASTAPI, "without FastAPI")
class FastAPI(Integration):
    rules = [
        toggle("new-checkout", [EVERYONE]),
        toggle("phones", [{**EVERYONE, "who": {"kind": "device", "value": "mobile"}}]),
    ]

    def setUp(self) -> None:
        super().setUp()
        self.web = TestClient(make_app(), raise_server_exceptions=False)

    def test_the_500_goes_once_with_route_person_and_flag(self) -> None:
        response = self.web.get("/orders/7?crash=1", headers={"x-user": "u_7"})
        self.assertEqual(response.status_code, 500)
        [event] = self.errors(1)
        self.assertEqual(event["exception"]["values"][-1]["value"], "crashed on order 7")
        self.assertEqual(event["exception"]["values"][-1]["mechanism"], {"type": "starlette", "handled": False})
        self.assertEqual(event["transaction"], "/orders/{id}")
        self.assertEqual(event["user"], {"id": "u_7"})
        self.assertEqual(event["tags"]["flag.new-checkout"], "on")
        [log] = self.logs()
        self.assertEqual((log["user_id"], log["flag.new-checkout"]), ("u_7", "on"))

    def test_the_event_and_the_error_say_which_route_and_never_the_address(self) -> None:
        self.assertEqual(self.web.get("/orders/7/seen?token=must-not-leak&crash=1").status_code, 500)
        self.client.flush(3)
        [event] = self.ingest.items("/v1/events")
        self.assertEqual((event["name"], event["path"]), ("order seen", "/orders/{id}/seen"))
        [error] = self.errors(1)
        self.assertEqual(error["request"], {"method": "GET", "url": "/orders/{id}/seen"})
        self.assertNotIn("must-not-leak", str(error))

    def test_the_browser_decides_the_flag_by_device(self) -> None:
        phone = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148 Safari/604.1"
        for agent in (phone, "curl/8"):
            self.web.get("/orders/1/seen", headers={"user-agent": agent})
        self.assertEqual([log["phone"] for log in self.logs()], [True, False])

    def test_the_breadcrumbs_are_the_request_s(self) -> None:
        for n in (1, 2):
            self.web.get(f"/orders/{n}/seen?crash=1")
        first, second = sorted(self.errors(2), key=lambda e: str(e["breadcrumbs"]))
        for error, step in ((first, "step 1"), (second, "step 2")):
            self.assertEqual([s["message"] for s in error["breadcrumbs"]["values"]], [step])
        self.assertIsNone(self.client._scopes.context)

    def test_a_sync_route_in_the_thread_pool_keeps_the_request_scope(self) -> None:
        self.assertEqual(self.web.get("/sync/3", headers={"x-user": "u_3"}).status_code, 500)
        [event] = self.errors(1)
        self.assertEqual(event["transaction"], "/sync/{id}")
        self.assertEqual(event["user"], {"id": "u_3"})
        [log] = self.logs()
        self.assertEqual(log["user_id"], "u_3")

    def test_what_the_app_treats_is_not_an_error_and_the_response_is_the_app_s(self) -> None:
        response = self.web.get("/orders/7?handle=1")
        self.assertEqual((response.status_code, response.text), (409, "handled"))
        response = self.web.get("/orders/7")
        self.assertEqual((response.status_code, response.headers["x-app"], response.json()), (201, "1", {"id": 7}))
        self.assertEqual(self.web.get("/orders/404").status_code, 404)
        self.assertEqual(self.errors(), [])

    def test_without_login_nobody(self) -> None:
        self.web.get("/orders/7")
        [log] = self.logs()
        self.assertNotIn("user_id", log)


@unittest.skipUnless(HAS_FASTAPI, "without FastAPI")
class FastAPIMetrics(Integration):
    def test_the_duration_by_route_method_and_status_without_tracing(self) -> None:
        web = TestClient(make_app(), raise_server_exceptions=False)
        for path in ("/orders/1", "/orders/2?token=x", "/orders/3?crash=1", "/orders/4?handle=1", "/nothing/88231"):
            web.get(path)
        web.get("/shops/88231/till/2")
        self.client.flush(3)
        self.assertEqual(
            durations(self.ingest),
            [
                ("GET", "/orders/{id}", "201", 2),
                ("GET", "/orders/{id}", "409", 1),
                ("GET", "/orders/{id}", "500", 1),
                ("GET", "/shops/{shop}/till/{id}", "200", 1),
                ("GET", None, "404", 1),
            ],
        )
        # the background task, after the response, is not part of its duration
        [shop] = [
            p for p in points(self.ingest, DURATION) if p["labels"].get("http.route") == "/shops/{shop}/till/{id}"
        ]
        self.assertLess(shop["sum"], 0.25)
        self.assertNotIn("88231", "".join(r.body for r in self.ingest.at("/v1/metrics")))

    def test_who_gave_up_before_the_response_has_no_status(self) -> None:
        import fita.tracing

        async def slow(scope: Any, receive: Any, send: Any) -> None:
            self.assertEqual((await receive())["type"], "http.disconnect")
            await send({"type": "http.response.start", "status": 200, "headers": []})
            await send({"type": "http.response.body", "body": b""})

        async def receive() -> Any:
            return {"type": "http.disconnect"}

        async def send(message: Any) -> None:
            pass

        async def run() -> None:
            await fita.tracing.asgi(slow)({"type": "http", "method": "GET", "path": "/"}, receive, send)
            await fita.tracing.asgi(slow)({"type": "websocket", "path": "/"}, receive, send)

        asyncio.run(run())
        self.client.flush(3)
        self.assertEqual(durations(self.ingest), [("GET", None, None, 1)])


@unittest.skipUnless(HAS_FASTAPI, "without FastAPI")
class TheEndOfTheServer(Integration):
    def test_the_lifespan_shutdown_sends_what_is_missing_and_can_happen_again(self) -> None:
        # with several processes, uvicorn re-raises SIGTERM without going through atexit: last chance to send
        for count in (1, 2):
            with TestClient(make_app()) as web:
                web.get("/orders/7")
            self.assertEqual(sum(d[3] for d in durations(self.ingest)), count)
            self.assertEqual(len(self.ingest.items("/v1/logs")), count)


@unittest.skipUnless(HAS_FASTAPI, "without FastAPI")
class FastAPIRoute(Integration):
    def test_the_route_of_an_included_router_comes_with_its_prefix(self) -> None:
        TestClient(make_app(), raise_server_exceptions=False).get("/shops/3/till/4?crash=1")
        [event] = self.errors(1)
        self.assertEqual(event["transaction"], "/shops/{shop}/till/{id}")


@unittest.skipUnless(HAS_FASTAPI, "without FastAPI")
class FastAPIWithoutPerson(Integration):
    options = {"capture_user": False}

    def test_capture_user_false_turns_the_person_off(self) -> None:
        TestClient(make_app()).get("/orders/7", headers={"x-user": "u_7"})
        [log] = self.logs()
        self.assertNotIn("user_id", log)


@unittest.skipUnless(HAS_FASTAPI and HAS_OTEL, "without FastAPI or the tracing extra")
class FastAPITracing(Integration):
    rules = [toggle("new-checkout", [EVERYONE])]

    def test_the_request_becomes_a_trace_with_route_person_flag_and_error(self) -> None:
        self.start_tracing()
        web = TestClient(make_app(), raise_server_exceptions=False)
        response = web.get(
            "/orders/9?crash=1&token=must-not-leak",
            headers={"x-user": "u_9", "traceparent": "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01"},
        )
        self.assertEqual(response.status_code, 500)
        server = self.server_span()
        a = attrs(server)
        self.assertEqual(server["name"], "GET /orders/{id}")
        self.assertEqual(server["traceId"], "0af7651916cd43dd8448eb211c80319c")
        self.assertEqual(server["parentSpanId"], "b7ad6b7169203331")
        self.assertEqual(a["http.route"], "/orders/{id}")
        self.assertEqual(a["http.response.status_code"], 500)
        self.assertEqual(a["enduser.id"], "u_9")
        self.assertEqual(a["flag.new-checkout"], "on")
        self.assertEqual(a["url.query"], "crash=1&token=[redacted]")
        self.assertEqual(server["status"]["code"], 2)
        [log] = self.logs()
        self.assertEqual(log["trace_id"], server["traceId"])
        [event] = self.errors(1)
        self.assertEqual(event["contexts"]["trace"]["span_id"], server["spanId"])

    def test_plain_asgi_through_fita_tracing_asgi(self) -> None:
        import fita.tracing

        self.start_tracing()

        async def app(scope: Any, receive: Any, send: Any) -> None:
            await send({"type": "http.response.start", "status": 204, "headers": []})
            await send({"type": "http.response.body", "body": b""})

        response = TestClient(fita.tracing.asgi(app)).get("/anything", headers={"user-agent": "test"})
        self.assertEqual(response.status_code, 204)
        server = self.server_span()
        a = attrs(server)
        self.assertEqual(server["name"], "GET")
        self.assertEqual(
            (a["url.path"], a["http.response.status_code"], a["user_agent.original"]), ("/anything", 204, "test")
        )
        self.assertEqual(server["status"]["code"], 0)


@unittest.skipUnless(HAS_FASTAPI, "without FastAPI")
class WithoutTracing(unittest.TestCase):
    def test_asgi_passes_straight_when_tracing_is_off(self) -> None:
        import fita.tracing

        async def app(scope: Any, receive: Any, send: Any) -> None:
            await send({"type": "http.response.start", "status": 200, "headers": []})
            await send({"type": "http.response.body", "body": b"ok"})

        self.assertEqual(TestClient(fita.tracing.asgi(app)).get("/").text, "ok")


if __name__ == "__main__":
    unittest.main()
