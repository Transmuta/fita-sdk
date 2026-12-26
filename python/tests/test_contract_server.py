"""The contract's files about what a server SDK does around the data: the flag rules it accepts, who the user is,
what becomes a trace, the breadcrumbs, the burst cap, the errors it ignores and the heartbeats. One test per case."""

from __future__ import annotations

import io
import json
import os
import re
import time
import unittest
from typing import Any
from unittest import mock

from fita import Client
from fita._burst import DEFAULT_BURST, Burst, BurstLimits
from fita._config import load
from fita._details import MAX_TEXT, error_details
from fita._errors import MAX_VALUES, exception_values
from fita._flag_rules import read_rules
from fita._ignore import ignore_matchers, is_ignored
from fita._jobs import MAX_SLUG, heartbeat_body
from fita._lanes import ERRORS_AT_ONCE
from fita._log_lines import LEVEL_NAMES, MAX_LINE_BYTES, MESSAGE_NAMES, TIME_NAMES, read_log_line
from fita._person import device_of, flag_context, kept_traits, person_id, read_traits
from fita._redact import make_policy, redact
from fita._routine import DEFAULT_IGNORED_PATHS, ignored_paths, is_ignored_path, is_static_asset, read_path_list
from fita._targets import is_target
from fita._trail import (
    _MIN_ANY,
    _MIN_MIXED,
    _SECRET_HOSTS,
    LEVELS,
    MAX_CRUMBS,
    MAX_MESSAGE,
    Trail,
    clean_url,
)

from .fake_ingest import FakeIngest
from .test_contract import cases, read

KEY = "fita_br_sec_test1234567890"


def config(env: dict[str, str] | None = None, **given: Any) -> tuple[Any, list[str]]:
    """The configuration of ``fita.init`` with these options, and the warnings."""
    warned: list[str] = []
    client = Client(stderr=io.StringIO())
    options: dict[str, Any] = {}
    with mock.patch.object(client, "_init", lambda o, unknown: options.update(o)):
        client.init(key=KEY, release="r1", **given)
    kept = {k: v for k, v in os.environ.items() if not k.startswith("FITA_")}
    with mock.patch.dict(os.environ, {**kept, **(env or {})}, clear=True):
        return load(options, lambda topic, message: warned.append(message)), warned


def _regex(item: Any) -> Any:
    return re.compile(item["regex"]) if isinstance(item, dict) else item


# ----- flag_rules.json -----


def _check_rules(self: unittest.TestCase, c: dict[str, Any]) -> None:
    rules = read_rules(json.dumps(c["body"]).encode())
    self.assertEqual(None if rules is None else list(rules), c["expected"]["keys"])


class FlagRulesContract(unittest.TestCase):
    """Which rules the SDK accepts."""


cases(FlagRulesContract, "case", read("flag_rules.json")["cases"], lambda c: c["name"], _check_rules)


# ----- person.json and devices.json -----

PERSON = read("person.json")


def _check_context(self: unittest.TestCase, c: dict[str, Any]) -> None:
    uid = person_id(c.get("id"))
    user = {**read_traits(**c["traits"]), "id": uid} if uid else None
    self.assertEqual(flag_context(user, c.get("request_device")), c["expected"])


class PersonContract(unittest.TestCase):
    """Who the user is, what decides a flag and what is kept."""

    def test_python_s_own_nobody(self) -> None:
        self.assertEqual([person_id(id) for id in (None, "None", " None ", float("nan"))], [""] * 4)


cases(PersonContract, "context", PERSON["contexts"], lambda c: c["name"], _check_context)
cases(
    PersonContract,
    "id",
    PERSON["ids"],
    lambda c: c["name"],
    lambda self, c: self.assertEqual(person_id(c["id"]) or None, c["expected"]),
)
cases(
    PersonContract,
    "kept",
    PERSON["kept"],
    lambda c: c["name"],
    lambda self, c: self.assertEqual(kept_traits(read_traits(**c["traits"]), c["keep_properties"]), c["expected"]),
)
cases(
    PersonContract,
    "device",
    read("devices.json")["cases"],
    lambda c: c["user_agent"] or "empty",
    lambda self, c: self.assertEqual(device_of(c["user_agent"]), c["expected"]),
)


