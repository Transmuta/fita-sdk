"""The real Flask (the ``test`` group in ``uv.lock``): the 500, the user from ``flask_login``, the flags and
the trace, without a single line of Fita in the app."""

from __future__ import annotations

import os
import subprocess
import sys
import textwrap
import time
import unittest
from typing import Any

from .support import EVERYONE, KEY, Integration, attrs, toggle
from .test_metrics import DURATION, durations, points

try:
    import flask
    import flask_login

    HAS_FLASK = True
except ImportError:
    HAS_FLASK = False

try:
    import opentelemetry.sdk  # noqa: F401

    HAS_OTEL = True
except ImportError:
    HAS_OTEL = False


class Treated(Exception):
    pass


def make_app() -> Any:
    import fita

    app = flask.Flask("shop")
    app.secret_key = "test"
    app.logger.disabled = True  # the 500 Flask writes to stderr is just noise here
    login = flask_login.LoginManager(app)
    loads: list[str] = []
    app.config["loads"] = loads

    class User(flask_login.UserMixin):
        def __init__(self, id: str) -> None:
            self.id = id

    @login.request_loader
    def from_header(request: Any) -> Any:
        loads.append("x")
        who = request.headers.get("x-user")
        return User(who) if who else None

    @app.errorhandler(Treated)
    def treated(error: Exception) -> Any:
        return "handled", 409

    @app.get("/orders/<int:id>")
    def order(id: int) -> Any:
        fita.flag("new-checkout", False)
        if flask.request.args.get("read"):
            flask_login.current_user.is_authenticated  # noqa: B018 (the route reads the user)
        fita.info("order", id=id)
        if flask.request.args.get("crash"):
            raise ValueError(f"crashed on order {id}")
        if flask.request.args.get("handle"):
            raise Treated("the app handles it")
        return {"id": id}, 201, {"x-app": "1"}

    @app.get("/orders/<int:id>/seen")
    def seen(id: int) -> Any:
        fita.track("order seen", order=id)
        fita.info(f"step {id}", phone=fita.flag("phones", False))
        if flask.request.args.get("crash"):
            raise ValueError("crashed")
        return {}

    @app.get("/streamed/<int:id>")
    def streamed(id: int) -> Any:
        def body() -> Any:
            yield "a"
            time.sleep(0.1)
            yield "b"

        return body()

    fixed = flask.Response("always the same")

    @app.get("/fixed")
    def keep() -> Any:
        return fixed

    app.config["fixed"] = fixed
    return app


@unittest.skipUnless(HAS_FLASK, "without Flask")
class Flask(Integration):
    rules = [
        toggle("new-checkout", [EVERYONE]),
        toggle("phones", [{**EVERYONE, "who": {"kind": "device", "value": "mobile"}}]),
    ]

    def setUp(self) -> None:
        super().setUp()
        self.app = make_app()
        self.web = self.app.test_client()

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

    def test_the_500_goes_once_with_rule_person_and_flag(self) -> None:
        response = self.web.get("/orders/7?crash=1&read=1", headers={"x-user": "u_7"})
        self.assertEqual(response.status_code, 500)
        [event] = self.errors(1)
        self.assertEqual(event["exception"]["values"][-1]["value"], "crashed on order 7")
        self.assertEqual(event["exception"]["values"][-1]["mechanism"], {"type": "flask", "handled": False})
        self.assertEqual(event["transaction"], "/orders/<int:id>")
        self.assertEqual(event["user"], {"id": "u_7"})
        self.assertEqual(event["tags"]["flag.new-checkout"], "on")

    def test_what_an_errorhandler_treats_is_not_an_error_and_the_response_is_the_app_s(self) -> None:
        response = self.web.get("/orders/7?handle=1")
        self.assertEqual((response.status_code, response.get_data()), (409, b"handled"))
        response = self.web.get("/orders/7")
        self.assertEqual((response.status_code, response.headers["x-app"], response.get_json()), (201, "1", {"id": 7}))
        self.assertEqual(self.web.get("/gone").status_code, 404)
        self.assertEqual(self.errors(), [])

    def test_the_person_flask_login_already_loaded_and_never_one_more_load(self) -> None:
        self.web.get("/orders/1", headers={"x-user": "u_1"})
        self.web.get("/orders/2?read=1", headers={"x-user": "u_2"})
        self.web.get("/orders/3?read=1")
        logs = {log["id"]: log for log in self.logs()}
        self.assertNotIn("user_id", logs[1])
        self.assertEqual(logs[2]["user_id"], "u_2")
        self.assertNotIn("user_id", logs[3])
        self.assertEqual(logs[2]["flag.new-checkout"], "on")
        self.assertEqual(len(self.app.config["loads"]), 2)

    def test_nothing_of_one_request_leaks_into_the_next(self) -> None:
        import fita

        self.web.get("/orders/2?read=1", headers={"x-user": "u_2"})
        fita.info("outside the request")
        outside = next(log for log in self.logs() if log["message"] == "outside the request")
        self.assertNotIn("user_id", outside)
        self.assertNotIn("flag.new-checkout", outside)


