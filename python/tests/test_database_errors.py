"""What a database's error says: its code and names, and never the row's values. The errors here have the shape of
the drivers'; the lab runs the real ones."""

from __future__ import annotations

import importlib.util
import sqlite3
import unittest
from typing import Any
from unittest import mock

from fita._details import error_details, plain_error
from fita._errors import exception_values, stack_text
from fita._redact import make_policy, message_text
from fita._text import error_text

ROW = "ana@example.com"
DETAIL = f"DETAIL:  Key (email)=({ROW}) already exists."
UNIQUE = 'duplicate key value violates unique constraint "users_email_key"'


class Diag:
    severity = "ERROR"
    schema_name = "public"
    table_name = "users"
    column_name = None
    constraint_name = "users_email_key"
    message_detail = DETAIL


class UniqueViolation(Exception):
    """As psycopg 3."""

    sqlstate: str | None = "23505"
    diag = Diag()


NAMES = {
    "code": "23505",
    "severity": "ERROR",
    "schema": "public",
    "table": "users",
    "constraint": "users_email_key",
}


class Drivers(unittest.TestCase):
    def test_psycopg(self) -> None:
        self.assertEqual(error_details(UniqueViolation("x")), NAMES)

    def test_psycopg2(self) -> None:
        error = Exception("x")
        error.pgcode, error.diag = "23505", Diag()  # type: ignore[attr-defined]
        self.assertEqual(error_details(error), NAMES)

    def test_asyncpg(self) -> None:
        error = Exception("x")
        given = {"sqlstate": "23505", "severity": "ERROR", "schema_name": "public", "table_name": "users"}
        error.__dict__.update(given, constraint_name="users_email_key", detail=DETAIL, column_name=None)
        self.assertEqual(error_details(error), NAMES)

    def test_mysql(self) -> None:
        connector = Exception("x")
        connector.errno, connector.sqlstate = 1062, "23000"  # type: ignore[attr-defined]
        self.assertEqual(error_details(connector), {"errno": 1062, "sqlState": "23000"})
        pymysql = type("IntegrityError", (Exception,), {"__module__": "pymysql.err"})(1062, f"Duplicate entry '{ROW}'")
        self.assertEqual(error_details(pymysql), {"errno": 1062})

    def test_sqlite(self) -> None:
        with sqlite3.connect(":memory:") as db:
            db.execute("create table t (id integer primary key)")
            db.execute("insert into t values (1)")
            with self.assertRaises(sqlite3.IntegrityError) as caught:
                db.execute("insert into t values (1)")
        db.close()
        # the names came in Python 3.11
        named = hasattr(caught.exception, "sqlite_errorname")
        expected = {"code": "SQLITE_CONSTRAINT_PRIMARYKEY", "errno": 1555} if named else {}
        self.assertEqual(error_details(caught.exception), expected)

    def test_sqlalchemy_says_the_driver_s_and_not_its_own_docs(self) -> None:
        error = Exception("x")
        error.orig, error.code, error.params = UniqueViolation("y"), "gkpj", {"email": ROW}  # type: ignore[attr-defined]
        error.__cause__ = error.orig  # type: ignore[attr-defined]
        self.assertEqual(error_details(error), NAMES)

    def test_the_system_http_and_aws(self) -> None:
        self.assertEqual(error_details(FileNotFoundError(2, "no", "/x")), {"code": "ENOENT", "errno": 2})
        http = Exception("x")
        http.response = mock.Mock(status_code=502)  # type: ignore[attr-defined]
        self.assertEqual(error_details(http), {"status": 502})
        aws = Exception("x")
        aws.response = {"Error": {"Code": "AccessDenied", "Message": ROW}}  # type: ignore[attr-defined]
        self.assertEqual(error_details(aws), {"code": "AccessDenied"})
        aws.response = {}  # type: ignore[attr-defined]
        self.assertEqual(error_details(aws), {})

    def test_an_attribute_that_raises_is_left_out(self) -> None:
        class Lazy(Exception):
            @property
            def code(self) -> str:
                raise RuntimeError("closed")

        self.assertEqual(error_details(Lazy("x")), {})


