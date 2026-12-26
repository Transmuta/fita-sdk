"""The client, against a fake ingest on the machine itself."""

from __future__ import annotations

import ast
import io
import json
import logging
import logging.config
import os
import re
import subprocess
import sys
import time
import unittest
from contextlib import contextmanager
from pathlib import Path
from typing import Any

from fita import Client, _bridge
from fita._version import VERSION

from .fake_ingest import FakeIngest

KEY = "fita_br_sec_test1234567890"


def toggle(key: str, rules: list[Any], on: bool = True) -> dict[str, Any]:
    return {
        "key": key,
        "kind": "toggle",
        "variants": [{"key": "off", "value": "false"}, {"key": "on", "value": "true"}],
        "fallback": "off",
        "on": on,
        "rules": rules,
        "rest": "off",
    }


EVERYONE = {"who": {"kind": "everyone"}, "percent": 100, "split": {"on": 100}}


class Base(unittest.TestCase):
    def setUp(self) -> None:
        self._env = {k: v for k, v in os.environ.items() if k.startswith("FITA_")}
        for name in self._env:
            del os.environ[name]
        self.ingest = FakeIngest().start()
        self.stderr = io.StringIO()
        self.client: Client | None = None

    def tearDown(self) -> None:
        if self.client is not None:
            self.client.close(0.5)
        self.ingest.close()
        for name in [k for k in os.environ if k.startswith("FITA_")]:
            del os.environ[name]
        os.environ.update(self._env)

    def start(self, **options: Any) -> Client:
        # below the 1 s `fita.init` accepts, for the tests that wait for the next fetch
        interval = options.pop("flags_interval") if options.get("flags_interval") == 0.1 else None
        self.client = Client(stderr=self.stderr, flags_interval=interval)
        settings: dict[str, Any] = {
            "release": "r1",
            "key": KEY,
            "host": self.ingest.url,
            "logging": False,
            "flush_on_exit": False,
            "capture_uncaught": False,
            "service": "checkout",
        }
        settings.update(options)
        self.client.init(**settings)
        return self.client

    @property
    def warnings(self) -> str:
        return self.stderr.getvalue()


