"""Fita in loguru: a sink.

::

    from loguru import logger
    import fita.loguru

    logger.add(fita.loguru.sink, level="INFO")

Each record goes to Fita as a log, with ``extra`` (from ``bind`` and ``contextualize``) as fields, and the error
of ``logger.exception`` as the ``error`` field, with the stack without source code. The level given to ``add``
applies, and so does ``fita.init(log_level=...)``. The app's other sinks stay as they were.

If the app sends ``logging`` to loguru (the ``InterceptHandler``), use ``fita.init(logging=False)``: loguru
already delivers everything, and each log would go twice. This module does not import loguru; the package does
not depend on it.
"""

from __future__ import annotations

from logging import INFO
from typing import Any

from ._current import current_client
from ._details import plain_error
from ._log_lines import read_log_line
from ._logging import level_of

__all__ = ["sink"]


def sink(message: Any) -> None:
    """The loguru sink: sends the record to Fita."""
    try:
        client = current_client()
        if not client._enabled:
            return
        record = message.record
        fields: dict[str, Any] = dict(record.get("extra") or {})
        exc = record.get("exception")
        value = getattr(exc, "value", None)
        if isinstance(value, BaseException):
            fields["error"] = plain_error(value)
        level = getattr(record.get("level"), "no", None)
        when = record.get("time")
        # loguru's numbers are the same as logging's
        name = level_of(level if isinstance(level, int) else INFO)
        text = record.get("message", "")
        line = read_log_line(text, name) if isinstance(text, str) and text.lstrip()[:1] == "{" else None
        if line is not None:
            text, name, fields = line.message, line.level, {**line.fields, **fields}
        client._guard.run(
            "loguru",
            None,
            client._log,
            name,
            text,
            fields,
            record.get("name") if isinstance(record.get("name"), str) else None,
            when.timestamp() if hasattr(when, "timestamp") else None,
        )
    except Exception:
        pass