class TheRow(unittest.TestCase):
    """The message, wherever it goes."""

    def test_the_row_leaves_the_message(self) -> None:
        error = UniqueViolation(f"{UNIQUE}\n{DETAIL}")
        wrapper = Exception(
            f"(psycopg.errors.UniqueViolation) {UNIQUE}\n{DETAIL}\n"
            "[SQL: INSERT INTO users (email) VALUES (%(email)s)]\n"
            f"[parameters: {{'email': '{ROW}'}}]\n(Background on this error at: https://sqlalche.me/e/20/gkpj)"
        )
        wrapper.orig = error  # type: ignore[attr-defined]
        self.assertEqual(error_text(error), UNIQUE)
        self.assertEqual(
            error_text(wrapper),
            f"(psycopg.errors.UniqueViolation) {UNIQUE}\n(Background on this error at: https://sqlalche.me/e/20/gkpj)",
        )
        own = RuntimeError(f"could not sign up: {error}")
        own.__cause__ = error
        # raised inside the `except`, without a `from`, and once more
        again = RuntimeError(f"no: {error}")
        again.__context__ = RuntimeError("middle")
        again.__context__.__context__ = error
        for e in (error, wrapper, own, again):
            seen: list[Any] = [stack_text(e), exception_values(e), plain_error(e), message_text(e, make_policy())]
            self.assertNotIn(ROW, str(seen))

    def test_what_comes_after_the_detail_stays(self) -> None:
        error = UniqueViolation(f"{UNIQUE}\n{DETAIL}\nHINT:  Try another.")
        self.assertEqual(error_text(error), f"{UNIQUE}\nHINT:  Try another.")

    def test_the_piece_of_the_statement_goes_too(self) -> None:
        error = UniqueViolation(f"syntax error at or near \"x\"\nLINE 1: insert into users values ('{ROW}') x\n      ^")
        self.assertEqual(error_text(error), 'syntax error at or near "x"')

    @unittest.skipUnless(importlib.util.find_spec("sqlalchemy"), "without SQLAlchemy")
    def test_the_real_sqlalchemy_whatever_the_driver(self) -> None:
        import sqlalchemy as sa

        engine = sa.create_engine("sqlite://")
        self.addCleanup(engine.dispose)
        insert = "insert into users values (:email)"
        with engine.connect() as db:
            db.execute(sa.text("create table users (email text unique)"))
            db.execute(sa.text(insert), {"email": ROW})
            for statement, values in ((insert, {"email": ROW}), (f"insert into users values ('{ROW}')", {})):
                with self.assertRaises(sa.exc.IntegrityError) as caught:
                    db.execute(sa.text(statement), values)
                self.assertIn(ROW, str(caught.exception))
                seen = str([stack_text(caught.exception), exception_values(caught.exception)])
                self.assertNotIn(ROW, seen)
                self.assertIn("UNIQUE constraint failed: users.email", seen)

    def test_an_app_s_own_text_is_not_touched(self) -> None:
        self.assertEqual(error_text(ValueError(f"x\n{DETAIL}")), f"x\n{DETAIL}")


class Groups(unittest.TestCase):
    def test_a_cycle_and_what_is_not_an_error(self) -> None:
        group = Exception("many")
        group.exceptions = (ValueError("a"), "text", group)  # type: ignore[attr-defined]
        self.assertEqual([v["value"] for v in exception_values(group)], ["a", "many"])
        plain = plain_error(group)
        self.assertEqual([e["message"] for e in plain["errors"]], ["a"])
        group.exceptions = "abc"  # type: ignore[attr-defined]
        self.assertEqual(len(exception_values(group)), 1)


if __name__ == "__main__":
    unittest.main()