class Logs(Base):
    def test_go_in_batches_with_the_key_in_the_header_and_never_in_the_address(self) -> None:
        c = self.start()
        c.info("first", {"order": 1})
        c.warn("second", order=2)
        self.assertTrue(c.flush(2))
        [req] = self.ingest.wait_for("/v1/logs")
        self.assertEqual(req.headers["authorization"], f"Bearer {KEY}")
        self.assertEqual(req.headers["user-agent"], f"fita-sh-python/{VERSION}")
        self.assertEqual(req.headers["content-type"], "application/json")
        self.assertNotIn(KEY, req.path + req.query)
        first, second = req.json()
        self.assertEqual(first["message"], "first")
        self.assertEqual(first["level"], "info")
        self.assertEqual(first["order"], 1)
        self.assertEqual(first["service"], "checkout")
        self.assertEqual(first["env"], "production")
        self.assertRegex(first["dt"], r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z$")
        self.assertEqual(second["level"], "warn")
        self.assertEqual(second["order"], 2)

    def test_password_and_cpf_do_not_leave_even_if_before_send_puts_them_back(self) -> None:
        def before_send(item: dict[str, Any]) -> dict[str, Any]:
            item["data"]["senha"] = "put back"
            item["data"]["note"] = "cpf 529.982.247-25"
            return item

        c = self.start(before_send=before_send)
        c.info("charging", {"senha": "x", "cpf": "529.982.247-25", "token": "t"})
        c.flush(2)
        [log] = self.ingest.items("/v1/logs")
        self.assertEqual(log["senha"], "[redacted]")
        self.assertEqual(log["cpf"], "[redacted]")
        self.assertEqual(log["token"], "[redacted]")
        self.assertEqual(log["note"], "cpf [redacted]")
        self.assertNotIn("529", json.dumps(log))

    def test_before_send_can_drop_and_change(self) -> None:
        c = self.start(before_send=lambda item: None if item["data"]["message"] == "out" else item)
        c.info("out")
        c.info("stays")
        c.flush(2)
        self.assertEqual([log["message"] for log in self.ingest.items("/v1/logs")], ["stays"])

    def test_the_redact_option_allows_an_exact_name_and_warns_about_a_password(self) -> None:
        c = self.start(redact={"allow": ["card_brand", "password"], "fields": ["enrollment"]})
        c.info("x", card_brand="visa", password="p", enrollment="123")
        c.flush(2)
        [log] = self.ingest.items("/v1/logs")
        self.assertEqual(log["card_brand"], "visa")
        self.assertEqual(log["password"], "p")
        self.assertEqual(log["enrollment"], "[redacted]")
        self.assertIn("redact.allow lets password through", self.warnings)

    def test_below_the_minimum_level_does_not_leave(self) -> None:
        c = self.start(log_level="warn")
        c.debug("d")
        c.info("i")
        c.warn("w")
        c.error("e")
        c.flush(2)
        self.assertEqual([log["message"] for log in self.ingest.items("/v1/logs")], ["w", "e"])

    def test_outside_production_the_default_level_is_debug(self) -> None:
        c = self.start(env="staging")
        c.debug("d")
        c.flush(2)
        [log] = self.ingest.items("/v1/logs")
        self.assertEqual(log["env"], "staging")


@contextmanager
def clean_root_logging() -> Any:
    root = logging.getLogger()
    handlers, level = root.handlers[:], root.level
    for h in handlers:
        root.removeHandler(h)
    try:
        yield root
    finally:
        for h in root.handlers[:]:
            root.removeHandler(h)
        for h in handlers:
            root.addHandler(h)
        root.setLevel(level)


class Logging(Base):
    def test_what_the_app_writes_with_logging_also_goes_and_the_sdk_warning_does_not_come_back(self) -> None:
        with clean_root_logging() as root:
            root.setLevel(logging.INFO)
            c = self.start(logging=True)
            log = logging.getLogger("shop.orders")
            log.info("order %d confirmed", 88231, extra={"order": 88231, "senha": "x"})
            try:
                raise ValueError("went wrong")
            except ValueError:
                log.exception("failed")
            logging.getLogger("fita").warning("from the SDK itself")
            c.init()  # the warning about the repeated init goes to stderr, not to logging
            c.flush(2)
            logs = self.ingest.items("/v1/logs")
        self.assertEqual([x["message"] for x in logs], ["order 88231 confirmed", "failed"])
        first, second = logs
        self.assertEqual(first["logger"], "shop.orders")
        self.assertEqual(first["level"], "info")
        self.assertEqual(first["order"], 88231)
        self.assertEqual(first["senha"], "[redacted]")
        self.assertEqual(second["level"], "error")
        self.assertEqual(second["error"]["name"], "ValueError")
        self.assertIn("line", second["error"]["stack"])
        self.assertNotIn('raise ValueError("went wrong")', second["error"]["stack"])
        self.assertIn("fita.init was called again", self.warnings)

    def test_a_template_that_does_not_match_the_fields_is_the_app_s_error_and_not_ours(self) -> None:
        with clean_root_logging() as root:
            root.setLevel(logging.INFO)
            c = self.start(logging=True, log_level="warn")
            root.info("below the SDK's minimum")
            root.warning("login %(senha)s", {"senha": "s3cr3t0"})
            root.warning("login %(name)s", {"senha": "s3cr3t0"})
            c.flush(2)
            logs = self.ingest.items("/v1/logs")
        self.assertEqual([x["message"] for x in logs], ["login [redacted]"])
        self.assertIn("internal error in logging", self.warnings)

    def test_the_level_the_app_configured_decides(self) -> None:
        with clean_root_logging() as root:
            root.setLevel(logging.WARNING)
            c = self.start(logging=True)
            logging.getLogger("x").info("does not pass logging")
            logging.getLogger("x").warning("passes")
            c.flush(2)
            self.assertEqual([x["message"] for x in self.ingest.items("/v1/logs")], ["passes"])

    def test_basic_config_after_init_works_as_without_the_sdk(self) -> None:
        with clean_root_logging() as root:
            c = self.start(logging=True)
            stream = io.StringIO()
            logging.basicConfig(level=logging.INFO, stream=stream, format="%(message)s")
            self.assertEqual(root.level, logging.INFO)
            logging.getLogger("app").info("shows up in both")
            c.flush(2)
            self.assertEqual(stream.getvalue(), "shows up in both\n")
            self.assertEqual([x["message"] for x in self.ingest.items("/v1/logs")], ["shows up in both"])

    def test_dict_config_keeps_the_fita_handler(self) -> None:
        with clean_root_logging():
            c = self.start(logging=True)
            logging.config.dictConfig(
                {
                    "version": 1,
                    "handlers": {"null": {"class": "logging.NullHandler"}},
                    "root": {"level": "INFO", "handlers": ["null"]},
                }
            )
            logging.getLogger("app.new_after_dict").info("after dictConfig")
            c.flush(2)
            self.assertEqual([x["message"] for x in self.ingest.items("/v1/logs")], ["after dictConfig"])

    def test_close_gives_logging_back_as_it_was(self) -> None:
        original = logging.basicConfig
        with clean_root_logging() as root:
            c = self.start(logging=True)
            self.assertEqual(len(root.handlers), 1)
            self.assertIsNot(logging.basicConfig, original)
            c.close(0.5)
            self.assertEqual(root.handlers, [])
            self.assertIs(logging.basicConfig, original)


def deep_failure() -> None:
    try:
        raise TimeoutError("database timeout")
    except TimeoutError as cause:
        raise ConnectionError("gateway down") from cause


class Errors(Base):
    def test_go_in_the_sentry_envelope_with_the_chain_and_the_person(self) -> None:
        c = self.start(release="v1")
        with c.with_user("u_1"):
            c.identify("u_1", email="ana@example.com")
            try:
                deep_failure()
            except ConnectionError as err:
                ident = c.capture_error(err, {"order": 7, "senha": "s"})
        self.assertRegex(ident or "", r"^[0-9a-f]{32}$")
        c.flush(2)
        [req] = self.ingest.wait_for("/api/1/envelope/")
        self.assertEqual(req.headers["content-type"], "application/x-sentry-envelope")
        self.assertEqual(
            req.headers["x-sentry-auth"],
            f"Sentry sentry_version=7, sentry_key={KEY}, sentry_client=fita-sh-python/{VERSION}",
        )
        self.assertNotIn("authorization", req.headers)
        header, item, body, _ = req.body.split("\n")
        self.assertEqual(json.loads(header)["event_id"], ident)
        self.assertEqual(json.loads(item)["length"], len(body.encode("utf-8")))
        event = json.loads(body)
        self.assertEqual(event["platform"], "python")
        self.assertEqual(event["environment"], "production")
        self.assertEqual(event["release"], "v1")
        self.assertEqual(event["tags"]["service"], "checkout")
        self.assertEqual(event["user"], {"id": "u_1", "email": "ana@example.com"})
        self.assertEqual(event["extra"], {"order": 7, "senha": "[redacted]"})
        values = event["exception"]["values"]
        self.assertEqual(
            [(v["type"], v["value"]) for v in values],
            [("TimeoutError", "database timeout"), ("ConnectionError", "gateway down")],
        )
        self.assertEqual(values[-1]["mechanism"], {"type": "generic", "handled": True})
        frames = values[-1]["stacktrace"]["frames"]
        self.assertEqual(frames[-1]["function"], "deep_failure")
        self.assertTrue(frames[-1]["in_app"])
        self.assertEqual(frames[-1]["abs_path"], __file__)
        self.assertNotIn("raise ConnectionError", body)

    def test_without_argument_inside_except_it_sends_what_is_being_handled(self) -> None:
        c = self.start()
        try:
            raise KeyError("gone")
        except KeyError:
            ident = c.capture_error()
        self.assertIsNotNone(ident)
        c.flush(2)
        event = json.loads(self.ingest.wait_for("/api/1/envelope/")[0].body.split("\n")[2])
        self.assertEqual(event["exception"]["values"][-1]["type"], "KeyError")

    def test_what_is_not_an_exception_becomes_the_message(self) -> None:
        c = self.start()
        c.capture_error("just a text")
        c.flush(2)
        event = json.loads(self.ingest.wait_for("/api/1/envelope/")[0].body.split("\n")[2])
        self.assertEqual(
            event["exception"]["values"],
            [{"type": "Error", "value": "just a text", "mechanism": {"type": "generic", "handled": True}}],
        )


class Flags(Base):
    def test_answer_right_away_fallback_until_the_rules_arrive_and_then_the_rule(self) -> None:
        self.ingest.rules = [toggle("new", [EVERYONE])]
        self.ingest.delay = 0.3
        c = self.start()
        self.assertFalse(c.flag("new", False))
        self.assertTrue(c.flag("no-rule", True))
        self.assertTrue(c.ready(3))
        self.assertTrue(c.flag("new", False))
        self.assertTrue(c.flag("new", True))
        [req] = self.ingest.at("/v1/flags/rules")
        self.assertEqual(req.query, "env=production")
        self.assertEqual(req.headers["authorization"], f"Bearer {KEY}")

    def test_the_off_flag_gives_its_fallback_and_variant_and_config_come_right(self) -> None:
        self.ingest.rules = [
            toggle("turned-off", [EVERYONE], on=False),
            {
                "key": "button",
                "kind": "variants",
                "variants": [{"key": "blue", "value": None}, {"key": "green", "value": None}],
                "fallback": "blue",
                "on": True,
                "rules": [{"who": {"kind": "everyone"}, "percent": 100, "split": {"green": 100}}],
                "rest": "blue",
            },
            {
                "key": "limit",
                "kind": "config",
                "variants": [{"key": "low", "value": "10"}, {"key": "high", "value": "100"}],
                "fallback": "low",
                "on": True,
                "rules": [{"who": {"kind": "everyone"}, "percent": 100, "split": {"high": 100}}],
                "rest": "low",
            },
        ]
        c = self.start()
        self.assertTrue(c.ready(3))
        self.assertFalse(c.flag("turned-off", True))
        self.assertEqual(c.variant("button", "x"), "green")
        self.assertEqual(c.variant("limit", "1"), "100")
        self.assertEqual(c.variant("none", "default"), "default")

    def test_inside_with_user_the_variant_goes_in_logs_and_errors_and_exposure_leaves_once_per_person(self) -> None:
        self.ingest.rules = [toggle("new", [EVERYONE])]
        c = self.start()
        c.ready(3)
        with c.with_user("u_1"):
            self.assertTrue(c.flag("new", False))
            self.assertTrue(c.flag("new", False))
            c.info("inside")
            c.capture_error(RuntimeError("x"))
        with c.with_user(2):
            c.flag("new", False)
        c.info("out")
        c.flush(2)
        logs = self.ingest.items("/v1/logs")
        self.assertEqual(logs[0]["user_id"], "u_1")
        self.assertEqual(logs[0]["flag.new"], "on")
        self.assertNotIn("user_id", logs[1])
        self.assertNotIn("flag.new", logs[1])
        event = json.loads(self.ingest.wait_for("/api/1/envelope/")[0].body.split("\n")[2])
        self.assertEqual(event["tags"]["flag.new"], "on")
        exposures = [e for e in self.ingest.items("/v1/events") if e["type"] == "exposure"]
        self.assertEqual(
            [(e["flag"], e["variant"], e["person_id"], e["visitor_id"], e["session_id"]) for e in exposures],
            [("new", "on", "u_1", "u_1", "server"), ("new", "on", "2", "2", "server")],
        )

    def test_the_rule_that_did_not_change_comes_back_as_304_by_the_etag(self) -> None:
        self.ingest.rules = [toggle("new", [EVERYONE])]
        c = self.start(flags_interval=0.1)
        c.ready(3)
        reqs = self.ingest.wait_for("/v1/flags/rules", 2)
        self.assertEqual(reqs[1].headers.get("if-none-match"), '"v1"')
        self.assertTrue(c.flag("new", False))

    def test_ready_gives_up_on_time_when_fita_does_not_answer(self) -> None:
        self.ingest.status["/v1/flags/rules"] = 503
        c = self.start()
        started = time.monotonic()
        self.assertFalse(c.ready(0.3))
        self.assertLess(time.monotonic() - started, 1.5)
        self.assertFalse(c.flag("new", False))

    def test_the_cohort_rule_asks_the_api(self) -> None:
        self.ingest.rules = [
            toggle("cohort", [{"who": {"kind": "cohort", "value": "vip"}, "percent": 100, "split": {"on": 100}}])
        ]
        c = self.start()
        c.ready(3)
        with c.with_user("u_1"):
            self.assertFalse(c.flag("cohort", False))
        [req] = self.ingest.wait_for("/v1/flags")
        self.assertEqual(req.json(), {"env": "production", "context": {"id": "u_1"}})


class Analytics(Base):
    def test_track_and_identify_leave_with_the_person_of_the_request(self) -> None:
        c = self.start()
        with c.with_user("u_9"):
            c.identify("u_9", email="ana@example.com", company="Shop X", name="Ana")
            c.track("purchased", {"revenue": 129.9, "order": 88231})
        c.track("no-user", plan="pro")
        c.track("")
        c.flush(2)
        identify, bought, anonymous = self.ingest.items("/v1/events")
        self.assertEqual(identify["type"], "identify")
        self.assertEqual(identify["traits"], {"email": "ana@example.com", "company": "Shop X"})
        self.assertEqual(identify["person_id"], "u_9")
        self.assertEqual(bought["type"], "event")
        self.assertEqual(bought["name"], "purchased")
        self.assertEqual(bought["properties"], {"revenue": 129.9, "order": 88231})
        self.assertEqual(bought["visitor_id"], "u_9")
        self.assertEqual(bought["session_id"], "server")
        self.assertEqual(bought["env"], "production")
        self.assertEqual(anonymous["visitor_id"], "server")
        self.assertEqual(anonymous["properties"], {"plan": "pro"})
        self.assertNotIn("person_id", anonymous)


class DoesNotGetInTheWay(Base):
    def test_without_a_key_it_does_not_start_warns_once_and_calls_do_nothing(self) -> None:
        self.client = Client(stderr=self.stderr)
        self.client.init(logging=False, flush_on_exit=False, capture_uncaught=False)
        self.client.init(logging=False, flush_on_exit=False, capture_uncaught=False)
        self.client.info("nothing")
        self.assertIsNone(self.client.capture_error(ValueError("x")))
        self.assertFalse(self.client.flag("x", False))
        self.assertFalse(self.client.ready(0.1))
        self.assertTrue(self.client.flush(0.1))
        self.assertEqual(self.warnings.count("no key"), 1)
        self.assertEqual(self.ingest.received, [])

    def test_the_api_key_does_not_send(self) -> None:
        self.start(key="fita_br_api_test1234567890")
        self.assertIn("the public API key does not send data", self.warnings)
        self.client.info("nothing")  # type: ignore[union-attr]
        self.client.flush(0.2)  # type: ignore[union-attr]
        self.assertEqual(self.ingest.received, [])

    def test_refuses_http_host_outside_the_machine(self) -> None:
        self.start(host="http://collector.example")
        self.assertIn("the host must use HTTPS", self.warnings)
        self.client.info("nothing")  # type: ignore[union-attr]
        self.assertEqual(self.ingest.received, [])

    def test_warns_when_the_public_key_is_used_on_the_server(self) -> None:
        self.start(key="fita_br_pub_test1234567890")
        self.assertIn("use the secret key", self.warnings)

    def test_strange_input_and_raising_before_send_break_nothing(self) -> None:
        class Weird:
            def __str__(self) -> str:
                raise RuntimeError("do not read me")

        loop: dict[str, Any] = {}
        loop["me"] = loop

        def broken(item: dict[str, Any]) -> dict[str, Any]:
            raise RuntimeError("I broke")

        c = self.start(before_send=broken)
        c.info(Weird(), {"x": Weird(), "loop": loop, "bytes": b"abc", 3: "number"})  # type: ignore[arg-type,dict-item]
        c.info("ok", None)
        c.capture_error(Weird())
        c.track(None)  # type: ignore[arg-type]
        c.identify(None)  # type: ignore[arg-type]
        self.assertFalse(c.flag(None, False))  # type: ignore[arg-type]
        with c.with_user(Weird()):  # type: ignore[arg-type]
            c.info("inside")
        c.init(made_up_option=1)
        c.flush(2)
        logs = self.ingest.items("/v1/logs")
        self.assertEqual(logs[0]["loop"], {"me": "[circular]"})
        self.assertEqual(logs[0]["bytes"], "[3 bytes]")
        self.assertEqual(logs[0]["3"], "number")
        self.assertIn("before_send raised", self.warnings)

    def test_unknown_option_warns(self) -> None:
        self.start(servce="x")
        self.assertIn("unknown option in fita.init, ignored: servce", self.warnings)

    def test_refusal_warns_once_with_the_reason_and_does_not_repeat(self) -> None:
        self.ingest.status["/v1/logs"] = 401
        c = self.start()
        c.info("a")
        c.flush(2)
        c.info("b")
        c.flush(2)
        self.assertEqual(len(self.ingest.at("/v1/logs")), 2)
        self.assertEqual(self.warnings.count("the key was rejected"), 1)

    def test_retries_when_fita_is_down(self) -> None:
        self.ingest.status["/v1/logs"] = 503
        c = self.start()
        c.info("a")
        self.ingest.wait_for("/v1/logs", 1)
        del self.ingest.status["/v1/logs"]
        self.assertTrue(c.flush(3))
        self.assertEqual([x["message"] for x in self.ingest.items("/v1/logs") if isinstance(x, dict)][-1:], ["a"])

    def test_in_development_it_writes_to_stderr_and_sends_nothing(self) -> None:
        c = self.start(env="development")
        c.info("local only", order=1)
        self.assertFalse(c.ready(0.1))
        c.flush(0.2)
        self.assertIn("(development, not sent) log", self.warnings)
        self.assertEqual(self.ingest.received, [])

    def test_the_environment_variable_wins_over_the_code(self) -> None:
        os.environ["FITA_SERVICE"] = "from-env"
        os.environ["FITA_RELEASE"] = "r9"
        os.environ["FITA_ENV"] = "staging"
        os.environ["FITA_LOG_LEVEL"] = "error"
        c = self.start(service="from-code", release="r1", env="production")
        c.warn("does not pass")
        c.error("passes")
        c.flush(2)
        [log] = self.ingest.items("/v1/logs")
        self.assertEqual((log["service"], log["release"], log["env"]), ("from-env", "r9", "staging"))

    def test_the_key_and_host_come_from_the_environment(self) -> None:
        os.environ["FITA_KEY"] = KEY
        os.environ["FITA_HOST"] = self.ingest.url
        self.client = Client(stderr=self.stderr)
        self.client.init(
            key="fita_br_sec_other12345678",
            host="https://wrong.example",
            logging=False,
            flush_on_exit=False,
            capture_uncaught=False,
        )
        self.client.info("arrived")
        self.client.flush(2)
        self.assertEqual(self.ingest.wait_for("/v1/logs")[0].headers["authorization"], f"Bearer {KEY}")

    def test_fita_enabled_false_turns_everything_off(self) -> None:
        os.environ["FITA_ENABLED"] = "false"
        c = self.start()
        c.info("nothing")
        c.flush(0.2)
        self.assertEqual(self.ingest.received, [])

    def test_after_close_nothing_leaves(self) -> None:
        c = self.start()
        self.assertTrue(c.close(1))
        c.info("afterwards")
        c.capture_error(ValueError("afterwards"))
        self.assertTrue(c.close(1))
        time.sleep(0.2)
        self.assertEqual(self.ingest.at("/v1/logs"), [])

    def test_a_full_queue_drops_the_lowest_level_first(self) -> None:
        self.ingest.status["/v1/logs"] = 503
        c = self.start(buffer_bytes=4000, log_level="debug")
        for i in range(20):
            c.debug(f"debug {i}", pad="x" * 100)
        c.error("the error stays", pad="x" * 100)
        self.assertIn("the logs queue is full", self.warnings)
        lane = c._lanes["logs"]
        kept = [json.loads(item.data)["message"] for item in lane._items]
        self.assertIn("the error stays", kept)


class TracingBridge(Base):
    """The connection to the tracing package, with a fake tracing package."""

    def setUp(self) -> None:
        super().setUp()
        self.calls: list[tuple[str, Any]] = []
        self.suppressed = 0
        test = self

        class Fake:
            def current(self) -> tuple[str, str]:
                return ("a" * 32, "b" * 16)

            def on_flag(self, name: str, variant: str) -> None:
                test.calls.append(("flag", (name, variant)))

            def on_user(self, id: str) -> None:
                test.calls.append(("user", id))

            def on_error(self, error: object) -> None:
                test.calls.append(("error", str(error)))

            def suppress(self, fn: Any, *args: Any) -> Any:
                test.suppressed += 1
                return fn(*args)

            def flush(self) -> None:
                test.calls.append(("flush", None))

        _bridge.tracing = Fake()

    def tearDown(self) -> None:
        _bridge.tracing = None
        super().tearDown()

    def test_log_and_error_carry_the_trace_and_flag_person_and_error_go_to_the_span(self) -> None:
        self.ingest.rules = [toggle("new", [EVERYONE])]
        c = self.start()
        c.ready(3)
        with c.with_user("u_1"):
            c.flag("new", False)
            c.info("inside")
            c.capture_error(RuntimeError("crashed"))
        c.flush(2)
        [log] = self.ingest.items("/v1/logs")
        self.assertEqual((log["trace_id"], log["span_id"]), ("a" * 32, "b" * 16))
        event = json.loads(self.ingest.wait_for("/api/1/envelope/")[0].body.split("\n")[2])
        self.assertEqual(event["contexts"]["trace"], {"trace_id": "a" * 32, "span_id": "b" * 16})
        self.assertIn(("user", "u_1"), self.calls)
        self.assertIn(("flag", ("new", "on")), self.calls)
        self.assertIn(("error", "crashed"), self.calls)
        self.assertIn(("flush", None), self.calls)

    def test_every_sdk_send_runs_outside_tracing(self) -> None:
        c = self.start()
        c.ready(3)
        c.info("x")
        c.flush(2)
        # the rules and the logs: every request went through suppress
        self.assertGreaterEqual(self.suppressed, 2)

    def test_the_sink_sends_clean_spans_to_v1_traces(self) -> None:
        # an explicit version: without it, the version comes from the environment (GITHUB_SHA, on CI)
        c = self.start(release="v1")
        assert _bridge.sink is not None
        cleaned = _bridge.sink.clean({"url.query": "token=abc&id=1", "senha": "x", "ok": 1})
        self.assertEqual(cleaned, {"url.query": "token=[redacted]&id=1", "senha": "[redacted]", "ok": 1})
        self.assertEqual(_bridge.sink.resource(), {"service": "checkout", "env": "production", "release": "v1"})
        _bridge.sink.send_spans({"resource": {"attributes": []}, "scopeSpans": []})
        c.close(2)
        [req] = self.ingest.wait_for("/v1/traces")
        self.assertEqual(req.json(), {"resourceSpans": [{"resource": {"attributes": []}, "scopeSpans": []}]})
        self.assertEqual(req.headers["authorization"], f"Bearer {KEY}")
        self.assertIsNone(_bridge.sink)

    def test_a_defect_in_the_tracing_package_does_not_reach_the_app(self) -> None:
        class Broken:
            def __getattr__(self, name: str) -> Any:
                def boom(*args: Any) -> Any:
                    raise RuntimeError("defect in the trace")

                return boom

        _bridge.tracing = Broken()  # type: ignore[assignment]
        c = self.start()
        with c.with_user("u_1"):
            c.flag("x", False)
            c.info("carries on")
            c.capture_error(ValueError("e"))
        self.assertTrue(True)


class Version(unittest.TestCase):
    def test_the_code_version_is_the_pyproject_one(self) -> None:
        text = (Path(__file__).resolve().parents[1] / "pyproject.toml").read_text(encoding="utf-8")
        match = re.search(r'^version = "([^"]+)"', text, re.MULTILINE)
        assert match is not None
        self.assertEqual(match.group(1), VERSION)
        import fita

        self.assertEqual(fita.__version__, VERSION)

    def test_the_main_package_does_not_import_anything_outside_the_standard_library(self) -> None:
        # Each integration imports only its own library, and only inside a function: an app that does not use
        # Django never loads Django because of Fita.
        integrations = {"django.py": {"django", "asgiref"}, "flask.py": {"flask"}, "rq.py": {"rq"}}
        src = Path(__file__).resolve().parents[1] / "src" / "fita"
        allowed = set(sys.stdlib_module_names) | {"fita", "__future__", "tomllib"}
        for path in [*src.glob("*.py"), *src.glob("_run/*.py")]:
            if path.name.startswith("_otel"):
                # the OpenTelemetry ones, which only fita.tracing imports
                continue
            tree = ast.parse(path.read_text(encoding="utf-8"))
            top = {id(node) for node in tree.body}
            for node in ast.walk(tree):
                if isinstance(node, ast.Import):
                    names = [alias.name.split(".")[0] for alias in node.names]
                elif isinstance(node, ast.ImportFrom) and node.level == 0 and node.module:
                    names = [node.module.split(".")[0]]
                else:
                    continue
                for name in names:
                    where = f"{path.name}:{node.lineno}"
                    if name in integrations.get(path.name, set()):
                        self.assertNotIn(id(node), top, f"{where} imports the library outside a function")
                    else:
                        self.assertIn(name, allowed, where)

    def test_importing_every_integration_loads_no_library(self) -> None:
        code = (
            "import sys, fita, fita.tracing, fita.django, fita.flask, fita.starlette, fita.fastapi, fita.celery, "
            "fita.rq, fita.structlog, fita.loguru, fita.run\n"
            "fita.init(key='fita_br_sec_test1234567890', host='http://127.0.0.1:9', flush_on_exit=False)\n"
            "libs = ('django', 'flask', 'celery', 'rq', 'structlog', 'loguru', 'starlette', 'fastapi', "
            "'opentelemetry', 'asyncio')\n"
            "print(','.join(m for m in libs if m in sys.modules))\n"
        )
        out = subprocess.run(
            [sys.executable, "-c", code],
            capture_output=True,
            text=True,
            timeout=30,
            env={**os.environ, "FITA_ENV": "test"},
        )
        self.assertEqual(out.stdout.strip(), "", out.stderr)


if __name__ == "__main__":
    unittest.main()
