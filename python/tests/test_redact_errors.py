"""What redaction and errors do with Python's types (what is common to all SDKs is in ``test_contract``)."""

from __future__ import annotations

import dataclasses
import datetime as dt
import enum
import json
import re
import unittest
import uuid
from decimal import Decimal

from fita._errors import dumps, envelope, exception_values, frames, mark_sent, sent_id, stack_text
from fita._flags import text
from fita._redact import make_policy, redact


class Color(enum.Enum):
    BLUE = "blue"


@dataclasses.dataclass
class Order:
    id: int
    senha: str


class PythonTypes(unittest.TestCase):
    def test_never_raises_cycle_broken_str_function_and_depth(self) -> None:
        class Broken:
            def __str__(self) -> str:
                raise RuntimeError("do not read")

        loop: list[object] = []
        loop.append(loop)
        got = redact(
            {
                "loop": loop,
                "broken": Broken(),
                "fn": lambda: 1,
                "nan": float("nan"),
                "big": 2**70,
                "tuple": (1, "a"),
                "set": {1},
            },
            make_policy(),
        )
        self.assertEqual(got["loop"], ["[circular]"])
        self.assertEqual(got["broken"], "<Broken>")
        self.assertNotIn("fn", got)
        self.assertEqual(got["nan"], "nan")
        self.assertEqual(got["big"], 2**70)
        self.assertEqual(got["tuple"], [1, "a"])
        self.assertEqual(got["set"], [1])
        json.dumps(got)

    def test_the_same_object_in_two_places_is_not_a_cycle(self) -> None:
        shared = {"a": 1}
        self.assertEqual(redact({"x": shared, "y": shared}, make_policy()), {"x": {"a": 1}, "y": {"a": 1}})

    def test_bytes_dates_enums_dataclasses_and_others(self) -> None:
        when = dt.datetime(2026, 1, 2, 3, 4, 5, tzinfo=dt.timezone.utc)
        got = redact(
            {
                "bytes": b"\x00\x01",
                "when": when,
                "day": dt.date(2026, 1, 2),
                "color": Color.BLUE,
                "order": Order(7, "x"),
                "amount": Decimal("1.50"),
                "id": uuid.UUID("f47ac10b-58cc-4372-a567-0e02b2c3d479"),
            },
            make_policy(),
        )
        self.assertEqual(got["bytes"], "[2 bytes]")
        self.assertEqual(got["when"], "2026-01-02T03:04:05Z")
        self.assertEqual(got["day"], "2026-01-02")
        self.assertEqual(got["color"], "blue")
        self.assertEqual(got["order"], {"id": 7, "senha": "[redacted]"})
        self.assertEqual(got["amount"], "1.50")
        self.assertEqual(got["id"], "f47ac10b-58cc-4372-a567-0e02b2c3d479")

    def test_an_exception_as_a_field_goes_without_the_source_code(self) -> None:
        try:
            raise ValueError("cpf 529.982.247-25 rejected")
        except ValueError as err:
            got = redact({"error": err}, make_policy())
        self.assertEqual(got["error"]["name"], "ValueError")
        self.assertEqual(got["error"]["message"], "cpf [redacted] rejected")
        self.assertNotIn("raise ValueError", got["error"]["stack"])
        self.assertIn("test_an_exception_as_a_field_goes_without_the_source_code", got["error"]["stack"])

    def test_a_regex_field(self) -> None:
        policy = make_policy([re.compile(r"^internal_")])
        self.assertEqual(redact({"internal_a": 1, "b": 2}, policy), {"internal_a": "[redacted]", "b": 2})


def fail_inside() -> None:
    raise KeyError("deep down")


