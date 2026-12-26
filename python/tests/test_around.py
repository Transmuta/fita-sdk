"""What surrounds the code: the breadcrumbs of a request, the user in the app's threads, what an error and a tracked
event take from it, and the calls that come before ``fita.init``."""

from __future__ import annotations

import asyncio
import concurrent.futures
import io
import json
import os
import threading
import unittest
import uuid
from typing import Any

from fita import Client

from .support import EVERYONE, Integration, toggle


class Threads(Integration):
    options = {"metrics": "off"}

    def users(self) -> dict[str, str | None]:
        return {log["message"]: log.get("user_id") for log in self.logs()}

    def test_a_thread_started_inside_belongs_to_the_user(self) -> None:
        c = self.client
        seen: list[Any] = []

        class Own(threading.Thread):
            def run(self) -> None:
                c.info("subclass")

        with c.with_user("u_1"), c.with_fields(order=1):
            threads = [threading.Thread(target=lambda n: c.info(n), args=("function",)), Own()]
            for thread in threads:
                thread.start()
        for thread in threads:
            thread.join()
            seen.append("run" in thread.__dict__)
        thread = threading.Thread(target=lambda: c.info("outside"))
        thread.start()
        thread.join()
        self.assertEqual(self.users(), {"function": "u_1", "subclass": "u_1", "outside": None})
        self.assertEqual(seen, [False, False])

    def test_a_pool_belongs_to_whoever_submits_each_task(self) -> None:
        c = self.client
        with concurrent.futures.ThreadPoolExecutor(1) as pool:
            # the pool's thread is born inside the first user, and serves everybody
            for user in ("u_1", None, "u_2"):
                with c.with_user(user):
                    pool.submit(c.info, f"task {user}").result()

            async def main() -> None:
                with c.with_user("u_3"):
                    await asyncio.get_running_loop().run_in_executor(pool, c.info, "executor")

            asyncio.run(main())
        self.assertEqual(self.users(), {"task u_1": "u_1", "task None": None, "task u_2": "u_2", "executor": "u_3"})

    def test_two_requests_at_once_do_not_cross(self) -> None:
        c = self.client

        async def one(n: int) -> None:
            with c.with_user(n), c.with_fields(n=n):
                c.info(f"first {n}")
                await asyncio.sleep(0.001 * (n % 3))
                await asyncio.to_thread(c.info, f"second {n}")
                c.capture_error(ValueError(f"error {n}"))

        async def main() -> None:
            await asyncio.gather(*(one(n) for n in range(30)))

        asyncio.run(main())
        for log in self.logs():
            self.assertEqual((log["user_id"], str(log["n"])), (log["message"].split()[1],) * 2)
        for event in self.errors(30):
            n = event["user"]["id"]
            self.assertEqual(event["extra"], {"n": int(n)})
            self.assertEqual([s["message"] for s in event["breadcrumbs"]["values"]], [f"first {n}", f"second {n}"])

    def test_the_error_of_a_thread_says_who(self) -> None:
        def crash() -> None:
            raise ValueError("in the thread")

        quiet, threading.excepthook = threading.excepthook, lambda args: None
        self.addCleanup(setattr, threading, "excepthook", quiet)
        self.client.close(0)
        self.client = Client(stderr=self.stderr)
        self.client.init(key="fita_br_sec_test1234567890", host=self.ingest.url, logging=False, flush_on_exit=False)
        with self.client.with_user("u_1"):
            thread = threading.Thread(target=crash)
            thread.start()
        thread.join()
        [event] = self.errors(1)
        self.assertEqual(event["user"], {"id": "u_1"})
        self.assertEqual(event["exception"]["values"][-1]["mechanism"], {"type": "threading", "handled": False})

    def test_close_leaves_the_threads_as_they_were(self) -> None:
        self.client.close(0)
        self.assertEqual(threading.Thread.start.__module__, "threading")
        self.assertNotIn("_carry", concurrent.futures.ThreadPoolExecutor.submit.__code__.co_filename)


