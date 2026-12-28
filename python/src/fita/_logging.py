"""The app's ``logging``: one more handler on the root, and what the app already writes also goes to Fita.

The handler must not get in the way of the app's configuration, so the SDK wraps the three functions that
touch the root: ``basicConfig`` (which only acts on a root without handlers, and Fita's does not count), and
``dictConfig`` and ``fileConfig`` (which replace the root's handlers, and Fita's comes back after them).
``close`` leaves everything as it was.
"""

from __future__ import annotations

import logging
import logging.config
from collections.abc import Callable, Mapping
from typing import Any

from ._details import plain_error
from ._driver_text import REDACTED
from ._fields import hide_in_message, structured_fields
from ._log_lines import read_log_line
from ._redact import Policy

# (record): sends the log. Never raises
Emit = Callable[[logging.LogRecord], None]

# The attributes every LogRecord has: the rest came from the caller's `extra=`, and goes as fields.
# OpenTelemetry's (``otelTraceID``…) are also left out: the log already carries the ``trace_id``.
_RECORD_ATTRS = frozenset(logging.LogRecord("", 0, "", 0, "", (), None).__dict__) | {
    "message",
    "asctime",
    "taskName",
    "otelTraceID",
    "otelSpanID",
    "otelServiceName",
    "otelTraceSampled",
}


def level_of(number: int) -> str:
    """Fita's level for the ``logging`` number (loguru uses the same ones)."""
    if number >= logging.ERROR:
        return "error"
    if number >= logging.WARNING:
        return "warn"
    return "info" if number >= logging.INFO else "debug"


def is_line(record: logging.LogRecord) -> bool:
    """Whether the record is only a line the app wrote as JSON (``fita._log_lines``)."""
    return isinstance(record.msg, str) and not record.args and record.msg.lstrip()[:1] == "{"


def read_record(record: logging.LogRecord, policy: Policy) -> tuple[object, dict[str, Any], str]:
    """The message, the fields and the level of a record."""
    level = level_of(record.levelno)
    fields: dict[str, Any] = {
        k: v for k, v in record.__dict__.items() if k not in _RECORD_ATTRS and not k.startswith("_")
    }
    error = record.exc_info[1] if isinstance(record.exc_info, tuple) else None
    if isinstance(error, BaseException):
        fields["error"] = plain_error(error)
    msg: object = record.msg
    args = record.args
    if isinstance(msg, dict) and isinstance(msg.get("event"), str):
        # structlog through ``ProcessorFormatter``: the message is the event dictionary
        fields.update(structured_fields(msg))
        return msg["event"], fields, level
    if isinstance(args, Mapping) and args:
        # "login %(senha)s": the template is filled in with the secret's value already redacted
        hidden = {k: REDACTED if isinstance(k, str) and policy.is_secret_name(k, v) else v for k, v in args.items()}
        try:
            text = str(msg) % hidden
        except Exception:
            text = record.getMessage()
        return hide_in_message(text, args, policy), fields, level
    if not args and not isinstance(msg, str):
        # an object in place of the message: whoever sends it redacts it before it becomes text
        return msg, fields, level
    line = read_log_line(str(msg), level) if is_line(record) else None
    if line is not None:
        # what the app gave with `extra=` wins over what it wrote in the line
        return line.message, {**line.fields, **fields}, line.level
    return record.getMessage(), fields, level


class _LogHandler(logging.Handler):
    """Hands each record to the SDK, except the SDK's own."""

    def __init__(self, emit: Emit) -> None:
        super().__init__(logging.NOTSET)
        self._send = emit

    def emit(self, record: logging.LogRecord) -> None:
        if record.name == "fita" or record.name.startswith("fita."):
            return
        self._send(record)

    def handleError(self, record: logging.LogRecord) -> None:
        # never writes to the app's stderr because of a record of ours
        return


class LoggingHook:
    """Fita's handler on the ``logging`` root, from ``fita.init`` to ``close``."""

    def __init__(self, emit: Emit) -> None:
        self._handler = _LogHandler(emit)
        self._on = False
        # (module, name, the original function, the wrapped one)
        self._wrapped: list[tuple[Any, str, Any, Any]] = []

    def install(self) -> None:
        """Adds the handler and wraps the three functions."""
        self._on = True
        logging.getLogger().addHandler(self._handler)
        self._wrap(logging, "basicConfig", hide=True)
        self._wrap(logging.config, "dictConfig")
        self._wrap(logging.config, "fileConfig")

    def ensure(self) -> None:
        """Puts the handler back, if someone replaced the root's. Whoever replaces them outside ``logging``
        (the Celery worker) calls this afterwards."""
        root = logging.getLogger()
        if self._on and self._handler not in root.handlers:
            root.addHandler(self._handler)

    def uninstall(self) -> None:
        """Undoes ``install``."""
        self._on = False
        logging.getLogger().removeHandler(self._handler)
        for module, name, original, wrapper in self._wrapped:
            # if another library wrapped ours, the function stays: removing ours would remove theirs
            if getattr(module, name) is wrapper:
                setattr(module, name, original)

    def _wrap(self, module: Any, name: str, hide: bool = False) -> None:
        """Replaces a configuration function with one that puts the handler back on the root afterwards. With
        ``hide``, the function does not even see the handler: otherwise, the ``basicConfig`` the app calls
        after ``fita.init`` would do nothing."""
        original = getattr(module, name)

        def wrapper(*args: Any, **kwargs: Any) -> None:
            root = logging.getLogger()
            back = True
            if hide:
                back = self._handler in root.handlers
                root.removeHandler(self._handler)
            try:
                original(*args, **kwargs)
            finally:
                if back:
                    self.ensure()

        wrapper.__doc__ = original.__doc__
        wrapper.__wrapped__ = original  # type: ignore[attr-defined]
        setattr(module, name, wrapper)
        self._wrapped.append((module, name, original, wrapper))
