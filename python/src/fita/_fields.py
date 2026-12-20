"""The fields of a log: the caller's, structlog's and the error's, plus the message without the secret
that came in a field."""

from __future__ import annotations

import re
from collections.abc import Mapping
from typing import Any

from ._errors import stack_text
from ._redact import REDACTED, Policy
from ._text import safe_str

# What structlog puts in the event that is not an app field: the formatted stack (with source code, which
# never leaves the app) and its internals.
_STRUCTLOG_SKIP = frozenset({"event", "level", "timestamp", "logger", "exc_info", "exception", "stack", "stack_info"})


def merge_fields(fields: object, extra: dict[str, Any]) -> dict[str, Any]:
    """The fields from the dictionary plus the keyword arguments, which win. Runs before the protection
    around the calls (``Guard.run``): an app dictionary that raises when read is left out."""
    try:
        return {**fields, **extra} if isinstance(fields, Mapping) else dict(extra)
    except Exception:
        return dict(extra)


def structured_fields(event: Mapping[str, Any]) -> dict[str, Any]:
    """The fields of a structlog event, without the message, the level and structlog's internals."""
    return {k: v for k, v in event.items() if isinstance(k, str) and k not in _STRUCTLOG_SKIP and not k.startswith("_")}


def error_field(error: BaseException) -> dict[str, Any]:
    """The error as a log field: name, message and the stack without source code."""
    return {"name": type(error).__name__, "message": safe_str(error), "stack": stack_text(error)}


def hide_in_message(message: str, fields: Mapping[Any, Any], policy: Policy) -> str:
    """The message text without the value of any field that has a secret's name (``senha``, ``token``,
    ``cpf``…): every occurrence of it, as a whole word, becomes ``[redacted]``. A message built from a
    template (``"login %(senha)s"``, ``"login {senha}"``) carries the raw value of the field."""
    try:
        for key, value in fields.items():
            if not isinstance(key, str) or isinstance(value, bool) or not isinstance(value, (str, int, float)):
                continue
            raw = str(value)
            if raw == "" or raw not in message or not policy.is_secret_name(key):
                continue
            message = re.sub(rf"(?<!\w){re.escape(raw)}(?!\w)", REDACTED, message)
    except Exception:
        pass
    return message
