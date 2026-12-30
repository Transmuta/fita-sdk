"""What a driver writes in a text and never leaves the app (``contract/driver_text.json``): the rule, from the file
itself, and each way a text has out of the app."""

from __future__ import annotations

import importlib.util
import logging
import re
import unittest
from collections.abc import Callable
from typing import Any

from fita._document import MONGO, ON_COLLECTION
from fita._query_log import is_query_logger
from fita._query_text import MODULES, REDIS, hide_query_values, hide_span_query
from fita._redact import make_policy, redact_item, redact_text
from fita._trail import Trail, short

from .cost import build, growth_of
from .support import Integration, attrs
from .test_contract import cases, read

DRIVER = read("driver_text.json")
# no option lets it through
POLICY = make_policy({"patterns": False, "allow": ["password"]})

ADDRESS = "postgres://shop:password@db.example:5432/shop"
CLEAN_ADDRESS = "postgres://shop:[redacted]@db.example:5432/shop"
ROW = 'duplicate key "users_email_key"\nDETAIL:  Key (email)=(ana@example.com) already exists.'
CLEAN_ROW = 'duplicate key "users_email_key"\nDETAIL:  Key (email)=([redacted]) already exists.'
TEXT = f"{ADDRESS} said {ROW}"
CLEAN = f"{CLEAN_ADDRESS} said {CLEAN_ROW}"


