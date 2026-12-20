"""The text the SDK takes from an app value, and the time in the format Fita reads."""

from __future__ import annotations

import datetime as _dt
import time


def safe_str(value: object) -> str:
    """``str(value)``, or the name of the type when the app's ``__str__`` raises."""
    try:
        return str(value)
    except Exception:
        return f"<{type(value).__name__}>"


def iso_utc(when: float | None = None) -> str:
    """The time in UTC, with milliseconds: ``2026-01-31T12:00:00.000Z``. Without ``when``, the current time."""
    moment = _dt.datetime.fromtimestamp(time.time() if when is None else when, _dt.timezone.utc)
    return moment.isoformat(timespec="milliseconds").replace("+00:00", "Z")
