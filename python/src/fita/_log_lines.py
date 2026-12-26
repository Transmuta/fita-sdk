"""A log line the app wrote as JSON (``contract/log-lines.json``): the object becomes a log with its own level and
fields. Without this the whole JSON was the message: no field could be filtered, and a ``"severity": "warning"``
arrived as ``info``. The message is ``message`` or ``msg``; a logger that writes only an event and its data keeps
the line as the message, and still gets its level and fields."""

from __future__ import annotations

import json
import math
from typing import Any, NamedTuple

# lines over this stay as text, unread: parsing is paid in the app's process
MAX_LINE_BYTES = 65_536

LEVEL_OF_NAME = {
    **dict.fromkeys(("debug", "dbug", "trace", "verbose", "silly", "fine", "finer", "finest"), "debug"),
    **dict.fromkeys(("info", "information", "informational", "notice", "http", "log", "config"), "info"),
    **dict.fromkeys(("warn", "warning"), "warn"),
    **dict.fromkeys(("error", "eror", "err", "severe", "fatal", "panic", "dpanic", "crit", "critical"), "error"),
    **dict.fromkeys(("alert", "emerg", "emergency"), "error"),
}

# the names loggers give the message, the level and the time, in order
MESSAGE_NAMES = ("message", "msg", "@m", "short_message")
LEVEL_NAMES = ("level", "severity", "lvl", "levelname", "loglevel", "@l", "log.level")
TIME_NAMES = ("timestamp", "time", "ts", "@t", "@timestamp")
_ENVELOPE = frozenset((*MESSAGE_NAMES, *LEVEL_NAMES, *TIME_NAMES))


class LogLine(NamedTuple):
    """What a line became."""

    message: str
    level: str
    fields: dict[str, Any]


def _level(raw: object) -> str | None:
    """Fita's level for a logger's, by name or by pino's number; ``None`` when it is not one."""
    if isinstance(raw, str):
        return LEVEL_OF_NAME.get(raw.lower())
    if isinstance(raw, bool) or not isinstance(raw, (int, float)) or not math.isfinite(raw):
        return None
    return "error" if raw >= 50 else "warn" if raw >= 40 else "info" if raw >= 30 else "debug"


def read_log_line(line: str, level: str) -> LogLine | None:
    """The log in a JSON line, or ``None`` when the line is not one (it stays as text). ``level`` is the one the
    line came with, used when the object does not say its own."""
    if len(line) > MAX_LINE_BYTES:
        return None
    text = line.strip()
    if not (text.startswith("{") and text.endswith("}")) or len(text.encode("utf-8", "replace")) > MAX_LINE_BYTES:
        return None
    try:
        record = json.loads(text)
    except (ValueError, RecursionError):
        return None
    if not isinstance(record, dict):
        return None
    message = next((m for n in MESSAGE_NAMES if isinstance(m := record.get(n), str) and m), text)
    own = next((found for n in LEVEL_NAMES if (found := _level(record.get(n)))), level)
    return LogLine(message, own, {name: value for name, value in record.items() if name not in _ENVELOPE})