class DriverTextContract(unittest.TestCase):
    def _cost(self, c: dict[str, Any], hide: Callable[[str], str]) -> None:
        self.assertEqual(hide(build(c["input"])), build(c["expected"]))
        self.assertLessEqual(growth_of(hide, c["input"], DRIVER["cost_growth"]), DRIVER["cost_growth"]["max_ratio"])

    def test_a_quadratic_rule_fails_the_measure(self) -> None:
        """The measure itself: each ``ab`` looks for an end that isn't there."""

        missing = re.compile("z")

        def quadratic(text: str) -> None:
            at = text.find("ab")
            while at >= 0:
                missing.search(text, at)
                at = text.find("ab", at + 1)

        growth, pieces = DRIVER["cost_growth"], [["ab", 20000]]
        self.assertGreater(growth_of(quadratic, pieces, growth), growth["max_ratio"])
        self.assertLessEqual(growth_of(lambda text: text.count("ab"), pieces, growth), growth["max_ratio"])

    def test_the_file_has_real_cases(self) -> None:
        self.assertGreater(len(DRIVER["passwords"]), 10)
        self.assertGreater(len(DRIVER["rows"]), 20)
        self.assertGreater(len(DRIVER["statements"]), 20)
        self.assertGreater(len(DRIVER["query_logs"]), 40)
        self.assertGreater(len(DRIVER["query_loggers"]), 10)
        self.assertGreater(len(DRIVER["items"]), 5)
        self.assertGreater(len(DRIVER["queries"]), 20)
        self.assertGreater(len(DRIVER["query_names"]), 3)
        self.assertGreater(len(DRIVER["query_spans"]), 5)

    def test_the_commands_are_the_ones_of_the_contract(self) -> None:
        self.assertEqual(sorted(REDIS), sorted(DRIVER["redis_commands"]))
        self.assertEqual(sorted(MODULES), sorted(DRIVER["redis_modules"]))
        self.assertEqual(sorted(MONGO), sorted(DRIVER["mongodb_commands"]))
        self.assertEqual(sorted(ON_COLLECTION), sorted(DRIVER["mongodb_on_collection"]))

    def test_the_loggers_of_the_queries(self) -> None:
        for name in DRIVER["query_loggers"]:
            for known, logger in ((True, name), (True, f"{name}.x"), (True, f"{name}:x"), (False, f"{name}x")):
                self.assertEqual(is_query_logger(logger), known, logger)
        self.assertFalse(is_query_logger(None))

    def test_a_step_of_the_trail_from_the_logger_of_the_queries(self) -> None:
        trail = Trail()
        trail.log("debug", "('ana', 41)", "sqlalchemy.engine.Engine")
        trail.log("debug", "('ana', 41)", "app")
        trail.log("debug", "('ana', 41)")
        self.assertEqual([step["message"] for step in trail.values()], ["([redacted])", "('ana', 41)", "('ana', 41)"])

    def test_a_query_longer_than_what_goes_out_stops_being_read(self) -> None:
        got = hide_query_values("select 'ana', " + "é 'ana@example.com', " * 10_000, "postgresql")
        self.assertEqual(len(got), 32 * 1024 + 1)
        self.assertNotIn("ana", got)

    def test_names_with_a_digit_after_the_dot_are_read_once(self) -> None:
        names = [["users.2fa", 3500]]
        self._cost({"input": names, "expected": names}, lambda text: hide_query_values(text, "postgresql"))

    def test_the_parameter_asyncpg_refuses(self) -> None:
        start = "invalid input for query argument $1"
        for given, expected in (
            (f"{start}: 'ana' (expected str, got int)", f"{start}: [redacted] (expected str, got int)"),
            (f"{start}: 'x (a)\\nana' ('str' object)", f"{start}: [redacted] ('str' object)"),
            (f"{start} in element #2 of executemany() sequence: ['ana'] (no)\n  at", None),
            (f"{start}: 'ana@shop.example...", f"{start}: [redacted]"),
            (
                f"{start}: 'ana' (invalid UUID 'ana': length must be 32)",
                f"{start}: [redacted] (invalid UUID '[redacted]': length must be 32)",
            ),
            ('invalid UUID "o\'ana": no', 'invalid UUID "[redacted]": no'),
        ):
            hidden = redact_text(given, POLICY)
            self.assertEqual(
                hidden, expected or f"{start} in element #2 of executemany() sequence: [redacted] (no)\n  at"
            )
            self.assertEqual(redact_text(hidden, POLICY), hidden)
            self.assertNotIn("ana", redact_text(repr(ValueError(given)), POLICY))

    def test_unusual_spaces_around_a_secret(self) -> None:
        policy = make_policy(None)
        spaces = "\u00a0\ufeff\u1680\u2028\u2029\u202f\u205f\u3000" + "".join(map(chr, range(0x2000, 0x200B)))
        for text in (
            "token=password",
            "https://x.example/?a=1&token=password",
            '{token: "password"}',
            "postgres://shop:password@db.example/x",
        ):
            for space in spaces:
                written = f"{space}{text}{space}x"
                self.assertNotIn("password", redact_text(written, policy), ascii(written))
            # these two are part of the value
            for space in "\x85\x1c":
                self.assertNotIn(
                    "word", redact_text(text.replace("password", f"pass{space}word"), policy), ascii(space)
                )

    def test_the_filter_mongodb_repeats(self) -> None:
        start = "error processing query: ns=lab.usersTree: "
        end = (
            "Sort: {}\nProj: {}\n planner returned error :: caused by :: hint provided does not correspond to an index"
        )
        said = f'{start}$and\n    email $eq "ana@example.com"\n    n $gt 98765\n{end}'
        self.assertEqual(redact_text(said, POLICY), f"{start}[redacted]\n{end}")
        self.assertEqual(redact_text(repr(said), POLICY), repr(f"{start}[redacted]\n{end}"))
        self.assertEqual(redact_text(said[:80], POLICY), f"{start}[redacted]")

    def test_the_repr_of_an_error_of_mysql(self) -> None:
        for said in (
            "Variable 'sql_mode' can't be set to the value of 'ana'",
            "Unknown column 'ana@example.com' in 'where clause'",
            "Unknown database 'ana@example.com'",
            "Duplicate entry 'ana' for key 'u.email'",
            "Incorrect integer value: 'ana' for column 'n' at row 1",
            "Truncated incorrect DOUBLE value: 'ana'",
        ):
            for text in (repr(ValueError(1231, said)), repr(ValueError(f'(1231, "{said}")'))):
                hidden = redact_text(text, POLICY)
                self.assertNotIn("ana", hidden)
                self.assertIn("[redacted]", hidden)
        # a name stays
        name = repr(ValueError("(1054, \"Unknown column 'nome' in 'field list'\")"))
        self.assertEqual(redact_text(name, POLICY), name)

    def test_a_long_name_is_read_once(self) -> None:
        names = [["$1Unknown expression ", 1500]]
        self._cost({"input": names, "expected": names}, lambda text: redact_text(text, POLICY))

    def _assert_whole(self, text: str) -> None:
        policy = make_policy()
        for logger in (None, "gorm"):
            log = {"message": text, **({"logger": logger} if logger else {})}
            self.assertNotIn("notasecret", redact_item("log", log, policy)["message"])
            self.assertNotIn("notasecret", redact_text(short(text, logger), policy))
        item = {"message": "x", "sql": "select * from t where a = 1", "where": text.split("where ")[1]}
        self.assertNotIn("notasecret", redact_item("log", item, policy)["where"])
        for system in ("postgresql", "mysql", ""):
            _, attributes = hide_span_query("q", {"db.system.name": system, "db.query.text": text})
            self.assertNotIn("notasecret", redact_item("span", dict(attributes or {}), policy)["db.query.text"])

    def test_a_secret_with_no_quotes_in_a_statement_goes_whole(self) -> None:
        """Its digits are between dashes: nothing of it stays when the statement's rule takes the numbers."""
        value = "ab-4932-notasecret-77-x"
        for form in (
            f"Bearer {value}",
            "eyJab-41-x.eyJab-41-y.z-41-notasecret",
            f"{{token: {value}}}",
            f"[token] => {value}",
        ):
            with self.subTest(form):
                self._assert_whole(f"select * from t where a = {form}")
        for name in (
            "api_key: ",
            "token = ",
            "token : ",
            "token=",
            "`token` = ",
            '"token" = ',
            "[token] = ",
            "t.token != ",
            "token <> ",
        ):
            with self.subTest(name):
                self._assert_whole(f"select * from t where {name}{value} and b = 1")
        self.assertEqual(
            hide_query_values(f"select 1 from t where token = {value} and b = 1", "postgresql"),
            "select ? from t where token = ? and b = ?",
        )

    def test_a_list_under_a_secret_name_goes_whole(self) -> None:
        said = 'syntax error at or near "{"token":["notasecret\',\'8S-4932\']}"'
        self.assertNotIn("notasecret", redact_text(said, make_policy()))

    def test_a_step_follows_the_names_of_the_app(self) -> None:
        trail = Trail()
        trail.log("info", "select * from t where badge = ab-4932-notasecret-77-x")
        self.assertIn("notasecret", trail.values()[0]["message"])
        self.assertNotIn("notasecret", trail.values(make_policy(["badge"]))[0]["message"])

    def test_what_closes_around_a_secret_stays(self) -> None:
        for before, after in (("({token: ", "})"), ("[token = ", "]")):
            text = f"insert into t values {before}VALUE{after}"
            hidden = redact_text(text.replace("VALUE", "ab-4932-notasecret-77-x"), make_policy())
            self.assertEqual(hidden, text.replace("VALUE", "[redacted]"))

    def test_the_line_after_a_name_in_brackets_goes(self) -> None:
        text = "select * from t where a = [token] => ab-4932-notasecret-77-x and b = 1"
        self.assertEqual(redact_text(text, make_policy()), "select * from t where a = [token] => [redacted]")

    def test_what_is_not_a_broken_secret_stays(self) -> None:
        kept = "select * from t where token = ?::text and key = $1"
        self.assertEqual(hide_query_values(kept, "postgresql"), kept)
        for text in (
            "select * from t where token = [redacted] and a_b = [redacted]-x and key = $1",
            "the token: expired-yesterday",
        ):
            self.assertEqual(redact_text(text, make_policy()), text)

    def test_the_cost_of_a_broken_secret_grows_with_the_text(self) -> None:
        policy, rule = make_policy(), DRIVER["cost_growth"]
        for piece in ("token=", "token = a-b ", "select token = 8-1-x "):
            with self.subTest(piece):
                growth = growth_of(lambda text: redact_text(text, policy), [[piece, 1500]], rule)
                self.assertLessEqual(growth, rule["max_ratio"])

    def test_the_columns_of_a_key_go_up_to_1000_characters(self) -> None:
        self.assertEqual(redact_text(f" ({'ã' * 980})=(ana) x", POLICY), f" ({'ã' * 980})=([redacted]) x")
        far = f" ({'ã' * 1000})=(ana) x"
        self.assertEqual(redact_text(far, POLICY), far)


