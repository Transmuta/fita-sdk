"""The contract shared by every SDK (``contract/flags.json``, ``redact.json``, ``keys.json``, ``errors.json``
and ``text.json``), read from the file itself, with one test per case. What depends on Python (the stack
format, cycles, the language's types) is in each module's tests."""

from __future__ import annotations

import json
import re
import unittest
from pathlib import Path
from typing import Any

from fita import Client
from fita._errors import dumps, envelope, exception_values
from fita._flags import bucket, evaluate
from fita._keys import Key, Secret, parse_key, region_host, safe_host
from fita._objects import SPACE
from fita._redact import make_policy, redact, redact_item, redact_text

from .cost import build, growth_of
from .fake_ingest import FakeIngest

CONTRACT = Path(__file__).resolve().parents[2] / "contract"


def read(name: str) -> dict[str, Any]:
    return json.loads((CONTRACT / name).read_text(encoding="utf-8"))


def _slug(text: str) -> str:
    return re.sub(r"[^a-z0-9]+", "_", text.lower()).strip("_")[:60]


def cases(cls: type, prefix: str, items: list[Any], name: Any, check: Any) -> None:
    """One test method per case, so the report says which case failed."""
    for i, item in enumerate(items):
        label = name(item) if callable(name) else str(i)

        def test(self: unittest.TestCase, item: Any = item) -> None:
            check(self, item)

        test.__doc__ = f"{prefix}: {label}"
        setattr(cls, f"test_{prefix}_{i:03d}_{_slug(str(label))}", test)


FLAGS = read("flags.json")
REDACT = read("redact.json")
KEYS = read("keys.json")
ERRORS = read("errors.json")
TEXT = read("text.json")


class FlagsContract(unittest.TestCase):
    """Flag evaluation, computed by the API."""

    def test_the_file_has_real_cases(self) -> None:
        self.assertGreater(len(FLAGS["cases"]), 50)


cases(
    FlagsContract,
    "bucket",
    FLAGS["buckets"],
    lambda c: f"{c['key'][:20]}/{c['id'][:20]}",
    lambda self, c: self.assertEqual(bucket(c["key"], c["id"]), c["bucket"]),
)
cases(
    FlagsContract,
    "case",
    FLAGS["cases"],
    lambda c: c["name"],
    lambda self, c: self.assertEqual(evaluate(c["flag"], c["context"]), c["expected"]),
)


def _policy(options: dict[str, Any]) -> Any:
    fields = [f if isinstance(f, str) else re.compile(f["regex"]) for f in options.get("fields", [])]
    return make_policy({**options, "fields": fields})


def _check_fields(self: unittest.TestCase, c: dict[str, Any]) -> None:
    policy = _policy(c["options"])
    self.assertEqual(redact(c["input"], policy), c["expected"])
    self.assertEqual(policy.released, c.get("released", []))


def _of_v2(group: str) -> list[Any]:
    """The cases of a group in version 2: the ones of version 1 it does not replace, and its own."""
    v2 = REDACT["v2"]
    return [c for c in REDACT[group] if c["name"] not in v2["replaces"]] + v2[group]


class RedactContract(unittest.TestCase):
    """Redaction: in text, by field name, and the limits."""

    def test_the_marker(self) -> None:
        from fita._redact import REDACTED

        self.assertEqual(REDACTED, REDACT["redacted"])

    def test_the_spaces(self) -> None:
        space = re.compile(f"[{SPACE}]")
        found = [f"{code:04x}" for code in range(0x110000) if space.match(chr(code))]
        self.assertEqual(found, sorted(REDACT["v2"]["spaces"]))


cases(
    RedactContract,
    "text",
    _of_v2("text"),
    lambda c: c["name"],
    lambda self, c: self.assertEqual(
        redact_text(c["input"], _policy({"patterns": c.get("patterns", True), **c.get("options", {})})), c["expected"]
    ),
)


def _check_object(self: unittest.TestCase, c: dict[str, Any]) -> None:
    policy = _policy(c.get("options", {}))
    got = redact_text(c["input"], policy)
    self.assertEqual(got, c["expected"])
    # text already redacted goes through again (an error message that goes in a field) without changing
    self.assertEqual(redact_text(got, policy), got)


cases(RedactContract, "objects", _of_v2("objects"), lambda c: c["name"], _check_object)


def _check_cost(self: unittest.TestCase, c: dict[str, Any]) -> None:
    policy, growth = make_policy(), REDACT["cost_growth"]
    self.assertEqual(redact_text(build(c["input"]), policy), build(c["expected"]))
    self.assertLessEqual(growth_of(lambda text: redact_text(text, policy), c["input"], growth), growth["max_ratio"])


cases(RedactContract, "cost", REDACT["cost"], lambda c: c["name"], _check_cost)

