"""Fita in structlog: a processor.

::

    import structlog
    import fita.structlog

    structlog.configure(processors=[
        structlog.processors.add_log_level,
        fita.structlog.processor,          # before the one that renders
        structlog.dev.ConsoleRenderer(),
    ])

Each event goes to Fita as a log, with its fields (including those from ``bind``), and goes on unchanged to the
rest of the chain: the processor does not change anything in the event. The error of ``log.exception`` goes as
the ``error`` field, with the stack without source code (the ``exception`` that ``format_exc_info`` writes, with
the lines of the file, does not leave the app).

With structlog on top of ``logging`` (``structlog.stdlib.LoggerFactory``), the handler ``fita.init`` already put
on ``logging`` does the sending, and the processor does not send again: the log goes only once. This module does
not import structlog; the package does not depend on it.
"""

from __future__ import annotations

import logging
import sys
from collections.abc import MutableMapping
from typing import Any

from ._current import current_client
from ._details import plain_error
from ._fields import structured_fields

__all__ = ["processor"]

_LEVELS = {
    "debug": "debug",
    "info": "info",
    "msg": "info",
    "log": "info",
    "warn": "warn",
    "warning": "warn",
    "error": "error",
    "err": "error",
    "exception": "error",
    "critical": "error",
    "fatal": "error",
}


def _error(event: MutableMapping[str, Any]) -> BaseException | None:
    exc = event.get("exc_info")
    if isinstance(exc, BaseException):
        return exc
    if isinstance(exc, tuple) and len(exc) == 3 and isinstance(exc[1], BaseException):
        return exc[1]
    if exc is True or "exception" in event:
        found = sys.exc_info()[1]
        return found if isinstance(found, BaseException) else None
    return None


def processor(logger: Any, method_name: str, event_dict: Any) -> Any:
    """The structlog processor: sends the event to Fita and returns it as it came."""
    try:
        client = current_client()
        if not client._enabled or not isinstance(event_dict, MutableMapping):
            return event_dict
        if isinstance(logger, logging.Logger) and client._logging_hook is not None:
            return event_dict
        level = _LEVELS.get(str(method_name).lower()) or _LEVELS.get(str(event_dict.get("level", "")).lower(), "info")
        fields = structured_fields(event_dict)
        error = _error(event_dict)
        if error is not None:
            fields["error"] = plain_error(error)
        origin = event_dict.get("logger") or getattr(logger, "name", None)
        message = event_dict.get("event")
        client._guard.run(
            "structlog",
            None,
            client._log,
            level,
            message if message is not None else "",
            fields,
            origin if isinstance(origin, str) else None,
        )
    except Exception:
        pass
    return event_dict
