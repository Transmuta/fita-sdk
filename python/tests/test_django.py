"""The real Django (the ``django-*`` group in ``uv.lock``): the 500, the user, the flags and the trace, through
Django's test client, which goes through the same handler and the same middlewares."""

from __future__ import annotations

import asyncio
import pickle
import time
import unittest
from typing import Any

from .support import EVERYONE, Integration, attrs, toggle
from .test_metrics import DURATION, durations, points

try:
    import django
    from django.conf import settings

    HAS_DJANGO = True
except ImportError:
    HAS_DJANGO = False

try:
    import opentelemetry.sdk  # noqa: F401

    HAS_OTEL = True
except ImportError:
    HAS_OTEL = False


class User:
    is_authenticated = True

    def __init__(self, pk: int) -> None:
        self.pk = pk


class Anonymous:
    is_authenticated = False
    pk = None


loads: list[int] = []


def fake_auth(get_response: Any) -> Any:
    """Like ``AuthenticationMiddleware``: a lazy ``request.user``, which only loads when somebody reads it
    (and counts how many times it loaded)."""
    from django.utils.functional import SimpleLazyObject

    def middleware(request: Any) -> Any:
        def load() -> Any:
            loads.append(1)
            return User(42) if request.headers.get("x-user") else Anonymous()

        request.user = SimpleLazyObject(load)
        return get_response(request)

    return middleware


def boom(request: Any) -> Any:
    import fita

    fita.flag("new-checkout", False)
    if request.GET.get("read"):
        request.user.is_authenticated  # noqa: B018 (the view reads the user)
    fita.info("before the error")
    error = ValueError("crashed in django")
    fita.capture_error(error)
    raise error


def ok(request: Any, id: int) -> Any:
    from django.http import HttpResponse

    import fita

    if request.GET.get("read"):
        request.user.is_authenticated  # noqa: B018
    fita.info("order", id=id)
    return HttpResponse(f"order {id}", status=201, headers={"x-app": "1"})


def seen(request: Any, id: int) -> Any:
    from django.http import HttpResponse

    import fita

    fita.track("order seen", order=id)
    fita.info(f"step {id}", phone=fita.flag("phones", False))
    if request.GET.get("crash"):
        raise ValueError("crashed")
    return HttpResponse("")


async def async_boom(request: Any) -> Any:
    import fita

    fita.flag("new-checkout", False)
    raise KeyError("crashed in async")


def slow(request: Any) -> Any:
    from django.http import StreamingHttpResponse

    def body() -> Any:
        yield b"a"
        time.sleep(0.1)
        yield b"b"

    return StreamingHttpResponse(body())


def not_found(request: Any) -> Any:
    from django.http import Http404

    raise Http404("not there")


if HAS_DJANGO:
    from django.urls import path

    urlpatterns = [
        path("boom/", boom),
        path("async-boom/", async_boom),
        path("orders/<int:id>/", ok),
        path("orders/<int:id>/seen", seen),
        path("gone/", not_found),
        path("streamed/<int:id>/", lambda request, id: slow(request)),
    ]
    if not settings.configured:
        settings.configure(
            DEBUG=False,
            ALLOWED_HOSTS=["*"],
            ROOT_URLCONF=__name__,
            SECRET_KEY="test",
            MIDDLEWARE=["fita.django.FitaMiddleware", f"{__name__}.fake_auth"],
            INSTALLED_APPS=[],
            DATABASES={},
            LOGGING_CONFIG=None,
        )
        django.setup()