def _check(self: unittest.TestCase, c: dict[str, Any]) -> None:
    self.assertEqual(redact_text(c["input"], POLICY), c["expected"])
    self.assertEqual(redact_text(c["expected"], POLICY), c["expected"])


def _check_query_log(self: unittest.TestCase, c: dict[str, Any]) -> None:
    logger = {"logger": c["logger"]} if "logger" in c else {}
    for message in (c["input"], c["expected"]):
        self.assertEqual(redact_item("log", {**logger, "message": message}, POLICY)["message"], c["expected"])
    if not logger:
        self.assertEqual(redact_text(c["input"], POLICY), c["expected"])


def _check_item(self: unittest.TestCase, c: dict[str, Any]) -> None:
    self.assertEqual(redact_item(c["type"], c["input"], POLICY), c["expected"])
    self.assertEqual(redact_item(c["type"], c["expected"], POLICY), c["expected"])


def _check_step(self: unittest.TestCase, c: dict[str, Any]) -> None:
    trail = Trail()
    trail.log("info", c["input"])
    self.assertEqual([step["message"] for step in trail.values()], [c["expected"]])


def _check_query(self: unittest.TestCase, c: dict[str, Any]) -> None:
    system, operation = c.get("system", ""), c.get("operation", "")
    self.assertEqual(hide_query_values(c["input"], system, operation), c["expected"])
    self.assertEqual(hide_query_values(c["expected"], system, operation), c["expected"])