# ----- sending.json -----

SENDING = read("sending.json")


class SendingContract(unittest.TestCase):
    """A burst of errors arrives before the process ends."""

    def test_the_number_of_errors_at_once(self) -> None:
        self.assertEqual(ERRORS_AT_ONCE, SENDING["errors_at_once"])

    def test_the_burst_arrives_in_time(self) -> None:
        case = SENDING["case"]
        ingest = FakeIngest(delay=case["answer_ms"] / 1000).start()
        self.addCleanup(ingest.close)
        client = Client(stderr=io.StringIO())
        client.init(key=KEY, host=ingest.url, logging=False, flush_on_exit=False, metrics="off")
        for i in range(case["errors"]):
            client.capture_error(ValueError(f"error {i}"))
        started = time.monotonic()
        self.assertTrue(client.close(case["within_ms"] / 1000))
        self.assertLess(time.monotonic() - started, case["within_ms"] / 1000)
        self.assertEqual(len(ingest.at("/api/1/envelope/")), case["errors"])


# ----- routine.json and static-assets.json -----

ROUTINE = read("routine.json")
STATIC = read("static-assets.json")


def _check_static(self: unittest.TestCase, c: dict[str, Any]) -> None:
    on = c.get("ignore_static_assets", True)
    self.assertEqual(on and is_static_asset(c["method"], c["path"]), c["expected"])


def _check_static_env(self: unittest.TestCase, c: dict[str, Any]) -> None:
    for code in (True, False):
        found, _ = config({"FITA_IGNORE_STATIC_ASSETS": c["value"]}, ignore_static_assets=code)
        self.assertEqual(found.ignore_static, code if c["expected"] is None else c["expected"])


class RoutineContract(unittest.TestCase):
    """The requests nobody is behind."""

    def test_the_default_list(self) -> None:
        self.assertEqual(list(DEFAULT_IGNORED_PATHS), ROUTINE["default_paths"])

    def test_the_static_files_of_the_contract(self) -> None:
        paths = [f"/a.{extension}" for extension in STATIC["extensions"]]
        paths += [*STATIC["metadata_paths"], *(f"{f}x" for f in STATIC["build_folders"]), *STATIC["build_files"]]
        self.assertEqual([p for p in paths if not is_static_asset("GET", p)], [])


cases(
    RoutineContract,
    "case",
    ROUTINE["cases"],
    lambda c: c["note"],
    lambda self, c: self.assertEqual(
        is_ignored_path(c["path"], ignored_paths(c["extra"], c.get("routine", False))), c["expected"]
    ),
)
cases(
    RoutineContract,
    "env",
    ROUTINE["env"],
    lambda c: c["note"],
    lambda self, c: self.assertEqual(read_path_list(c["value"]), c["expected"]),
)
cases(RoutineContract, "static", STATIC["cases"], lambda c: c["note"], _check_static)
cases(RoutineContract, "static_env", STATIC["env"], lambda c: c["note"], _check_static_env)


# ----- log-lines.json -----

LINES = read("log-lines.json")


def _check_line(self: unittest.TestCase, c: dict[str, Any]) -> None:
    got = read_log_line(c["line"], c["level"])
    expected = c["expected"]
    if expected["fields"] is None:
        self.assertIsNone(got)
    else:
        # what the client does with every field
        self.assertEqual(redact(got._asdict(), make_policy()) if got else None, expected)


class LogLinesContract(unittest.TestCase):
    """The line a logger wrote as JSON."""

    def test_the_names(self) -> None:
        names = LINES["names"]
        self.assertEqual((MESSAGE_NAMES, LEVEL_NAMES), (tuple(names["message"]), tuple(names["level"])))
        self.assertEqual(TIME_NAMES, tuple(names["time"]))
        self.assertEqual(MAX_LINE_BYTES, LINES["max_bytes"])