class Errors(unittest.TestCase):
    def test_frames_go_from_the_oldest_to_the_newest_without_source(self) -> None:
        try:
            fail_inside()
        except KeyError as err:
            got = frames(err.__traceback__)
            text_stack = stack_text(err)
        self.assertEqual(
            [f["function"] for f in got], ["test_frames_go_from_the_oldest_to_the_newest_without_source", "fail_inside"]
        )
        self.assertTrue(all(set(f) <= {"filename", "abs_path", "function", "lineno", "in_app", "module"} for f in got))
        self.assertEqual(got[-1]["module"], __name__)
        self.assertNotIn('raise KeyError("deep down")', text_stack)
        self.assertTrue(text_stack.endswith("KeyError: 'deep down'"))

    def test_library_frames_are_not_in_app(self) -> None:
        try:
            json.loads("{")
        except ValueError as err:
            got = frames(err.__traceback__)
        self.assertTrue(got[0]["in_app"])
        self.assertFalse(got[-1]["in_app"])

    def test_the_implicit_context_counts_unless_suppressed(self) -> None:
        try:
            try:
                raise OSError("disk")
            except OSError:
                raise RuntimeError("save")  # noqa: B904
        except RuntimeError as err:
            implicit = err
        self.assertEqual([v["value"] for v in exception_values(implicit)], ["disk", "save"])
        try:
            try:
                raise OSError("disk")
            except OSError:
                raise RuntimeError("save") from None
        except RuntimeError as err:
            suppressed = err
        self.assertEqual([v["value"] for v in exception_values(suppressed)], ["save"])

    def test_a_cause_cycle_does_not_hang(self) -> None:
        a, b = ValueError("a"), ValueError("b")
        a.__cause__, b.__cause__ = b, a
        self.assertEqual([v["value"] for v in exception_values(a)], ["b", "a"])

    def test_the_envelope_counts_bytes_even_with_accents_and_lone_surrogates(self) -> None:
        # accented text on purpose: the length is in bytes, not in characters
        raw = envelope({"event_id": "0" * 32, "message": "ação \ud800"}, {"name": "t", "version": "0"})
        header, item, body, _ = raw.split(b"\n")
        self.assertEqual(json.loads(item)["length"], len(body))
        self.assertEqual(json.loads(body)["message"], "ação �")
        self.assertEqual(json.loads(header)["event_id"], "0" * 32)
        self.assertEqual(dumps({"a": "é"}), '{"a":"é"}')


class OddErrors(unittest.TestCase):
    def test_what_is_not_an_exception_becomes_text(self) -> None:
        class Unreadable:
            def __str__(self) -> str:
                raise RuntimeError("do not read me")

        for value, expected in (
            ({"code": 7}, '{"code": 7}'),
            (Unreadable(), "<Unreadable>"),
        ):
            self.assertEqual(exception_values(value), [{"type": "Error", "value": expected}])

    def test_an_error_whose_message_breaks_still_goes(self) -> None:
        class Unreadable(Exception):
            def __str__(self) -> str:
                raise RuntimeError("do not read me")

        self.assertEqual(exception_values(Unreadable())[0]["value"], "<Unreadable>")
        self.assertTrue(stack_text(Unreadable()).endswith("Unreadable: <Unreadable>"))

    def test_an_error_that_takes_no_attribute_goes_without_the_mark(self) -> None:
        class Frozen(Exception):
            def __setattr__(self, name: str, value: object) -> None:
                raise AttributeError("frozen")

        error = Frozen("x")
        mark_sent(error, "0" * 32)
        self.assertIsNone(sent_id(error))
        mark_sent("a text", "0" * 32)
        self.assertIsNone(sent_id("a text"))

    def test_generated_code_is_not_the_app_s(self) -> None:
        try:
            exec(compile("1 / 0", "<generated>", "exec"), {})
        except ZeroDivisionError as err:
            last = frames(err.__traceback__)[-1]
        self.assertEqual((last["filename"], last["in_app"]), ("<generated>", False))
        self.assertNotIn("module", last)
        self.assertNotIn("abs_path", last)


class FlagText(unittest.TestCase):
    def test_numbers_become_text_like_the_api(self) -> None:
        cases = {
            30.0: "30",
            0.1: "0.1",
            1e21: "1e+21",
            1.5e-7: "1.5e-7",
            1e-5: "0.00001",
            123.456: "123.456",
            -2.0: "-2",
            5: "5",
        }
        for value, expected in cases.items():
            self.assertEqual(text(value), expected, value)
        self.assertEqual(text(True), "true")
        self.assertEqual(text(None), "")
        self.assertEqual(text(float("inf")), "")


if __name__ == "__main__":
    unittest.main()
