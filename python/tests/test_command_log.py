"""The commands MongoDB's own drivers log (``contract/command_log.json``)."""

from __future__ import annotations

import json
import unittest
from typing import Any

from fita._driver_text import hide_driver_text
from fita._redact import make_policy, redact, redact_item, redact_text
from fita._trail import Trail

from .cost import build, growth_of
from .test_contract import cases, read

COMMANDS = read("command_log.json")
GROWTH = read("driver_text.json")["cost_growth"]
POLICY = make_policy({"patterns": False})

# what PyMongo 4 writes with its log at debug
STARTED = (
    r'{"message": "Command started", "command": "{\"insert\": \"people\", \"ordered\": true, \"documents\": '
    r'[{\"name\": \"ana \\\"a\\\"\\nb\", \"n\": 41771}]}", "commandName": "insert", "requestId": 7}'
)
CLEAN = (
    r'{"message": "Command started", "command": "{\"insert\": \"people\", \"ordered\": true, \"documents\": '
    r'[{\"name\": \"?\", \"n\": \"?\"}]}", "commandName": "insert", "requestId": 7}'
)


class CommandLogContract(unittest.TestCase):
    def test_the_file_has_real_cases(self) -> None:
        self.assertGreater(len(COMMANDS["texts"]), 30)
        self.assertGreater(len(COMMANDS["items"]), 10)
        self.assertGreater(len(COMMANDS["cuts"]), 4)
        self.assertGreater(len(COMMANDS["cost"]), 7)

    def test_a_document_cut_anywhere_goes_whole(self) -> None:
        lead = "commandName find requestId 7 command "
        left = []
        for document in COMMANDS["cuts"]:
            for size in range(1, len(document)):
                cut = f"{document[:size]}..."
                fields = redact({"commandName": "find", "requestId": 7, "command": cut}, POLICY)
                if fields["command"] != "[redacted]":
                    left.append(cut)
                for text in (cut, json.dumps(cut)):
                    if redact_text(f"{lead}{text} serverPort 27017", POLICY) != f"{lead}[redacted]":
                        left.append(text)
        self.assertEqual(left, [])


def _text(self: unittest.TestCase, c: dict[str, Any]) -> None:
    self.assertEqual(redact_text(c["input"], POLICY), c["expected"])
    self.assertEqual(redact_text(c["expected"], POLICY), c["expected"])


def _item(self: unittest.TestCase, c: dict[str, Any]) -> None:
    self.assertEqual(redact_item(c["type"], c["input"], POLICY), c["expected"])
    self.assertEqual(redact_item(c["type"], c["expected"], POLICY), c["expected"])


def _cost(self: unittest.TestCase, c: dict[str, Any]) -> None:
    def hide(text: str) -> str:
        return redact_text(text, POLICY)

    self.assertEqual(hide(build(c["input"])), build(c["expected"]))
    self.assertLessEqual(growth_of(hide, c["input"], GROWTH), GROWTH["max_ratio"])


cases(CommandLogContract, "texts", COMMANDS["texts"], lambda c: c["name"], _text)
cases(CommandLogContract, "items", COMMANDS["items"], lambda c: c["name"], _item)
cases(CommandLogContract, "cost", COMMANDS["cost"], lambda c: c["name"], _cost)


class CommandLogs(unittest.TestCase):
    def test_a_document_with_more_values_than_what_goes_out_holds_is_not_half_read(self) -> None:
        command = f'{{"insert":"people","documents":[{"7," * 16_000}41771]}}'
        text = redact_text(f"commandName insert requestId 7 command {command}", POLICY)
        self.assertNotIn("7,", text)
        self.assertNotIn("41771", text)
        fields = {"commandName": "insert", "requestId": 7, "command": command}
        self.assertEqual(redact(fields, POLICY)["command"], "[redacted]")

    def test_the_step_of_the_trail_which_is_cut_after_it(self) -> None:
        long = "x" * 400
        command = f'{{"insert":"people","documents":[{{"name":"ana"}}],"note":"{long}"}}'
        trail = Trail()
        trail.log("debug", f"commandName insert requestId 7 command {command}", "app")
        self.assertEqual(
            trail.values(make_policy())[0]["message"],
            'commandName insert requestId 7 command {"insert":"people","documents":[{"name":"?"}],"note":"?"}',
        )

    def test_what_pymongo_writes(self) -> None:
        for logger in ("pymongo.command", "app", None):
            log = {"message": STARTED, **({"logger": logger} if logger else {})}
            self.assertEqual(redact_item("log", log, POLICY)["message"], CLEAN, logger)

    def test_a_log_of_pymongo_cut_before_the_names(self) -> None:
        # the names come after the document, and a long text is cut before anything reads it
        text = STARTED.replace('", "commandName": "insert", "requestId": 7}', "")
        hidden = redact_item("log", {"message": text, "logger": "pymongo.command"}, POLICY)["message"]
        self.assertEqual(hidden, '{"message": "Command started", "command": [redacted]')

    def test_a_document_that_never_closes_after_a_whole_one(self) -> None:
        text = 'commandName a requestId 7 command {"a":"ana"} reply {"b":"bia"'
        expected = 'commandName a requestId 7 command {"a":"?"} reply [redacted]'
        self.assertEqual(redact_text(text, POLICY), expected)

    def test_what_is_not_json_goes_whole(self) -> None:
        for document in ('{"a": NaN, "b": "ana"}', "{'a': 'ana'}", '{"a": ana}', '{"a": "ana",}', '{"a": 1} {'):
            log = {"commandName": "find", "requestId": 7, "command": document}
            self.assertEqual(redact(log, POLICY)["command"], "[redacted]", document)

    def test_the_id_of_a_request(self) -> None:
        for request in (7, -7, 7.0, "7", 2**80):
            fields = redact({"commandName": "x", "requestId": request, "command": '{"a": "b"}'}, POLICY)
            self.assertEqual(fields["command"], '{"a": "?"}', request)
        for request in (None, True, 7.5, "7a", "7\n", [7]):
            fields = redact({"commandName": "x", "requestId": request, "command": {"a": "b"}}, POLICY)
            self.assertEqual(fields["command"], {"a": "b"}, request)

    def test_a_plain_text_is_the_same_object(self) -> None:
        for text in ("the command ran", "a {b} command", "GET /people 200"):
            self.assertIs(hide_driver_text(text), text)