cases(LogLinesContract, "case", LINES["cases"], lambda c: c["name"], _check_line)


# ----- burst.json -----

BURST = read("burst.json")


def _check_burst(self: unittest.TestCase, c: dict[str, Any]) -> None:
    limits = c["limits"]
    burst = Burst(BurstLimits(limits["max"], limits["period_ms"] / 1000))
    levels = c.get("levels") or ["info"] * len(c["logs"])
    kept: list[int] = []
    summaries: list[dict[str, Any]] = []
    flush_at: int | None = c["flush_at"]

    def flush() -> None:
        dropped = burst.drain()
        if dropped:
            summaries.append({"before": "flush", "dropped": dropped})

    for i, (at, level) in enumerate(zip(c["logs"], levels, strict=True)):
        if flush_at is not None and at > flush_at:
            flush()
            flush_at = None
        keep, dropped = burst.admit(at / 1000, level in ("warn", "error"))
        if dropped:
            summaries.append({"before": i, "dropped": dropped})
        if keep:
            kept.append(i)
    if flush_at is not None:
        flush()
    self.assertEqual((kept, summaries), (c["kept"], c["summaries"]))


class BurstContract(unittest.TestCase):
    """The burst cap on logs."""

    def test_the_default(self) -> None:
        self.assertEqual(DEFAULT_BURST, (BURST["default"]["max"], BURST["default"]["period_ms"] / 1000))


cases(BurstContract, "case", BURST["cases"], lambda c: c["name"], _check_burst)


# ----- breadcrumbs.json -----

CRUMBS = read("breadcrumbs.json")


class BreadcrumbsContract(unittest.TestCase):
    """The trail of a request."""

    def test_the_limits(self) -> None:
        self.assertEqual((MAX_CRUMBS, MAX_MESSAGE, LEVELS), (CRUMBS["max"], CRUMBS["message_max"], CRUMBS["levels"]))
        self.assertEqual(list(_SECRET_HOSTS), CRUMBS["secret_hosts"])
        segments = CRUMBS["secret_segments"]
        self.assertEqual((_MIN_MIXED, _MIN_ANY), (segments["min_mixed"], segments["min_any"]))

    def test_the_trail_keeps_the_last_ones(self) -> None:
        trail = Trail()
        for i in range(MAX_CRUMBS + 5):
            trail.log("info", f"step {i}")
        trail.log("warn", "a\n  b" + "c" * 400)
        steps = trail.values()
        self.assertEqual((len(steps), steps[0]["message"]), (MAX_CRUMBS, "step 6"))
        self.assertEqual((steps[-1]["level"], len(steps[-1]["message"])), ("warning", MAX_MESSAGE))
        self.assertTrue(steps[-1]["message"].startswith("a bc") and steps[-1]["message"].endswith("c…"))


def _check_url(self: unittest.TestCase, c: dict[str, Any]) -> None:
    self.assertEqual(clean_url(c["input"]), c["expected"])
    self.assertEqual(clean_url(c["input"], full_paths=True), c["full"])


cases(BreadcrumbsContract, "url", CRUMBS["urls"], lambda c: c["name"], _check_url)


# ----- ignore_errors.json -----


def _check_ignored(self: unittest.TestCase, c: dict[str, Any]) -> None:
    matchers = ignore_matchers([_regex(p) for p in c["patterns"]], self.fail)
    self.assertEqual(is_ignored(matchers, None, c["error"]["type"], c["error"]["message"]), c["ignored"])


class IgnoreErrorsContract(unittest.TestCase):
    """The errors the app chose not to send."""


cases(IgnoreErrorsContract, "case", read("ignore_errors.json")["cases"], lambda c: c["name"], _check_ignored)


# ----- targets.json -----