cases(RedactContract, "objects_cost", REDACT["objects_cost"], lambda c: c["name"], _check_cost)
cases(RedactContract, "fields", _of_v2("fields"), lambda c: c["name"], _check_fields)
cases(
    RedactContract,
    "ids",
    REDACT["ids"],
    lambda c: c["name"],
    lambda self, c: self.assertEqual(redact_item(c["type"], c["input"], make_policy()), c["expected"]),
)
cases(
    RedactContract,
    "limits",
    REDACT["limits"],
    lambda c: c["name"],
    lambda self, c: self.assertEqual(redact(c["input"], make_policy()), c["expected"]),
)


def _check_key(self: unittest.TestCase, c: dict[str, Any]) -> None:
    got = parse_key(c["input"])
    if "error" in c["expected"]:
        self.assertIsInstance(got, str)
    else:
        self.assertEqual(got, Key(**{**c["expected"], "value": Secret(c["expected"]["value"])}))


class KeysContract(unittest.TestCase):
    """The key and the ingest address."""


cases(KeysContract, "key", KEYS["keys"], lambda c: c["input"] or "empty", _check_key)
cases(
    KeysContract,
    "host",
    KEYS["hosts"],
    lambda c: c["input"],
    lambda self, c: self.assertEqual(safe_host(c["input"]), c["expected"]),
)
cases(
    KeysContract,
    "region",
    KEYS["regions"],
    lambda c: c["region"],
    lambda self, c: self.assertEqual(region_host(c["region"]), c["expected"]),
)


def _check_chain(self: unittest.TestCase, c: dict[str, Any]) -> None:
    # builds from the inside out: the last in the list is the deepest cause
    error: BaseException | None = None
    for link in reversed(c["chain"]):
        kind = type(link["type"], (Exception,), {})
        current = kind(link["value"])
        current.__cause__ = error
        error = current
    got = [{"type": v["type"], "value": v["value"]} for v in exception_values(error)]
    self.assertEqual(got, c["expected"])


def _check_envelope(self: unittest.TestCase, c: dict[str, Any]) -> None:
    _, item, body, end = envelope(c["event"], {"name": "t", "version": "0"}).split(b"\n")
    self.assertEqual(end, b"")
    self.assertEqual(json.loads(item), {"type": "event", "length": len(body)})
    self.assertEqual(len(body), c["expected_length"])


class ErrorsContract(unittest.TestCase):
    """The error in the Sentry format: the chain of causes and the size in bytes."""


cases(ErrorsContract, "chain", ERRORS["chains"], lambda c: c["name"], _check_chain)
cases(ErrorsContract, "envelope", ERRORS["envelopes"], lambda c: str(c["expected_length"]), _check_envelope)


def _check_broken(self: unittest.TestCase, c: dict[str, Any]) -> None:
    # the text in UTF-16: in Python, each half on its own is a character, and so is each half of a split pair
    text = "".join(map(chr, c["utf16"]))
    item = {"message": text, "fields": {text: [text]}}
    fixed = {"message": c["expected"], "fields": {c["expected"]: [c["expected"]]}}
    out = dumps(item)
    self.assertEqual(json.loads(out), fixed)
    out.encode("utf-8")
    _, head, body, _ = envelope({**item, "event_id": "0" * 32}, {"name": "t", "version": "0"}).split(b"\n")
    self.assertEqual((json.loads(head)["length"], json.loads(body)), (len(body), {**fixed, "event_id": "0" * 32}))


class TextContract(unittest.TestCase):
    """The text that goes out is always valid Unicode. In Python, cutting is by character, and splits none."""

    def test_the_whole_client_sends_the_good_item_and_the_fixed_one(self) -> None:
        ingest = FakeIngest().start()
        self.addCleanup(ingest.close)
        half = "hi \ud83d"
        client = Client()
        client.init(
            key="fita_br_sec_test1234567890",
            host=ingest.url,
            logging=False,
            flush_on_exit=False,
            capture_uncaught=False,
            service=half,
        )
        self.addCleanup(client.close, 0.5)
        client.info("good")
        client.info(half, {half: half})
        client.capture_error(ValueError(half))
        client.identify(half, company=half)
        client.track(half, {half: half})
        client.metric(half, 1, {half: half})
        self.assertTrue(client.flush(3))
        logs = ingest.items("/v1/logs")
        self.assertEqual([(log["message"], log["service"]) for log in logs], [("good", "hi �"), ("hi �", "hi �")])
        self.assertEqual(logs[1]["hi �"], "hi �")
        for path in ("/v1/logs", "/api/1/envelope/", "/v1/events", "/v1/metrics"):
            bodies = [r.body for r in ingest.at(path)]
            self.assertTrue(bodies, path)
            self.assertNotIn("\\ud83d", "".join(bodies), path)
            self.assertIn("hi �", "".join(bodies), path)


cases(TextContract, "broken", [c for c in TEXT["broken"] if "utf16" in c], lambda c: c["name"], _check_broken)


if __name__ == "__main__":
    unittest.main()