def _check_span(self: unittest.TestCase, c: dict[str, Any]) -> None:
    for span in (c["span"], c["expected"]):
        name, attributes = hide_span_query(span["name"], span["attributes"])
        self.assertEqual({"name": name, "attributes": attributes}, c["expected"])


def _check_cost(self: unittest.TestCase, c: dict[str, Any]) -> None:
    self._cost(c, lambda text: redact_text(text, POLICY))  # type: ignore[attr-defined]


def _check_query_cost(self: unittest.TestCase, c: dict[str, Any]) -> None:
    self._cost(c, lambda text: hide_query_values(text, c.get("system", "")))  # type: ignore[attr-defined]


cases(DriverTextContract, "passwords", DRIVER["passwords"], lambda c: c["name"], _check)
cases(DriverTextContract, "rows", DRIVER["rows"], lambda c: c["name"], _check)
cases(DriverTextContract, "statements", DRIVER["statements"], lambda c: c["name"], _check)
cases(DriverTextContract, "query_logs", DRIVER["query_logs"], lambda c: c["name"], _check_query_log)
cases(DriverTextContract, "items", DRIVER["items"], lambda c: c["name"], _check_item)
cases(DriverTextContract, "steps", DRIVER["steps"], lambda c: c["name"], _check_step)
cases(DriverTextContract, "cost", DRIVER["cost"], lambda c: c["name"], _check_cost)
cases(DriverTextContract, "queries", DRIVER["queries"], lambda c: c["name"], _check_query)
cases(DriverTextContract, "query_spans", DRIVER["query_spans"], lambda c: c["name"], _check_span)
cases(DriverTextContract, "query_cost", DRIVER["query_cost"], lambda c: c["name"], _check_query_cost)