@unittest.skipUnless(HAS_DJANGO, "without Django")
class Django(Integration):
    rules = [
        toggle("new-checkout", [EVERYONE]),
        toggle("phones", [{**EVERYONE, "who": {"kind": "device", "value": "mobile"}}]),
    ]

    def setUp(self) -> None:
        super().setUp()
        loads.clear()
        from django.test import Client

        self.web = Client(raise_request_exception=False)

    def test_the_500_goes_once_with_route_person_and_flag_and_the_response_is_django_s(self) -> None:
        response = self.web.get("/boom/?read=1", headers={"x-user": "1"})
        self.assertEqual(response.status_code, 500)
        [event] = self.errors(1)
        self.assertEqual(event["exception"]["values"][-1]["value"], "crashed in django")
        # the app's capture_error came first: the error went only once, as handled by the app
        self.assertEqual(event["exception"]["values"][-1]["mechanism"]["type"], "generic")
        self.assertEqual(event["user"], {"id": "42"})
        self.assertEqual(event["tags"]["flag.new-checkout"], "on")
        [log] = self.logs()
        self.assertEqual(log["user_id"], "42")
        self.assertEqual(log["flag.new-checkout"], "on")

    def test_the_500_without_capture_error_is_unhandled_with_the_route(self) -> None:
        response = self.web.get("/async-boom/")
        self.assertEqual(response.status_code, 500)
        [event] = self.errors(1)
        self.assertEqual(event["exception"]["values"][-1]["mechanism"], {"type": "django", "handled": False})
        self.assertEqual(event["transaction"], "/async-boom/")
        self.assertEqual(event["tags"]["flag.new-checkout"], "on")

    def test_the_event_and_the_error_say_which_route_and_never_the_address(self) -> None:
        self.assertEqual(self.web.get("/orders/7/seen?token=must-not-leak&crash=1").status_code, 500)
        self.client.flush(3)
        [event] = self.ingest.items("/v1/events")
        self.assertEqual((event["name"], event["path"]), ("order seen", "/orders/<int:id>/seen"))
        [error] = self.errors(1)
        self.assertEqual(error["request"], {"method": "GET", "url": "/orders/<int:id>/seen"})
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

    def test_404_is_not_an_error(self) -> None:
        self.assertEqual(self.web.get("/gone/").status_code, 404)
        self.assertEqual(self.errors(), [])

    def test_the_sdk_never_loads_the_person_itself(self) -> None:
        response = self.web.get("/orders/7/", headers={"x-user": "1"})
        self.assertEqual(response.status_code, 201)
        self.assertEqual(response["x-app"], "1")
        self.assertEqual(response.content, b"order 7")
        self.assertEqual(loads, [])
        [log] = self.logs()
        self.assertNotIn("user_id", log)

    def test_the_person_the_app_loaded_goes_in_the_logs(self) -> None:
        self.web.get("/orders/7/?read=1", headers={"x-user": "1"})
        [log] = self.logs()
        self.assertEqual(log["user_id"], "42")
        self.assertEqual(loads, [1])

    def test_anonymous_is_nobody(self) -> None:
        self.web.get("/orders/7/?read=1")
        [log] = self.logs()
        self.assertNotIn("user_id", log)


@unittest.skipUnless(HAS_DJANGO, "without Django")
class DjangoWithoutPerson(Integration):
    options = {"capture_user": False}

    def test_capture_user_false_turns_the_person_off(self) -> None:
        from django.test import Client

        Client().get("/orders/7/?read=1", headers={"x-user": "1"})
        [log] = self.logs()
        self.assertNotIn("user_id", log)


@unittest.skipUnless(HAS_DJANGO, "without Django")
class DjangoAsync(Integration):
    def test_the_async_view_through_the_async_client(self) -> None:
        import asyncio

        from django.test import AsyncClient

        async def run() -> int:
            response = await AsyncClient(raise_request_exception=False).get("/async-boom/")
            return int(response.status_code)

        self.assertEqual(asyncio.run(run()), 500)
        [event] = self.errors(1)
        self.assertEqual(event["exception"]["values"][-1]["value"], "'crashed in async'")
        self.assertEqual(event["transaction"], "/async-boom/")


