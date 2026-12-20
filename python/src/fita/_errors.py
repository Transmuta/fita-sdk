"""The error in the Sentry format, which Fita's ingest reads (``POST /api/<n>/envelope/``).

Using their protocol, rather than one of our own, is what lets the same server accept both the Sentry
SDKs and Fita's without two entry points.

The stack goes from the oldest frame to the newest, and the last one is where it broke. The chain of
causes (``__cause__``, or ``__context__`` when nobody suppressed it) goes from the deepest cause to the
error the app saw, which comes last. No local variables and no source code: only file, line, function
and module. That is why the frames come from ``traceback.walk_tb``, which does not open the file.
"""

from __future__ import annotations

import json
import os
import sysconfig
import traceback
import uuid
from types import TracebackType
from typing import Any

from ._text import iso_utc, safe_str

MAX_FRAMES = 50
MAX_CAUSES = 5

# Where the id of an error's first send is kept, on the error itself.
_SENT_ID = "__fita_event_id__"


def _library_roots() -> tuple[str, ...]:
    roots = set()
    for name in ("stdlib", "platstdlib", "purelib", "platlib"):
        try:
            path = sysconfig.get_paths().get(name)
        except Exception:
            path = None
        if path:
            roots.add(os.path.normcase(os.path.abspath(path)))
    return tuple(sorted(roots))


_LIBRARY_ROOTS = _library_roots()


def _in_app(path: str) -> bool:
    if path.startswith("<"):
        return False
    normalized = os.path.normcase(path)
    if "site-packages" in normalized or "dist-packages" in normalized:
        return False
    return not any(normalized.startswith(root + os.sep) for root in _LIBRARY_ROOTS)


def frames(tb: TracebackType | None) -> list[dict[str, Any]]:
    """The stack frames, from oldest to newest, at most the 50 closest to the error."""
    out: list[dict[str, Any]] = []
    for frame, lineno in traceback.walk_tb(tb):
        code = frame.f_code
        path = code.co_filename
        entry: dict[str, Any] = {
            "filename": path,
            "function": code.co_name,
            "lineno": lineno,
            "in_app": _in_app(path),
        }
        if os.path.isabs(path):
            entry["abs_path"] = path
        module = frame.f_globals.get("__name__")
        if isinstance(module, str):
            entry["module"] = module
        out.append(entry)
    return out[-MAX_FRAMES:]


def stack_text(error: BaseException) -> str:
    """The stack as text, the way Python writes it, but without the source code lines."""
    lines = ["Traceback (most recent call last):"]
    for frame in frames(error.__traceback__):
        lines.append(f'  File "{frame["filename"]}", line {frame["lineno"]}, in {frame["function"]}')
    message = safe_str(error)
    lines.append(f"{type(error).__name__}: {message}" if message else type(error).__name__)
    return "\n".join(lines)


def _one(error: object) -> dict[str, Any]:
    if isinstance(error, BaseException):
        value: dict[str, Any] = {"type": type(error).__name__, "value": safe_str(error)}
        module = type(error).__module__
        if module and module != "builtins":
            value["module"] = module
        stack = frames(error.__traceback__)
        if stack:
            value["stacktrace"] = {"frames": stack}
        return value
    # `capture_error("text")` and the like: no stack, with the value as the message
    if isinstance(error, str):
        message = error
    else:
        try:
            message = json.dumps(error, ensure_ascii=False, default=str)
        except Exception:
            message = safe_str(error)
    return {"type": "Error", "value": message}


def _cause(error: BaseException) -> BaseException | None:
    if error.__cause__ is not None:
        return error.__cause__
    if error.__suppress_context__:
        return None
    return error.__context__


def exception_values(error: object) -> list[dict[str, Any]]:
    """The error's chain, from the deepest cause up to the error, in Sentry's ``exception.values`` format."""
    chain: list[dict[str, Any]] = []
    seen: set[int] = set()
    current: object = error
    while current is not None and len(chain) < MAX_CAUSES and id(current) not in seen:
        seen.add(id(current))
        chain.append(_one(current))
        current = _cause(current) if isinstance(current, BaseException) else None
    chain.reverse()
    return chain


def event_id() -> str:
    """An event id: 32 hexadecimal digits, as Sentry requires."""
    return uuid.uuid4().hex


def sent_id(error: object) -> str | None:
    """The id it was sent with, if this same error was already sent: it goes out only once, wherever it
    comes from (the framework's handler, the unhandled error, the app's ``capture_error``)."""
    if not isinstance(error, BaseException):
        return None
    try:
        sent = error.__dict__.get(_SENT_ID)
    except Exception:
        return None
    return sent if isinstance(sent, str) else None


def mark_sent(error: object, ident: str) -> None:
    """Keeps on the error the id it was sent with."""
    if isinstance(error, BaseException):
        try:
            setattr(error, _SENT_ID, ident)
        except Exception:
            # an error that does not accept attributes may go twice, but it never fails to go
            pass


def dumps(value: Any) -> str:
    """Compact JSON, like ``JSON.stringify``: no spaces, with accents and emoji in UTF-8. Text the app sent
    with a broken emoji (one half of a surrogate pair on its own) goes out with U+FFFD in its place: Fita
    would reject the whole request, with the other items of the batch. All JSON in the SDK goes through here."""
    out = json.dumps(value, ensure_ascii=False, separators=(",", ":"), default=str)
    try:
        out.encode("utf-8")
    except UnicodeEncodeError:
        # UTF-16 joins a pair that came in two halves, and replaces only the half left on its own
        out = out.encode("utf-16-le", "surrogatepass").decode("utf-16-le", "replace")
    return out


def envelope(event: dict[str, Any], sdk: dict[str, str]) -> bytes:
    """The Sentry envelope with one event: header, item header and the event, one per line. ``length`` is
    the size of the event in UTF-8 bytes."""
    body = dumps(event).encode("utf-8")
    header = dumps({"event_id": event["event_id"], "sent_at": iso_utc(), "sdk": sdk}).encode("utf-8")
    item = dumps({"type": "event", "length": len(body)}).encode("utf-8")
    return header + b"\n" + item + b"\n" + body + b"\n"