@unittest.skipUnless(HAS_FLASK, "without Flask")
class FlaskMetrics(Integration):
    def setUp(self) -> None:
        super().setUp()
        self.app = make_app()

    def test_the_duration_by_rule_method_and_status_without_tracing(self) -> None:
        web = self.app.test_client()
        for path in ("/orders/1", "/orders/2?token=x", "/orders/3?crash=1", "/orders/4?handle=1", "/gone/88231"):
            web.get(path).close()
        web.post("/orders/5").close()
        self.client.flush(3)
        self.assertEqual(
            durations(self.ingest),
            [
                ("GET", "/orders/<int:id>", "201", 2),
                ("GET", "/orders/<int:id>", "409", 1),
                ("GET", "/orders/<int:id>", "500", 1),
                ("GET", None, "404", 1),
                ("POST", None, "405", 1),
            ],
        )
        self.assertNotIn("88231", "".join(r.body for r in self.ingest.at("/v1/metrics")))

    def test_the_duration_goes_to_the_end_of_a_streamed_body(self) -> None:
        self.assertEqual(self.app.test_client().get("/streamed/1").get_data(), b"ab")
        self.client.flush(3)
        [point] = points(self.ingest, DURATION)
        self.assertTrue(0.1 <= point["sum"] < 2, point["sum"])

    def test_a_response_the_app_keeps_and_returns_again_does_not_grow(self) -> None:
        web = self.app.test_client()
        for _ in range(20):
            web.get("/fixed").close()
        self.assertEqual(len(self.app.config["fixed"]._on_close), 1)
        self.client.flush(3)
        self.assertEqual(durations(self.ingest), [("GET", "/fixed", "200", 20)])

    def test_an_error_that_goes_to_the_server_counts_as_500_and_the_layers_measure_once(self) -> None:
        import fita.tracing

        self.app.config["PROPAGATE_EXCEPTIONS"] = True
        self.app.wsgi_app = fita.tracing.wsgi(self.app.wsgi_app)
        web = self.app.test_client()
        with self.assertRaises(ValueError):
            web.get("/orders/3?crash=1")
        web.get("/orders/1").close()
        self.client.flush(3)
        self.assertEqual(
            durations(self.ingest), [("GET", "/orders/<int:id>", "201", 1), ("GET", "/orders/<int:id>", "500", 1)]
        )


@unittest.skipUnless(HAS_FLASK and HAS_OTEL, "without Flask or the tracing extra")
class FlaskTracing(Integration):
    rules = [toggle("new-checkout", [EVERYONE])]

    def test_the_request_becomes_a_trace_with_rule_person_and_flag(self) -> None:
        self.start_tracing()
        web = make_app().test_client()
        response = web.get("/orders/9?crash=1&read=1&token=must-not-leak", headers={"x-user": "u_9"})
        self.assertEqual(response.status_code, 500)
        server = self.server_span()
        a = attrs(server)
        self.assertEqual(server["name"], "GET /orders/<int:id>")
        self.assertEqual(a["http.route"], "/orders/<int:id>")
        self.assertEqual(a["http.response.status_code"], 500)
        self.assertEqual(a["enduser.id"], "u_9")
        self.assertEqual(a["flag.new-checkout"], "on")
        self.assertEqual(a["url.query"], "crash=1&read=1&token=[redacted]")
        self.assertEqual(server["status"]["code"], 2)
        [log] = self.logs()
        self.assertEqual(log["trace_id"], server["traceId"])


@unittest.skipUnless(HAS_FLASK, "without Flask")
class FlaskImportedAfterInit(unittest.TestCase):
    def test_the_signals_connect_when_the_app_imports_flask_after_the_init(self) -> None:
        from .fake_ingest import FakeIngest

        ingest = FakeIngest().start()
        self.addCleanup(ingest.close)
        code = textwrap.dedent(
            """
            import sys, fita
            fita.init(flush_on_exit=False, logging=False)
            assert "flask" not in sys.modules
            import flask
            app = flask.Flask("x")

            @app.get("/")
            def home():
                raise RuntimeError("after init")

            print(app.test_client().get("/").status_code)
            fita.close(5)
            """
        )
        env = {**os.environ, "FITA_KEY": KEY, "FITA_HOST": ingest.url, "FITA_ENV": "test"}
        out = subprocess.run([sys.executable, "-c", code], capture_output=True, text=True, timeout=60, env=env)
        self.assertEqual(out.stdout.strip(), "500", out.stderr)
        [req] = ingest.at("/api/1/envelope/")
        self.assertIn("after init", req.body)


if __name__ == "__main__":
    unittest.main()