class Captured(Integration):
    options = {"ignore_errors": ["ignore me", BrokenPipeError], "keep_properties": ["plan"], "metrics": "off"}
    rules = [toggle("new", [EVERYONE])]

    def test_nothing_to_capture_says_so(self) -> None:
        self.assertIsNotNone(self.client.capture_error())
        [event] = self.errors(1)
        self.assertEqual(event["exception"]["values"][0]["value"], "No error was given (None)")

    def test_an_ignored_error_does_not_go_and_may_go_later(self) -> None:
        self.assertIsNone(self.client.capture_error(ValueError("please ignore me")))
        self.assertIsNone(self.client.capture_error(BrokenPipeError()))
        self.assertIsNotNone(self.client.capture_error(ValueError("another")))
        self.assertEqual(len(self.errors(1)), 1)

    def test_an_error_in_place_of_the_fields(self) -> None:
        try:
            try:
                raise ConnectionRefusedError(111, "refused")
            except OSError as cause:
                raise ValueError("payment failed") from cause
        except ValueError as error:
            self.client.error("failed", error)
            self.client.error("failed", error, order=1)
        first, second = self.logs()
        self.assertEqual((first["error"]["name"], first["error"]["message"]), ("ValueError", "payment failed"))
        self.assertEqual((first["error"]["cause"]["code"], first["error"]["cause"]["errno"]), ("ECONNREFUSED", 111))
        self.assertEqual((second["order"], second["error"]["name"]), (1, "ValueError"))

    def test_identify_keeps_only_the_named_properties_and_nobody_is_nobody(self) -> None:
        c = self.client
        with c.with_user("u_1", company="Shop X", properties={"plan": "free", "seats": 3}):
            c.identify("u_1", email="ana@example.com", properties={"plan": "pro", "secret note": "x"})
            scope = c._scopes.scope
            assert scope is not None
            self.assertEqual(scope.user["properties"], {"plan": "pro", "seats": 3, "secret note": "x"})
            self.assertEqual(scope.user["company"], "Shop X")
        c.identify(None)  # type: ignore[arg-type]
        c.flush(3)
        [event] = [e for e in self.ingest.items("/v1/events") if e["type"] == "identify"]
        self.assertEqual(event["traits"], {"email": "ana@example.com", "properties": {"plan": "pro"}})
        self.assertIn("identify needs the user's id", self.stderr.getvalue())

    def test_objects_that_raise_at_every_touch(self) -> None:
        c = self.client

        class Evil:
            def __getattribute__(self, name: str) -> Any:
                raise RuntimeError("evil")

        class Unreadable(Exception):
            def __getattr__(self, name: str) -> Any:
                raise RuntimeError(name)

            def __str__(self) -> str:
                raise RuntimeError("text")

        evil: Any = Evil()
        with c.with_user("u", email=evil), c.with_fields(evil), c.span("s", evil), c.with_heartbeat(evil):
            c.info("inside")
        self.assertIsNotNone(c.capture_error(Unreadable(), order=evil))
        self.assertEqual([log["message"] for log in self.logs()], ["inside"])
        [value] = self.errors(1)[0]["exception"]["values"]
        self.assertEqual((value["type"], value["value"]), ("Unreadable", "<Unreadable>"))

    def test_an_object_that_is_not_an_id_is_nobody(self) -> None:
        async def load() -> str:
            return "u_1"

        waiting = load()
        self.addCleanup(waiting.close)
        for wrong in (object(), waiting, lambda: "u_1"):
            with self.client.with_user(wrong):  # type: ignore[arg-type]
                self.client.info("x")
        with self.client.with_user(uuid.UUID(int=7)):  # type: ignore[arg-type]
            self.client.info("x")
        self.assertEqual(
            [log.get("user_id") for log in self.logs()], [None] * 3 + ["00000000-0000-0000-0000-000000000007"]
        )

    def test_the_trail_is_the_block_s_and_never_the_process_s(self) -> None:
        c = self.client
        c.info("of the process")
        c.capture_error(ValueError("outside"))
        with c.with_user("u_1"):
            c.debug("below the minimum")
            c.warn("password=hunter2")
            c.capture_error(ValueError("inside"))
        outside, inside = sorted(self.errors(2), key=lambda e: "user" in e)
        self.assertNotIn("breadcrumbs", outside)
        [step] = inside["breadcrumbs"]["values"]
        self.assertEqual((step["category"], step["level"]), ("log", "warning"))
        self.assertEqual(step["message"], "password=[redacted]")


class WithoutBreadcrumbs(Integration):
    options = {"breadcrumbs": False}

    def test_the_error_goes_without_them(self) -> None:
        with self.client.with_user("u_1"), self.client.with_fields(n=1):
            self.client.info("a step")
            self.client.capture_error(ValueError("x"))
        [event] = self.errors(1)
        self.assertNotIn("breadcrumbs", event)
        self.assertEqual((event["user"], event["extra"]), ({"id": "u_1"}, {"n": 1}))


