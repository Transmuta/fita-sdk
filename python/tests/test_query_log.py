"""The queries the ORMs and the drivers of Python log, as each of them writes one. What the contract asks of every
language is in ``test_driver_text``."""

from __future__ import annotations

import logging
import random
import unittest

from fita._redact import make_policy, redact_item
from fita._statement import Values

from .support import Integration

POLICY = make_policy({"patterns": False})

# the logger, what it writes and what goes
LOGS = {
    "peewee": (
        "peewee",
        r"""('SELECT "t1"."id" FROM "t" AS "t1" WHERE ("t1"."email" = ?)', ['ana\'o"x]y)z}\nq', 700123])""",
        r"""('SELECT "t1"."id" FROM "t" AS "t1" WHERE ("t1"."email" = ?)', [[redacted]])""",
    ),
    "peewee, a value by hand and no parameter": (
        "peewee",
        """("select * from t where email = 'ana'", None)""",
        """("select * from t where email = '[redacted]'", None)""",
    ),
    "peewee, in a list": (
        "peewee",
        "['select a from t where b = ?', ['ana', 7]]",
        "['select a from t where b = ?', [[redacted]]",
    ),
    "Tortoise": (
        "tortoise.db_client",
        """SELECT "id" FROM "t" WHERE "email"=$1 LIMIT $2: ['ana: [x]', 5]""",
        """SELECT "id" FROM "t" WHERE "email"=$1 LIMIT $2: [[redacted]]""",
    ),
    "Tortoise, on SQLite": (
        "tortoise.db_client",
        r"""SELECT "id" FROM "t" WHERE "email" LIKE '%ana%' ESCAPE '\' AND "n"=7""",
        """SELECT "id" FROM "t" WHERE "email" LIKE '[redacted]' ESCAPE '[redacted]' AND "n"=[redacted]""",
    ),
    "databases": (
        "databases",
        "Query: insert into t values (?, ?) Args: ('ana', 700123)",
        "Query: insert into t values (?, ?) Args: ([redacted])",
    ),
    "aiosqlite": (
        "aiosqlite",
        r"executing functools.partial(<built-in method execute of sqlite3.Cursor object at 0x7c>, "
        r"'insert into t values (?)', ('an\'a)',))",
        "executing functools.partial(<built-in method execute of sqlite3.Cursor object at 0x7c>, "
        "'insert into t values (?)', ([redacted])",
    ),
    "aiosqlite, after the query": (
        "aiosqlite",
        "operation functools.partial(<built-in method execute of sqlite3.Cursor object at 0x7c>, "
        "\"select 1 from t where a = 'ana'\", []) completed",
        "operation functools.partial(<built-in method execute of sqlite3.Cursor object at 0x7c>, "
        "\"select [redacted] from t where a = '[redacted]'\", []) completed",
    ),
    "PyMongo": (
        "pymongo.command",
        r"""{"message": "Command started", "command": "{\"find\": \"users\", \"filter\": {\"email\": \"ana\"}}", """
        """"commandName": "find", "databaseName": "shop"}""",
        r"""{"message": "Command started", "command": "{\"find\": \"users\", \"filter\": {\"email\": \"?\"}}", """
        """"commandName": "find", "databaseName": "shop"}""",
    ),
    "SQLAlchemy, a statement nobody finishes": (
        "sqlalchemy.engine.Engine",
        "selct 'ana', 700123",
        "selct '[redacted]', [redacted]",
    ),
}
# what the same loggers write, and logs of an app that look like these
STAY = (
    ("sqlalchemy.engine.Engine", "Col ('id', 'email')"),
    ("sqlalchemy.engine.Engine", "BEGIN (implicit)"),
    ("aiosqlite", "operation <function connect.<locals>.connector at 0x7c> completed"),
    ("aiosqlite", "executing functools.partial(<built-in method close of sqlite3.Cursor object at 0x7c>)"),
    ("databases", "Connected to database sqlite:///shop.db"),
    ("tortoise", "Tortoise-ORM startup: 2 connections, 5 models"),
    ("pymongo.connection", '{"message": "Connection created", "driverConnectionId": 1}'),
    ("shop", "('ana', ['x'])"),
    ("shop", "executing functools.partial(<function pay at 0x7c>, 'order', (5,))"),
    ("shop", "Query: 5 results Args: (1, 2)"),
    (None, "('select a plan', ['basic', 'pro'])"),
)