class EveryPath(Integration):
    options = {"redact": {"patterns": False, "allow": ["password"]}, "logging": True}

    def assert_nothing_left(self) -> None:
        sent = "".join(r.body for path in ("/v1/logs", "/api/1/envelope/", "/v1/traces") for r in self.ingest.at(path))
        self.assertNotEqual(sent, "")
        self.assertNotIn("ana@example.com", sent)
        self.assertNotIn("shop:pass", sent)

    def test_a_log_its_fields_and_their_names(self) -> None:
        self.client.info(TEXT, note=TEXT, nested={"list": [TEXT]}, **{ROW: 1})
        logging.getLogger("shop").warning("could not save: %s", TEXT)
        first, second = self.logs()
        self.assertEqual(first["message"], CLEAN)
        self.assertEqual(first["note"], CLEAN)
        self.assertEqual(first["nested"], {"list": [CLEAN]})
        self.assertEqual(first[CLEAN_ROW], 1)
        self.assertEqual(second["message"], f"could not save: {CLEAN}")
        self.assert_nothing_left()

    def test_the_repr_of_an_error(self) -> None:
        error = ValueError("no column \"e\"\nLINE 1: select * from users whre e = 'ana@example.com'\n        ^")
        logging.getLogger("shop").error("failed: %r", error)
        self.client.info("failed", note=repr(error))
        first, second = self.logs()
        self.assertEqual(first["message"], 'failed: ValueError(\'no column "e"\\nLINE 1: [redacted]')
        self.assertEqual(second["note"], 'ValueError(\'no column "e"\\nLINE 1: [redacted]')
        self.assert_nothing_left()

    def test_an_error_its_cause_and_the_steps_before_it(self) -> None:
        with self.client.with_user("7"):
            self.client.info(TEXT)
            self.client.info(f'failed\nDETAIL:  Token "ana@example.com" is invalid. {"x" * 280}')
            # the cut of a step takes the end of the address away
            self.client.info(f"{'x' * 277} {ADDRESS}")
            try:
                try:
                    raise ValueError(TEXT)
                except ValueError as cause:
                    raise RuntimeError(f"no: {TEXT}") from cause
            except RuntimeError as error:
                self.client.error("failed", error)
                self.client.capture_error(error)
        [event] = self.errors(1)
        self.assertEqual([v["value"] for v in event["exception"]["values"]], [CLEAN, f"no: {CLEAN}"])
        steps = [step["message"] for step in event["breadcrumbs"]["values"]]
        self.assertEqual(steps[:2], [" ".join(CLEAN.split()), "failed DETAIL: [redacted]"])
        self.assertEqual(steps[2], f"{'x' * 277} postgres://shop:[reda…")
        log = self.logs()[-1]
        self.assertEqual(log["error"]["message"], f"no: {CLEAN}")
        self.assertIn(CLEAN, log["error"]["stack"])
        self.assertEqual(log["error"]["cause"]["message"], CLEAN)
        self.assert_nothing_left()

    @unittest.skipUnless(importlib.util.find_spec("opentelemetry"), "without the tracing extra")
    def test_a_span(self) -> None:
        self.start_tracing()
        with self.assertRaises(RuntimeError), self.client.span(ADDRESS, {"note": TEXT}):
            raise RuntimeError(TEXT)
        [span] = self.spans()
        self.assertEqual(span["name"], CLEAN_ADDRESS)
        self.assertEqual(span["attributes"][-1]["value"], {"stringValue": CLEAN})
        self.assertIn("[redacted]", span["status"]["message"])
        self.assert_nothing_left()

    @unittest.skipUnless(importlib.util.find_spec("opentelemetry"), "without the tracing extra")
    def test_the_query_of_a_span(self) -> None:
        self.start_tracing()
        for c in DRIVER["query_names"]:
            with self.client.span(c["span"], {"db.system.name": c["system"], "db.query.text": c["query"]}):
                pass
        # a value whose quote closes after the cut of the redaction, and the names of before
        long = f"select '{'x' * 40_000} ana@example.com' from u where id = 7"
        with self.client.span("SELECT", {"db.system": "postgresql", "db.statement": long}):
            pass
        spans = self.spans()
        self.assertEqual([s["name"] for s in spans], [*(c["expected"] for c in DRIVER["query_names"]), "SELECT"])
        for span, c in zip(spans, DRIVER["query_names"], strict=False):
            self.assertEqual(attrs(span)["db.query.text"], hide_query_values(c["query"], c["system"]))
        self.assertEqual(attrs(spans[-1])["db.statement"], "select ? from u where id = ?")
        self.assert_nothing_left()


if __name__ == "__main__":
    unittest.main()