@unittest.skipUnless(HAS_DJANGO, "without Django")
class DjangoMetrics(Integration):
    def test_the_duration_by_route_method_and_status_without_tracing(self) -> None:
        from django.test import Client

        web = Client(raise_request_exception=False)
        for url in ("/orders/1/", "/orders/2/?token=x", "/boom/", "/gone/", "/nothing/88231/"):
            web.get(url)
        self.assertEqual(b"".join(web.get("/streamed/7/").streaming_content), b"ab")
        self.client.flush(3)
        self.assertEqual(
            durations(self.ingest),
            [
                ("GET", "/boom/", "500", 1),
                ("GET", "/gone/", "404", 1),
                ("GET", "/orders/<int:id>/", "201", 2),
                ("GET", "/streamed/<int:id>/", "200", 1),
                ("GET", None, "404", 1),
            ],
        )
        [slow] = [p for p in points(self.ingest, DURATION) if p["labels"].get("http.route") == "/streamed/<int:id>/"]
        self.assertTrue(0.1 <= slow["sum"] < 2, slow["sum"])
        self.assertNotIn("88231", "".join(r.body for r in self.ingest.at("/v1/metrics")))

    def test_async_and_who_gave_up(self) -> None:
        from django.test import AsyncClient, AsyncRequestFactory

        from fita.django import FitaMiddleware

        async def forever(request: Any) -> Any:
            await asyncio.sleep(30)

        async def run() -> None:
            await AsyncClient(raise_request_exception=False).get("/async-boom/")
            task = asyncio.ensure_future(FitaMiddleware(forever)(AsyncRequestFactory().get("/slow/")))
            await asyncio.sleep(0.05)
            task.cancel()
            with self.assertRaises(asyncio.CancelledError):
                await task

        asyncio.run(run())
        self.client.flush(3)
        self.assertEqual(durations(self.ingest), [("GET", "/async-boom/", "500", 1), ("GET", None, None, 1)])

    def test_a_response_kept_in_a_cache_is_still_picklable_and_the_one_replaced_still_counts(self) -> None:
        from django.http import HttpResponse
        from django.test import RequestFactory

        from fita.django import FitaMiddleware

        response = FitaMiddleware(lambda request: HttpResponse("ok"))(RequestFactory().get("/x/"))
        copy = pickle.loads(pickle.dumps(response))
        self.assertEqual(copy.content, b"ok")
        copy.close()
        # nobody closes the response: an outer middleware replaced it with another one
        del response
        self.client.flush(3)
        self.assertEqual(durations(self.ingest), [("GET", None, "200", 1)])


@unittest.skipUnless(HAS_DJANGO and HAS_OTEL, "without Django or the tracing extra")
class DjangoTracing(Integration):
    rules = [toggle("new-checkout", [EVERYONE])]

    def test_the_request_becomes_a_trace_with_route_person_flag_and_error(self) -> None:
        from django.test import Client

        self.start_tracing()
        response = Client(raise_request_exception=False).get(
            "/boom/?read=1&token=must-not-leak",
            headers={"x-user": "1", "traceparent": "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01"},
        )
        self.assertEqual(response.status_code, 500)
        server = self.server_span()
        a = attrs(server)
        self.assertEqual(server["name"], "GET /boom/")
        self.assertEqual(server["traceId"], "0af7651916cd43dd8448eb211c80319c")
        self.assertEqual(a["http.route"], "/boom/")
        self.assertEqual(a["http.response.status_code"], 500)
        self.assertEqual(a["enduser.id"], "42")
        self.assertEqual(a["flag.new-checkout"], "on")
        self.assertEqual(a["url.query"], "read=1&token=[redacted]")
        self.assertEqual(server["status"]["code"], 2)
        [log] = self.logs()
        self.assertEqual(log["trace_id"], server["traceId"])
        [event] = self.errors(1)
        self.assertEqual(event["contexts"]["trace"]["trace_id"], server["traceId"])

    def test_the_route_has_no_values(self) -> None:
        from django.test import Client

        self.start_tracing()
        Client().get("/orders/7/")
        server = self.server_span()
        self.assertEqual(server["name"], "GET /orders/<int:id>/")
        self.assertEqual(attrs(server)["http.response.status_code"], 201)
        self.assertEqual(server["status"]["code"], 0)


if __name__ == "__main__":
    unittest.main()
