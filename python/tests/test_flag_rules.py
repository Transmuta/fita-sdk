"""The flag rules in memory: fetching them, the backoff when Fita fails, the cohort question and the
exposure."""

from __future__ import annotations

import json
import time
import unittest
from typing import Any
from unittest import mock

from fita import _flag_rules
from fita._flag_rules import FlagRules
from fita._scope import Scope

from .test_client import EVERYONE, Base, toggle

COHORT = {"who": {"kind": "cohort", "value": "vip"}, "percent": 100, "split": {"on": 100}}
RULES = "/v1/flags/rules"


class Rules(Base):
    """One fetch at a time, without the thread: ``_fetch`` says how long to wait until the next one."""

    def rules(self, **options: Any) -> FlagRules:
        c = self.start(env="development")
        assert c._config is not None
        c._config.dry_run = False
        self.exposed: list[tuple[str, str, str]] = []
        rules = FlagRules(c._config, c._guard, lambda *exposure: self.exposed.append(exposure))
        self.addCleanup(rules.close)
        return rules

    def answer(self, status: int, body: bytes = b"", etag: str | None = None) -> Any:
        return mock.patch.object(_flag_rules, "http_get", return_value=(status, etag, body))

    def test_a_refused_key_warns_and_waits_five_minutes(self) -> None:
        rules = self.rules()
        for status, reason in ((401, "the key was rejected"), (403, "the plan does not include the product")):
            self.ingest.status[RULES] = status
            self.assertEqual(rules._fetch(), 300.0)
            self.assertIn(reason, self.warnings)
        self.assertFalse(rules.wait(0))

    def test_the_wait_grows_while_fita_fails_and_starts_over_when_it_answers(self) -> None:
        rules = self.rules()
        self.ingest.status[RULES] = 500
        self.assertEqual([rules._fetch() for _ in range(4)], [1.0, 2.0, 4.0, 8.0])
        rules._backoff = 250.0
        self.assertEqual(rules._fetch(), 300.0)
        del self.ingest.status[RULES]
        # the 30 s interval, give or take 10%
        self.assertTrue(27.0 <= rules._fetch() <= 33.0)
        self.assertTrue(rules.wait(0))
        self.ingest.status[RULES] = 500
        self.assertEqual(rules._fetch(), 1.0)

    def test_an_answer_that_is_not_the_expected_keeps_the_last_rules(self) -> None:
        rules = self.rules()
        self.ingest.rules = [toggle("new", [EVERYONE])]
        rules._fetch()
        with self.answer(200, b"<html>proxy</html>"):
            self.assertEqual(rules._fetch(), 1.0)
        self.assertEqual(rules.decide("new", None)["variant"], "on")  # type: ignore[index]

    def test_a_rule_with_another_shape_is_left_out_and_the_good_one_stays(self) -> None:
        rules = self.rules()
        body = json.dumps({"flags": [{"key": "crooked"}, None, toggle("new", [EVERYONE])]}).encode()
        with self.answer(200, body):
            rules._fetch()
        self.assertIsNone(rules.decide("crooked", None))
        self.assertIsNotNone(rules.decide("new", None))
        with self.answer(200, b'{"flags": 3}'):
            rules._fetch()
        self.assertIsNone(rules.decide("new", None))

    def test_a_schema_it_does_not_know_keeps_the_last_rules_and_asks_again(self) -> None:
        rules = self.rules()
        with self.answer(200, json.dumps({"schema": 1, "flags": [toggle("new", [EVERYONE])]}).encode(), "one"):
            rules._fetch()
        for body in (b'{"schema": 2, "flags": []}', b"[]"):
            with self.answer(200, body, "two") as get:
                # at the normal interval, and without the etag of what was refused
                self.assertTrue(27.0 <= rules._fetch() <= 33.0)
                self.assertEqual(get.call_args.args[1]["if-none-match"], "one")
        self.assertIsNotNone(rules.decide("new", None))
        self.assertEqual(self.warnings.count("newer shape than this SDK knows"), 1)

    def test_the_exposure_goes_again_after_a_day_and_the_memory_has_a_ceiling(self) -> None:
        rules = self.rules()
        self.ingest.rules = [toggle("new", [EVERYONE])]
        rules._fetch()
        clock = [1000.0]
        with (
            mock.patch.object(_flag_rules.time, "monotonic", lambda: clock[0]),
            mock.patch.object(_flag_rules, "MAX_EXPOSURES", 2),
        ):
            for _ in range(2):
                rules.decide("new", Scope(user={"id": "a"}))
            self.assertEqual(self.exposed, [("new", "on", "a")])
            clock[0] += 24 * 60 * 60 + 1
            rules.decide("new", Scope(user={"id": "a"}))
            self.assertEqual(len(self.exposed), 2)
            for person in "bcde":
                rules.decide("new", Scope(user={"id": person}))
            self.assertLessEqual(len(rules._exposures), 3)