class BurstCap(Integration):
    options = {"burst": {"max": 2, "period": 60}, "batch": {"interval": 60}}

    def test_what_was_dropped_is_said_once_at_the_flush(self) -> None:
        for i in range(5):
            self.client.info(f"log {i}")
        self.client.warn("a warning")
        logs = self.logs()
        self.assertEqual(
            [log["message"] for log in logs], ["log 0", "log 1", "a warning", "fita: 3 logs dropped by the burst cap"]
        )
        self.assertEqual((logs[-1]["fita.dropped"], logs[-1]["level"], logs[-1]["service"]), (3, "warn", "shop"))
        self.assertIn("(burst option)", self.stderr.getvalue())
        self.assertEqual(len(self.logs()), 4)


class BeforeInit(unittest.TestCase):
    def setUp(self) -> None:
        self.stderr = io.StringIO()
        self.client = Client(stderr=self.stderr)
        self.addCleanup(self.client.close, 0)

    def test_the_first_call_warns_once_and_answers_the_fallback(self) -> None:
        c = self.client
        self.assertTrue(c.flag("new", True))
        self.assertEqual(c.variant("kind", "a"), "a")
        self.assertEqual((c.get_all_flags(), c.get_browser_flags()), ({}, {}))
        c.info("x")
        c.heartbeat("x")
        c.identify("u_1")
        self.assertIsNone(c.capture_error(ValueError("x")))
        with c.with_user("u_1"), c.with_fields(n=1), c.span("s"):
            pass
        self.assertEqual(self.stderr.getvalue().count("was used before fita.init"), 1)
        self.assertIn("fita.flag was used before", self.stderr.getvalue())

    def test_an_app_that_turned_it_off_is_not_told(self) -> None:
        os.environ["FITA_ENABLED"] = "false"
        self.addCleanup(os.environ.pop, "FITA_ENABLED")
        self.client.info("x")
        self.assertEqual(self.stderr.getvalue(), "")


class BrowserFlags(Integration):
    rules = [
        {**toggle("public", [EVERYONE]), "client_side": True},
        {**toggle("internal", [EVERYONE]), "client_side": False},
    ]

    def test_only_what_the_browser_may_see_and_no_exposure(self) -> None:
        c = self.client
        with c.with_user("u_1"):
            self.assertEqual(c.get_browser_flags(), {"public": {"variant": "on", "value": "true"}})
            self.assertEqual(set(c.get_all_flags()), {"public", "internal"})
            c.info("x")
        [log] = self.logs()
        self.assertEqual([k for k in log if k.startswith("flag.")], [])
        self.assertEqual(self.ingest.items("/v1/events"), [])

    def test_a_fita_that_does_not_say_which_gives_none(self) -> None:
        assert self.client._flags is not None
        for rule in self.client._flags._rules.values():
            rule.pop("client_side")
        self.assertEqual(self.client.get_browser_flags(), {})
        self.assertIn("doesn't say which flags the browser may see", self.stderr.getvalue())

    def test_the_value_never_closes_the_script(self) -> None:
        value = {"a": "</script><!-- & \u2028 é"}
        text = self.client.to_html_json(value)
        self.assertFalse(set("<>&\u2028") & set(text))
        self.assertEqual(json.loads(text), value)
        for unreadable in (object(), float("nan"), {1, 2}):
            self.assertEqual(self.client.to_html_json(unreadable), "null")


class ByPropertyAndDevice(Integration):
    rules = [
        toggle("phones", [{**EVERYONE, "who": {"kind": "device", "value": "mobile"}}]),
        toggle("pro", [{**EVERYONE, "who": {"kind": "property", "prop": "plan", "op": "=", "value": "pro"}}]),
    ]

    def test_the_traits_decide(self) -> None:
        c = self.client
        with c.with_user("u_1", device="mobile", properties={"plan": "pro"}):
            self.assertTrue(c.flag("phones", False))
            self.assertTrue(c.flag("pro", False))
        with c.with_user("u_2", device="desktop"):
            self.assertFalse(c.flag("phones", True))
            self.assertFalse(c.flag("pro", True))


if __name__ == "__main__":
    unittest.main()