TARGETS = read("targets.json")


def _check_target(self: unittest.TestCase, c: dict[str, Any]) -> None:
    found, warned = config(trace_propagation_targets=[_regex(t) for t in c["targets"]])
    self.assertEqual(warned, [])
    self.assertEqual(is_target(c["url"], found.targets), c["expected"])


def _check_target_env(self: unittest.TestCase, c: dict[str, Any]) -> None:
    env = {} if c["env"] is None else {"FITA_TRACE_PROPAGATION_TARGETS": c["env"]}
    found, warned = config(env, trace_propagation_targets=c["code"])
    self.assertEqual((found.targets, bool(warned)), (c["expected"], c.get("warns", False)))


class TargetsContract(unittest.TestCase):
    """Where the ``traceparent`` goes."""


cases(TargetsContract, "case", TARGETS["cases"], lambda c: c["name"], _check_target)
cases(TargetsContract, "env", TARGETS["env"], lambda c: c["name"], _check_target_env)


# ----- error_details.json -----

DETAILS = read("error_details.json")


def _check_details(self: unittest.TestCase, c: dict[str, Any]) -> None:
    error: BaseException | None = None
    for carried in reversed(c["chain"]):
        current = Exception("x")
        for name, value in carried.items():
            setattr(current, name, value)
        current.__cause__ = error
        error = current
    self.assertEqual({f"error.{n}": v for n, v in error_details(error).items()}, c["expected"])


class _Group(Exception):
    """An error that gathers others, like ``ExceptionGroup``, which only exists from Python 3.11 on."""

    def __init__(self, message: str, exceptions: list[Exception]) -> None:
        super().__init__(message)
        self.exceptions = tuple(exceptions)


def _check_group(self: unittest.TestCase, c: dict[str, Any]) -> None:
    group = _Group(c["message"], [Exception(m) for m in c["errors"]])
    self.assertEqual([v["value"] for v in exception_values(group)], c["expected"])


class ErrorDetailsContract(unittest.TestCase):
    """What an error says besides its message."""

    def test_the_limits_and_the_names(self) -> None:
        self.assertEqual((MAX_TEXT, MAX_VALUES), (DETAILS["max_text"], DETAILS["max_errors"]))
        error = Exception("x")
        for name in DETAILS["names"]:
            setattr(error, name, "v" * 300)
        self.assertEqual(error_details(error), dict.fromkeys(DETAILS["names"], "v" * MAX_TEXT))
        self.assertEqual(len(exception_values(_Group("many", [Exception(str(i)) for i in range(30)]))), MAX_VALUES)

    def test_nothing_to_capture(self) -> None:
        [value] = exception_values(None)
        self.assertEqual(value, {"type": "Error", "value": f"{DETAILS['nothing']} (None)"})


cases(ErrorDetailsContract, "case", DETAILS["cases"], lambda c: c["name"], _check_details)
cases(ErrorDetailsContract, "group", DETAILS["groups"], lambda c: c["name"], _check_group)


# ----- heartbeats.json -----

BEATS = read("heartbeats.json")


def _check_beat(self: unittest.TestCase, c: dict[str, Any]) -> None:
    found, _ = config()
    took = c.get("duration_ms")
    body = heartbeat_body(found, c["slug"], c.get("status", "ok"), None if took is None else took / 1000)
    if c["expected"] is None:
        self.assertIsNone(body)
        return
    assert body is not None
    self.assertRegex(body.pop("check_in_id"), "^[0-9a-f]{32}$")
    self.assertEqual((body.pop("environment"), body.pop("release")), ("production", "r1"))
    self.assertEqual(body, c["expected"])


class HeartbeatsContract(unittest.TestCase):
    """The check-in of a job."""

    def test_the_limit(self) -> None:
        self.assertEqual(MAX_SLUG, BEATS["max_slug"])


cases(HeartbeatsContract, "case", BEATS["cases"], lambda c: c["name"], _check_beat)
