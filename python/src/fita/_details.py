"""What an error says besides its type, message and stack (``contract/error_details.json``): the code and the
names that the system and the database drivers put on it (``ECONNREFUSED``; ``23505`` and the constraint that
was broken).

A closed list, and never everything on the error: a driver also puts the row's values there (Postgres's
``detail``, SQLAlchemy's ``params``), and an HTTP client, the whole request with its headers. Each driver keeps
them somewhere else: psycopg in ``sqlstate`` and ``diag``, psycopg2 in ``pgcode`` and ``diag``, asyncpg in
attributes of the error, MySQL's in a number and ``sqlstate``, sqlite3 in ``sqlite_errorname``.
"""

from __future__ import annotations

import errno as _errno
import math
from typing import Any

from ._errors import MAX_VALUES, cause_of, inner_errors, stack_text
from ._text import error_text, read_safely

# the names in the event, and the attribute with the same thing in Python's style
_NAMES = {
    "code": ("code",),
    "errno": ("errno",),
    "syscall": ("syscall",),
    "hostname": ("hostname",),
    "address": ("address",),
    "port": ("port",),
    "status": ("status",),
    "statusCode": ("statusCode", "status_code"),
    "severity": ("severity",),
    "sqlState": ("sqlState",),
    "schema": ("schema", "schema_name"),
    "table": ("table", "table_name"),
    "column": ("column", "column_name"),
    "constraint": ("constraint", "constraint_name"),
}
_DIAG = {
    "severity": "severity",
    "schema": "schema_name",
    "table": "table_name",
    "column": "column_name",
    "constraint": "constraint_name",
}
MAX_TEXT = 200


def _read(holder: object, *names: str) -> str | int | float | None:
    """The first of the attributes that is a non-empty text or a number."""
    for name in names:
        try:
            value = getattr(holder, name, None)
        except Exception:
            continue
        if isinstance(value, bool):
            continue
        if isinstance(value, str) and value:
            return str(value)[:MAX_TEXT]
        if isinstance(value, int) or (isinstance(value, float) and math.isfinite(value)):
            return value
    return None


def _of_driver(error: BaseException) -> dict[str, str | int | float | None]:
    """What the drivers keep under names of their own."""
    out: dict[str, str | int | float | None] = {}
    state = _read(error, "sqlstate", "pgcode")
    number = _read(error, "errno")
    if state is not None:
        # MySQL's driver already has a number of its own for the error
        out["sqlState" if isinstance(number, int) else "code"] = state
    elif read_safely(error, "sqlite_errorname"):
        out["code"] = _read(error, "sqlite_errorname")
        out["errno"] = _read(error, "sqlite_errorcode")
    elif isinstance(error, OSError) and isinstance(number, int):
        out["code"] = _errno.errorcode.get(number)
    elif _is_mysql(error):
        out["errno"] = error.args[0]
    diag = read_safely(error, "diag")
    if diag is not None:
        out.update({name: _read(diag, attribute) for name, attribute in _DIAG.items()})
    response = read_safely(error, "response")
    if isinstance(response, dict):
        # botocore: the service's code for the refusal
        inner = response.get("Error")
        code = inner.get("Code") if isinstance(inner, dict) else None
        out["code"] = code[:MAX_TEXT] if isinstance(code, str) and code else None
    elif response is not None:
        # requests and httpx: only the status, never the response
        out["status"] = _read(response, "status_code")
    return out


def _is_mysql(error: BaseException) -> bool:
    """PyMySQL and mysqlclient: ``args`` is the error's number and its text, which has the row's values."""
    module = type(error).__module__ or ""
    args = error.args
    return module.startswith(("pymysql", "MySQLdb")) and len(args) == 2 and type(args[0]) is int


def _own(error: BaseException) -> dict[str, str | int | float]:
    """The details on this error alone."""
    found = _of_driver(error)
    # SQLAlchemy puts the driver's error in `orig` (which is also the cause) and, in `code`, the page of its docs
    wrapper = isinstance(read_safely(error, "orig"), BaseException)
    for name, attributes in _NAMES.items():
        if found.get(name) is None and not (wrapper and name == "code"):
            found[name] = _read(error, *attributes)
    return {name: value for name in _NAMES if (value := found.get(name)) is not None}


def error_details(error: object) -> dict[str, str | int | float]:
    """The details of the error, of the ones inside it and of what caused it, by name: the closest to the error the
    app saw wins."""
    out: dict[str, str | int | float] = {}
    seen: set[int] = set()
    waiting: list[object] = [error]
    while waiting and len(seen) < MAX_VALUES:
        current = waiting.pop(0)
        if not isinstance(current, BaseException) or id(current) in seen:
            continue
        seen.add(id(current))
        for name, value in _own(current).items():
            out.setdefault(name, value)
        waiting += [*inner_errors(current), cause_of(current)]
    return out


def plain_error(error: BaseException) -> dict[str, Any]:
    """An error as a log's field: what it is, its details, what caused it and the errors inside, without source
    code."""
    return _plain(error, set())


def _plain(error: BaseException, seen: set[int]) -> dict[str, Any]:
    seen.add(id(error))

    def fresh(other: BaseException | None) -> bool:
        return other is not None and id(other) not in seen and len(seen) < MAX_VALUES

    out: dict[str, Any] = {"name": type(error).__name__, "message": error_text(error), "stack": stack_text(error)}
    out.update(_own(error))
    inner = [_plain(e, seen) for e in inner_errors(error) if fresh(e)]
    cause = cause_of(error)
    if cause is not None and fresh(cause):
        out["cause"] = _plain(cause, seen)
    if inner:
        out["errors"] = inner
    return out
