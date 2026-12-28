"""The text the SDK takes from an app value, and the time in the format Fita reads."""

from __future__ import annotations

import datetime as _dt
import time

from ._driver_text import without_row


def safe_str(value: object) -> str:
    """``str(value)``, or the name of the type when the app's ``__str__`` raises."""
    try:
        return str(value)
    except Exception:
        return f"<{type(value).__name__}>"


# how far from the driver's error one that repeats its text may be
_CHAIN = 5


def error_text(error: object) -> str:
    """The message of an error. A driver's goes without the values of the row, also when another error repeats
    it (Django's ``IntegrityError``, an app's ``raise RuntimeError(str(error))`` in the ``except``)."""
    text = safe_str(error)
    # the driver's parts always come on lines of their own
    if "\n" not in text:
        return text
    current: object = error
    for _ in range(_CHAIN):
        if _is_database(current):
            return without_row(text)
        current = read_safely(current, "__cause__") or read_safely(current, "__context__")
    return text


def read_safely(holder: object, name: str) -> object:
    """The attribute, or ``None``: an app's ``__getattr__`` or property may raise anything."""
    try:
        return getattr(holder, name, None)
    except Exception:
        return None


def _is_database(error: object) -> bool:
    """A driver's error for Postgres, or SQLAlchemy's around any driver's."""
    try:
        names = ("sqlstate", "pgcode", "orig")
        return isinstance(error, BaseException) and any(hasattr(error, name) for name in names)
    except Exception:
        return False


def iso_utc(when: float | None = None) -> str:
    """The time in UTC, with milliseconds: ``2026-01-31T12:00:00.000Z``. Without ``when``, the current time."""
    moment = _dt.datetime.fromtimestamp(time.time() if when is None else when, _dt.timezone.utc)
    return moment.isoformat(timespec="milliseconds").replace("+00:00", "Z")