class QueryLogs(unittest.TestCase):
    def hide(self, message: str, logger: str | None) -> str:
        item = {"message": message, **({"logger": logger} if logger else {})}
        return str(redact_item("log", item, POLICY)["message"])

    def test_what_each_library_writes(self) -> None:
        for name, (logger, text, expected) in LOGS.items():
            with self.subTest(name):
                self.assertEqual(self.hide(text, logger), expected)
                self.assertEqual(self.hide(expected, logger), expected)

    def test_what_stays(self) -> None:
        for logger, text in STAY:
            with self.subTest(text):
                self.assertEqual(self.hide(text, logger), text)

    def test_the_fields_of_a_command_of_pymongo(self) -> None:
        fields = {"message": "Command started", "command": {"find": "users", "filter": {"email": "ana"}}, "reply": "{}"}
        mine = redact_item("log", {**fields, "logger": "pymongo.command", "commandName": "find"}, POLICY)
        self.assertEqual((mine["command"], mine["reply"], mine["commandName"]), ("[redacted]", "{}", "find"))
        self.assertEqual(redact_item("log", {**fields, "logger": "shop"}, POLICY)["command"], fields["command"])

    def test_the_name_of_a_library_never_hides_less(self) -> None:
        text = "[\"insert into t (a) values (?)\"] select * from t where a = 'ana'"
        policy = make_policy({"patterns": False})
        for name in (None, "peewee", "tortoise.db_client", "databases", "aiosqlite", "gorm"):
            log = {"message": text, **({"logger": name} if name else {})}
            self.assertNotIn("ana", redact_item("log", log, policy)["message"], name)

    def test_what_one_rule_hid_another_never_brings_back(self) -> None:
        # each character is there once; the ranges come in any order, one over the other
        text = "".join(chr(0x4E00 + i) for i in range(60))
        chance = random.Random(7)
        for _ in range(3000):
            ranges = [(a, min(60, a + chance.randrange(20))) for a in chance.choices(range(60), k=chance.randint(1, 6))]
            values = Values(text)
            for start, end in ranges:
                values.cover(start, end)
            hidden = {c for start, end in ranges for c in text[start:end]}
            out = values.text()
            self.assertEqual([c for c in text if c in out], [c for c in text if c not in hidden])


class TheLogger(Integration):
    options = {"redact": {"patterns": False}, "logging": True}

    def logger(self, name: str) -> logging.Logger:
        """The logger is the process's: another test may have turned it off or changed its level."""
        logger = logging.getLogger(name)
        self.addCleanup(setattr, logger, "disabled", logger.disabled)
        self.addCleanup(logger.setLevel, logger.level)
        logger.disabled = False
        logger.setLevel(logging.INFO)
        return logger

    def test_the_tuple_peewee_logs(self) -> None:
        self.logger("peewee").warning(("select a from t where b = ?", ["ana@example.com", 7]))
        [log] = self.logs()
        self.assertEqual(log["message"], "['select a from t where b = ?', [[redacted]]")

    def test_the_name_goes_with_the_log_and_with_its_step(self) -> None:
        engine, shop = self.logger("sqlalchemy.engine.Engine"), self.logger("shop")
        with self.client.with_user("7"):
            engine.info("select a from t where e = %s")
            engine.info("('ana', 41)")
            shop.info("('order', 41)")
            self.client.capture_error(RuntimeError("no"))
        messages = [log["message"] for log in self.logs()]
        self.assertEqual(messages, ["select a from t where e = %s", "([redacted])", "('order', 41)"])
        [event] = self.errors(1)
        steps = [step["message"] for step in event["breadcrumbs"]["values"]]
        self.assertEqual(steps, messages)
