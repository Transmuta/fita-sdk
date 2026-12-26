"""What the app must never feel: no public call raises, with odd input, with stderr closed or with the SDK off,
and one bad value does not take the others with it."""

from __future__ import annotations

import io
import threading
import unittest
from collections.abc import Iterator, Mapping
from typing import Any
from unittest import mock

from fita import Client
from fita._guard import Guard
from fita._redact import make_policy, redact

from .test_client import EVERYONE, Base, toggle


class Hostile(str):
    """An app text that breaks when read."""

    def __str__(self) -> str:
        raise ValueError("do not read me")


class HostileMapping(Mapping[str, Any]):
    """An app dictionary that breaks when iterated."""

    def __getitem__(self, key: str) -> Any:
        raise ValueError("do not read me")

    def __iter__(self) -> Iterator[str]:
        raise ValueError("do not read me")

    def __len__(self) -> int:
        return 1


class PublicCalls(Base):
    def test_a_mapping_that_raises_does_not_reach_the_app_and_the_rest_goes(self) -> None:
        c = self.start(metrics="app")
        broken = HostileMapping()
        c.info("bad fields", broken, order=7)
        self.assertIsNotNone(c.capture_error(ValueError("x"), broken, order=7))
        c.track("purchased", broken, order=7)
        c.metric("queue", 1, broken, gateway="pix")
        self.assertTrue(c.flush(3))
        [log] = self.ingest.items("/v1/logs")
        self.assertEqual((log["message"], log["order"]), ("bad fields", 7))
        [event] = self.ingest.items("/v1/events")
        self.assertEqual(event["properties"], {"order": 7})

    def test_one_value_that_cannot_be_read_does_not_take_the_whole_log(self) -> None:
        c = self.start()
        c.info("one bad field", {"bad": Hostile("x"), "list": [1, Hostile("y")], "order": 7})
        c.flush(3)
        [log] = self.ingest.items("/v1/logs")
        self.assertEqual((log["message"], log["order"]), ("one bad field", 7))
        self.assertEqual((log["bad"], log["list"]), ("[unreadable]", [1, "[unreadable]"]))

    def test_strange_timeouts_do_not_raise(self) -> None:
        c = self.start()
        self.assertFalse(Client(stderr=self.stderr).ready("now"))  # type: ignore[arg-type]
        self.assertTrue(c.ready(3))
        self.assertTrue(c.flush("now"))  # type: ignore[arg-type]
        self.assertTrue(c.close(None))  # type: ignore[arg-type]

    def test_with_user_takes_anything_and_async_too(self) -> None:
        import asyncio

        c = self.start()
        with c.with_user(None):  # type: ignore[arg-type]
            c.info("no user")

        async def inside() -> None:
            async with c.with_user(7):
                c.info("with a user")

        asyncio.run(inside())
        c.info("afterwards")
        c.flush(3)
        self.assertEqual([x.get("user_id") for x in self.ingest.items("/v1/logs")], [None, "7", None])

    def test_the_person_the_framework_cannot_tell_leaves_the_log_without_one(self) -> None:
        c = self.start()

        def broken() -> str:
            raise RuntimeError("invalid session")

        for resolve in (broken, lambda: "", lambda: None):
            token = c._enter_request(resolve)
            c.info("served")
            c._exit_request(token)
        c.flush(3)
        self.assertEqual([x.get("user_id") for x in self.ingest.items("/v1/logs")], [None] * 3)

    def test_the_library_signals_after_close_do_nothing(self) -> None:
        c = self.start(capture_uncaught=True)
        c.close(1)
        self.assertIsNone(c._enter_request(lambda: "u_1"))
        self.assertIsNone(c._capture_unhandled(ValueError("late"), "django"))
        self.assertIsNone(c._request_metrics)

    def test_a_cleanup_that_fails_does_not_stop_the_others(self) -> None:
        c = self.start()
        done: list[str] = []
        c._cleanups = [lambda: done.append("first"), lambda: 1 / 0]  # type: ignore[list-item,return-value]
        self.assertTrue(c.close(1))
        self.assertEqual(done, ["first"])

    def test_a_defect_in_the_metrics_does_not_hold_the_logs(self) -> None:
        c = self.start()
        c.info("goes anyway")
        with mock.patch.object(c._meter, "send", side_effect=RuntimeError("crashed")):
            self.assertTrue(c.flush(3))
        self.assertEqual(len(self.ingest.items("/v1/logs")), 1)
        self.assertIn("internal error in metrics, the app carries on: crashed", self.warnings)


class Redact(unittest.TestCase):
    def test_a_collection_that_raises_becomes_unreadable_alone(self) -> None:
        got = redact({"bad": HostileMapping(), "ok": 1, "nan": float("nan"), "f": len}, make_policy())
        self.assertEqual(got, {"bad": "[unreadable]", "ok": 1, "nan": "nan"})
        self.assertIsNone(redact(len, make_policy()))

    def test_the_options_with_the_wrong_shape_are_ignored(self) -> None:
        policy = make_policy({"fields": [3, "", "enrollment"], "allow": [3, "--", "cpf"], "patterns": True})
        self.assertTrue(policy.is_secret_name("enrollment"))
        self.assertFalse(policy.is_secret_name("cpf"))
        self.assertEqual(policy.released, [])


class TheGuard(unittest.TestCase):
    def test_a_closed_stderr_does_not_raise(self) -> None:
        stream = io.StringIO()
        stream.close()
        Guard(stream).warn("a", "nobody reads")

    def test_the_same_topic_warns_once_a_minute(self) -> None:
        out = io.StringIO()
        guard = Guard(out)
        clock = [1000.0]
        with mock.patch("fita._guard.time.monotonic", lambda: clock[0]):
            guard.warn("a", "first")
            guard.warn("a", "silent")
            guard.warn("b", "another topic")
            clock[0] += 61
            guard.warn("a", "again")
        self.assertEqual(out.getvalue(), "[fita] first\n[fita] another topic\n[fita] again\n")

    def test_a_call_from_inside_another_does_nothing_and_the_next_one_works(self) -> None:
        guard = Guard(io.StringIO())
        self.assertEqual(guard.run("outer", "x", lambda: guard.run("inner", "fallback", lambda: "ran")), "fallback")
        self.assertEqual(guard.run("later", "fallback", lambda: "ran"), "ran")

    def test_the_child_of_a_fork_does_not_wait_for_a_lock_left_in_the_parent(self) -> None:
        guard = Guard(io.StringIO())
        # the lock was left held by a thread that does not exist in the child
        holder = threading.Thread(target=guard._lock.acquire, daemon=True)
        holder.start()
        holder.join()
        guard.after_fork()
        warned = threading.Thread(target=guard.warn, args=("a", "out"), daemon=True)
        warned.start()
        warned.join(2)
        self.assertFalse(warned.is_alive())


class AfterClose(Base):
    def test_a_cohort_flag_still_answers_with_the_last_rules_without_asking(self) -> None:
        cohort = {"who": {"kind": "cohort", "value": "vip"}, "percent": 100, "split": {"on": 100}}
        self.ingest.rules = [toggle("cohort", [cohort, EVERYONE])]
        c = self.start()
        self.assertTrue(c.ready(3))
        c.close(1)
        with c.with_user("u_1"):
            self.assertTrue(c.flag("cohort", False))
        self.assertEqual(self.warnings, "")
        self.assertEqual(self.ingest.at("/v1/flags"), [])


if __name__ == "__main__":
    unittest.main()