class Cohort(Base):
    def ready(self) -> Any:
        self.ingest.rules = [toggle("cohort", [COHORT])]
        c = self.start()
        self.assertTrue(c.ready(3))
        return c

    def ask(self, c: Any, body: dict[str, Any] | bytes, status: int = 200) -> mock.Mock:
        """One lookup, with the API's answer in place, until the thread that asks is done."""
        raw = body if isinstance(body, bytes) else json.dumps(body).encode()
        with mock.patch.object(_flag_rules, "http_post_json", return_value=(status, raw)) as post:
            with c.with_user("u_1"):
                c.flag("cohort", False)
            deadline = time.monotonic() + 3
            while c._flags._cohort_pending and time.monotonic() < deadline:
                time.sleep(0.005)
        return post

    def flag(self, c: Any) -> bool:
        with c.with_user("u_1"):
            return bool(c.flag("cohort", False))

    def test_the_answer_of_the_api_decides_for_a_minute_and_is_asked_once(self) -> None:
        c = self.ready()
        post = self.ask(c, {"flags": {"cohort": {"variant": "on", "value": "true"}}})
        self.assertEqual(post.call_count, 1)
        with mock.patch.object(_flag_rules, "http_post_json") as again:
            self.assertTrue(self.flag(c))
            again.assert_not_called()
            # expired, it still answers while the new one has not arrived
            later = time.monotonic() + 61
            with mock.patch.object(_flag_rules.time, "monotonic", lambda: later):
                self.assertTrue(self.flag(c))

    def test_the_email_and_the_company_of_identify_go_in_the_question(self) -> None:
        c = self.ready()
        with c.with_user("u_1"):
            c.identify("u_1", email="ana@example.com", company="Shop X", name="Ana")
            c.flag("cohort", False)
        [request] = self.ingest.wait_for("/v1/flags")
        self.assertEqual(request.json()["context"], {"id": "u_1", "email": "ana@example.com", "company": "Shop X"})

    def test_without_a_person_there_is_nothing_to_ask(self) -> None:
        c = self.ready()
        self.assertFalse(c.flag("cohort", True))
        self.assertEqual(self.ingest.at("/v1/flags"), [])

    def test_an_answer_that_is_not_the_expected_decides_without_the_cohort(self) -> None:
        answers: list[tuple[int, Any]] = [
            (500, {}),
            (200, b"<html>"),
            (200, {"flags": []}),
            (200, {"flags": {"cohort": {"variant": 3}}}),
        ]
        for status, body in answers:
            with self.subTest(body=body):
                c = self.ready()
                self.ask(c, body, status)
                self.assertFalse(self.flag(c))
                self.assertEqual(self.warnings, "")
                c.close(0.5)

    def test_many_people_at_once_do_not_open_a_thread_each(self) -> None:
        c = self.ready()
        with mock.patch.object(_flag_rules, "start_daemon") as start:
            for i in range(150):
                with c.with_user(i):
                    c.flag("cohort", False)
        self.assertEqual(start.call_count, 100)

    def test_without_a_thread_the_person_can_be_asked_about_again(self) -> None:
        c = self.ready()
        with mock.patch.object(_flag_rules, "start_daemon", side_effect=RuntimeError("no thread")):
            self.assertFalse(self.flag(c))
        self.assertEqual(c._flags._cohort_pending, set())

    def test_the_answers_kept_have_a_ceiling(self) -> None:
        c = self.ready()
        c._flags._cohort_answers = {str(i): (0.0, {}) for i in range(3)}
        with mock.patch.object(_flag_rules, "MAX_COHORT_ANSWERS", 2):
            self.ask(c, {"flags": {"cohort": {"variant": "on"}}})
        self.assertEqual(list(c._flags._cohort_answers), ['{"id":"u_1"}'])

    def test_after_close_the_last_rules_decide_without_asking_nor_exposing(self) -> None:
        self.ingest.rules = [toggle("cohort", [COHORT]), toggle("new", [EVERYONE])]
        c = self.start()
        self.assertTrue(c.ready(3))
        self.assertTrue(c.close(1))
        before = len(self.ingest.received)
        with c.with_user("u_new"):
            self.assertTrue(c.flag("new", False))
            # nobody answered for this user's cohort: decides as for someone outside the cohort, not the fallback
            self.assertEqual(c.variant("cohort", "fallback"), "off")
        self.assertFalse(c.flag("other", False))
        time.sleep(0.1)
        self.assertEqual(len(self.ingest.received), before)
        self.assertEqual(self.warnings, "")


class AfterFork(Base):
    """The child of a ``fork``, right here: what each part redoes."""

    def test_the_child_asks_again_and_a_closed_client_does_not(self) -> None:
        c = self.start(metrics="app")
        self.assertTrue(c.ready(3))
        c.metric("from.parent", 1)
        assert c._meter is not None
        parent = c._meter.aggregator
        c._pid = 0  # as in another process
        c._after_fork()
        self.ingest.wait_for(RULES, 2)
        self.assertIsNot(c._meter.aggregator, parent)
        self.assertTrue(c.flush(3))
        self.assertEqual(self.ingest.at("/v1/metrics"), [])
        c.close(0.5)
        before = len(self.ingest.at(RULES))
        c._pid = 0  # as in another process
        c._after_fork()
        time.sleep(0.1)
        self.assertEqual(len(self.ingest.at(RULES)), before)

    def test_without_a_thread_the_child_still_works(self) -> None:
        c = self.start()
        with (
            mock.patch("fita._flag_rules.start_daemon", side_effect=RuntimeError("no thread")),
            mock.patch("fita._meter.start_daemon", side_effect=RuntimeError("no thread")),
        ):
            c._pid = 0  # as in another process
            c._after_fork()
        c.info("from the child")
        self.assertTrue(c.flush(3))
        self.assertEqual([x["message"] for x in self.ingest.items("/v1/logs")], ["from the child"])


if __name__ == "__main__":
    unittest.main()
