"""What never leaves the app (https://fita.sh/docs/sdk, "What never leaves the app").

Every log, error, event and span goes through here before entering the queue. Two layers:

- **always hidden**, with no option to turn it off: password, secret, token, API key, private key,
  credential, ``authorization``, cookie and CSRF, by field name; and, in any text, ``Bearer …``, a JWT,
  the value of a URL parameter with a secret's name (``?token=…``) and the hidden-name field of an object
  the app turned into text (``str(body)``, a JSON, a ``repr``);
- **hidden by default, your choice**: CPF, CNPJ, card and CVV, by field name and by format in any text (a
  card number that passes Luhn, a CPF or CNPJ with the right check digits). ``allow`` lets an exact name
  through, and ``patterns: False`` turns off the search by format.

Field names go through the same text search, and are compared ignoring case, ``-`` and ``_``
(``accessToken``, ``X-Api-Key``, ``user_password``). Size has limits too: text up to 32,768 characters,
10 levels, 200 fields per object and 100 items per list. In a log, the 200 are the app's fields: the SDK's
own are never cut. The rules are the ones in ``contract/redact.json``.
"""

from __future__ import annotations

import dataclasses
import datetime as _dt
import enum
import itertools
import math
import re
from collections.abc import Callable, Iterable, Mapping
from dataclasses import dataclass, field
from typing import Any

from ._errors import stack_text
from ._text import safe_str

REDACTED = "[redacted]"

# The names that never leave: no option removes one of them.
_ALWAYS = (
    "senha",
    "password",
    "passwd",
    "secret",
    "token",
    "apikey",
    "privatekey",
    "credential",
    "authorization",
    "cookie",
    "csrf",
    "xsrf",
)

# The names hidden by default, which you can release with `allow`.
_BY_DEFAULT = ("cartao", "card", "cvv", "cpf", "cnpj")

MAX_STRING = 32 * 1024
MAX_DEPTH = 10
MAX_KEYS = 200
MAX_ITEMS = 100

_NOT_NAME = re.compile(r"[^a-z0-9]")

# Runs of 11 to 19 digits, with a dot, dash, slash or space between them, that touch neither an ASCII letter
# nor a digit on either side: the release's SHA, a UUID and a hexadecimal id are not documents. The cost: a
# CPF glued to letters ("CPF52998224725") is not found in text (a field with a sensitive name is still
# hidden by its name). ASCII digits and letters only: Python's `\d` and `\w` would also match those of other
# scripts.
_DIGIT_RUN = re.compile(r"(^|[^0-9A-Za-z])([0-9](?:[ ./-]?[0-9]){10,18})(?![0-9A-Za-z])")
# A URL parameter: after ?, &, ; or a space, or at the start of the text. The start matters: OpenTelemetry
# records the query without the ? (url.query = "token=…&id=7"), and a log writes "token=abc".
#
# The expression matches only the name and the equals sign, and the secret word is searched for in the name,
# in `_hide_params`. With the word inside the expression, a URL with "key" repeated and no equals sign made
# the search backtrack at every letter: 32 KB, from a single request, stopped the process for 4 seconds.
_PARAM = re.compile(r"(?:^|[?&;\s])([a-z0-9_-]*)=", re.IGNORECASE)
_SECRET_WORD = re.compile(r"token|key|senha|secret|password|passwd|code|signature|sig|auth", re.IGNORECASE)
_PARAM_VALUE = re.compile(r"[^&#\s\"']*")
# what the object search has already redacted: the quoted value, or the whole `[redacted]`
_PARAM_DONE = re.compile(r"""\\*["']|\[redacted\](?=[,}\])"'\s&#]|\Z)""")
# `Bearer <token>`: 8 or more token characters. Something short with only letters is a word ("Bearer
# authentication failed"), and stays.
_BEARER = re.compile(r"(^|[^a-z0-9])(bearer[ \t]+)([a-z0-9._~+/=-]{8,})", re.IGNORECASE)
_WORD = re.compile(r"[a-z]{1,19}\.?", re.IGNORECASE)
# A JWT on its own. What comes before it cannot be from its alphabet: otherwise, a repeated "eyJ" would
# restart the search every three letters.
_JWT = re.compile(r"(^|[^A-Za-z0-9_-])eyJ[A-Za-z0-9_-]+\.eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]*")

# The object inside a text, by the `objects_about` rule of the contract: the name, what closes it (the quote,
# with the backslashes of a JSON inside another, or the `]` of print_r), and the separator, which does not
# count when followed by another one (`Token::create`, `token == x`). With `(?<!…)`, the search only starts at
# the beginning of a name, and never backtracks.
_NAMED = re.compile(
    r"""(?<![A-Za-z0-9_-])([A-Za-z0-9_-]+)(?:(\\*["'])|(\]))?[ ]*(=>|:|=(?!>))(?![:=])([ ]*)(?=(\\*["'])?)"""
)
# what opens, what closes and the quote, inside which brackets do not count. The `(?<!…)` reads each run of
# backslashes only once
_NESTED = re.compile(r"""([{\[])|([}\]])|(?<!\\)\\*["']""")
# how far the unquoted value goes: after `[name] =>`, the rest of the line; with a quoted name or a colon with
# no space after it, also up to a space; in the others, up to the `)`
_REST_OF_LINE = re.compile(r"[^\r\n]*")
_ONE_WORD = re.compile(r"[^,}\] \r\n]*")
_ONE_ITEM = re.compile(r"[^,}\])\r\n]*")


def _normalize(name: str) -> str:
    return _NOT_NAME.sub("", name.lower())


def _always(normalized: str) -> bool:
    return any(item in normalized for item in _ALWAYS)


@dataclass
class Policy:
    """The redaction policy: which names are secrets, whether to look for documents in text, and what
    ``allow`` tried to release and could not."""

    is_secret_name: Callable[[str], bool]
    patterns: bool = True
    refused: list[str] = field(default_factory=list)


def make_policy(option: object = None) -> Policy:
    """The policy from the ``redact`` option: a list of fields, or the dictionary
    ``{"fields": [...], "allow": [...], "patterns": bool}``. A field is a text (the name contains it)
    or a compiled expression (``re.compile``)."""
    if isinstance(option, (list, tuple)):
        o: Mapping[str, Any] = {"fields": list(option)}
    elif isinstance(option, Mapping):
        o = option
    else:
        o = {}
    extra = o.get("fields")
    extra = list(extra) if isinstance(extra, (list, tuple)) else []
    added = [n for n in (_normalize(r) for r in extra if isinstance(r, str)) if n != ""]
    expressions = [r for r in extra if isinstance(r, re.Pattern)]

    allowed: set[str] = set()
    refused: list[str] = []
    allow = o.get("allow")
    for name in allow if isinstance(allow, (list, tuple)) else []:
        if not isinstance(name, str):
            continue
        n = _normalize(name)
        if n == "":
            continue
        if _always(n):
            refused.append(name)
        else:
            allowed.add(n)

    def is_secret_name(name: str) -> bool:
        n = _normalize(name)
        if _always(n):
            return True
        if n in allowed:
            return False
        return (
            any(item in n for item in _BY_DEFAULT)
            or any(item in n for item in added)
            or any(_safe_search(p, name) for p in expressions)
        )

    return Policy(is_secret_name=is_secret_name, patterns=o.get("patterns") is not False, refused=refused)


def _safe_search(pattern: re.Pattern[str], value: str) -> bool:
    try:
        return pattern.search(value) is not None
    except Exception:
        return False


def _luhn(digits: str) -> bool:
    total = 0
    for i, ch in enumerate(reversed(digits)):
        d = ord(ch) - 48
        if i % 2 == 1:
            d *= 2
            if d > 9:
                d -= 9
        total += d
    return total % 10 == 0


def _cpf_ok(d: str) -> bool:
    if d == d[0] * 11:
        return False

    def check(size: int) -> bool:
        total = sum((ord(d[i]) - 48) * (size + 1 - i) for i in range(size))
        r = (total * 10) % 11
        return (0 if r == 10 else r) == ord(d[size]) - 48

    return check(9) and check(10)


def _cnpj_ok(d: str) -> bool:
    if d == d[0] * 14:
        return False

    def check(size: int) -> bool:
        weights = (5, 4, 3, 2, 9, 8, 7, 6, 5, 4, 3, 2) if size == 12 else (6, 5, 4, 3, 2, 9, 8, 7, 6, 5, 4, 3, 2)
        total = sum((ord(d[i]) - 48) * weights[i] for i in range(size))
        r = total % 11
        return (0 if r < 2 else 11 - r) == ord(d[size]) - 48

    return check(12) and check(13)


def _document(match: re.Match[str]) -> str:
    before, run = match.group(1), match.group(2)
    digits = re.sub(r"[^0-9]", "", run)
    n = len(digits)
    secret = (
        (n == 11 and _cpf_ok(digits))
        or (n == 14 and _cnpj_ok(digits))
        # all-equal digits (a zeroed UUID) pass Luhn, and are not a card
        or (13 <= n <= 19 and len(set(digits)) > 1 and _luhn(digits))
    )
    return before + REDACTED if secret else match.group(0)


def _bearer(match: re.Match[str]) -> str:
    return match.group(0) if _WORD.fullmatch(match.group(3)) else match.group(1) + match.group(2) + REDACTED


def _hide_params(text: str) -> str:
    """The text with the value of every parameter that has a secret's name hidden."""
    out: list[str] = []
    start = position = 0
    while True:
        found = _PARAM.search(text, position)
        if found is None:
            break
        position = found.end()
        if _SECRET_WORD.search(found.group(1)) is None or _PARAM_DONE.match(text, position):
            continue
        out += (text[start:position], REDACTED)
        # the separator of the next one is not part of the value
        value = _PARAM_VALUE.match(text, position)
        start = position = value.end() if value else position
    return "".join((*out, text[start:])) if out else text


def _end_of_quoted(text: str, start: int, mark: str) -> int:
    """The end of the quoted text that starts at ``start``: after the same quote preceded by the same
    backslashes, or -1 if it never comes (the text was cut)."""
    position = start
    while (found := text.find(mark[-1], position)) >= 0:
        slashes = found
        while slashes > position and text[slashes - 1] == "\\":
            slashes -= 1
        if found - slashes == len(mark) - 1:
            return found + 1
        position = found + 1
    return -1


def _end_of_nested(text: str, start: int) -> int:
    """The end of the list or object that opens at ``start``, or -1 if it does not close."""
    depth = 0
    position = start
    while position >= 0 and (found := _NESTED.search(text, position)):
        position = found.end()
        if found.group(1):
            depth += 1
        elif found.group(2):
            depth -= 1
            if depth == 0:
                return position
        else:
            position = _end_of_quoted(text, position, found.group())
    return -1


def hide_objects(text: str, is_secret_name: Callable[[str], bool]) -> str:
    """The text without the values of the hidden-name fields of an object that became text: a JSON, a ``repr``,
    another language's dump. In a single pass, which skips what it has already hidden."""
    out: list[str] = []
    last = position = 0
    while found := _NAMED.search(text, position):
        position = found.end()
        name, closing, bracket, separator, spaces, mark = found.groups()
        start = found.start()
        before = text[start - 1] if start else ""
        if bracket:
            if before != "[" or separator != "=>":
                continue
        elif closing and before != closing[-1]:
            continue
        glued = separator == ":" and not spaces and not text.startswith("//", position)
        # with none of these, it is prose: "the token: expired yesterday"
        if not (
            closing
            or bracket
            or mark
            or glued
            or (before and before in "{[(,")
            or (before == " " and start > 1 and text[start - 2] in "{[(,")
        ):
            continue
        if not is_secret_name(name):
            continue
        if mark:
            end = _end_of_quoted(text, position + len(mark), mark)
            hidden = mark + REDACTED + (mark if end >= 0 else "")
        elif text.startswith(("{", "["), position):
            end = _end_of_nested(text, position)
            hidden = REDACTED
        else:
            stop = _REST_OF_LINE if bracket else _ONE_WORD if closing or glued else _ONE_ITEM
            value = stop.match(text, position)
            # trailing spaces are not part of the value: `Login { Senha = s3 }`
            end = position + len(value.group().rstrip(" ")) if value else position
            hidden = REDACTED
            if end == position:
                continue
        out += (text[last:position], hidden)
        # what does not close (text that was cut) is hidden to the end
        last = position = end if end >= 0 else len(text)
    return "".join((*out, text[last:])) if out else text


def redact_text(value: str, policy: Policy) -> str:
    """The text without credentials (``Bearer``, the JWT, an object's field and a parameter with a secret's
    name), always, and without cards, CPF and CNPJ when ``patterns`` is on. Order matters: a document replaced
    in the middle of a JWT would break it apart, and in ``authorization=Bearer abc`` the field and the
    parameter only go up to the space."""
    out = value[:MAX_STRING] + "…" if len(value) > MAX_STRING else value
    if "earer" in out or "EARER" in out.upper():
        out = _BEARER.sub(_bearer, out)
    if "eyJ" in out:
        out = _JWT.sub(lambda m: m.group(1) + REDACTED, out)
    if ":" in out or "=" in out:
        out = hide_objects(out, policy.is_secret_name)
    if policy.patterns and any("0" <= ch <= "9" for ch in out):
        out = _DIGIT_RUN.sub(_document, out)
    return _hide_params(out) if "=" in out else out


# what disappears instead of becoming text: a function, for example, says nothing in a log
_MISSING: Any = object()


class _Cleaner:
    """One pass over the value, tracking the objects open along the way, to find cycles."""

    def __init__(self, policy: Policy) -> None:
        self._policy = policy
        self._open: set[int] = set()

    def clean(self, v: object, depth: int) -> Any:
        """The redacted copy of a value. What raises when read becomes ``[unreadable]``, and nothing else does."""
        try:
            if v is None or isinstance(v, bool):
                return v
            if isinstance(v, int):
                return int(v)
            if isinstance(v, float):
                number = float(v)
                # infinity and NaN do not exist in JSON
                return number if math.isfinite(number) else str(number)
            if isinstance(v, str):
                return self._text(str(v))
            if callable(v) and not isinstance(v, (Mapping, list, tuple, set, frozenset)):
                return _MISSING
            if depth >= MAX_DEPTH:
                return "[…]"
            if id(v) in self._open:
                return "[circular]"
        except Exception:
            return "[unreadable]"
        self._open.add(id(v))
        try:
            return self._object(v, depth)
        except Exception:
            return "[unreadable]"
        finally:
            self._open.discard(id(v))

    def fields(self, log: Mapping[Any, Any]) -> dict[str, Any]:
        """The fields of a log, which already comes within the limit."""
        return self._pairs(log.items(), 0)

    def _text(self, value: str) -> str:
        return redact_text(value, self._policy)

    def _object(self, v: object, depth: int) -> Any:
        if isinstance(v, (bytes, bytearray, memoryview)):
            return f"[{len(v)} bytes]"
        if isinstance(v, _dt.datetime):
            if v.tzinfo is None:
                return v.isoformat()
            return v.astimezone(_dt.timezone.utc).isoformat().replace("+00:00", "Z")
        if isinstance(v, (_dt.date, _dt.time)):
            return v.isoformat()
        if isinstance(v, enum.Enum):
            return self.clean(v.value, depth)
        if isinstance(v, BaseException):
            return self._pairs([("name", type(v).__name__), ("message", safe_str(v)), ("stack", stack_text(v))], depth)
        if isinstance(v, (list, tuple, set, frozenset)):
            # copied before redacting: redaction takes time, and another thread of the app may change the collection
            items = list(itertools.islice(v, MAX_ITEMS))
            # a namedtuple also goes as a list, and the name of each position decides just like a field's
            names = getattr(v, "_fields", ()) if isinstance(v, tuple) else ()
            for i, name in enumerate(names[: len(items)]):
                if self._policy.is_secret_name(name):
                    items[i] = REDACTED
            cleaned = [self.clean(item, depth + 1) for item in items]
            return [None if item is _MISSING else item for item in cleaned]
        if isinstance(v, Mapping):
            return self._pairs(list(itertools.islice(v.items(), MAX_KEYS)), depth)
        if dataclasses.is_dataclass(v):
            return self._pairs([(f.name, getattr(v, f.name)) for f in dataclasses.fields(v)[:MAX_KEYS]], depth)
        return self._text(safe_str(v))

    def _pairs(self, pairs: Iterable[tuple[object, object]], depth: int) -> dict[str, Any]:
        out: dict[str, Any] = {}
        for name, value in pairs:
            key = name if isinstance(name, str) else safe_str(name)
            clean = REDACTED if self._policy.is_secret_name(key) else self.clean(value, depth + 1)
            if clean is not _MISSING:
                # the name is the app's text as much as the value is
                out[self._text(key)] = clean
        return out


def redact(value: object, policy: Policy) -> Any:
    """A copy of the value that can become JSON, already without what cannot leave. Never raises: what cannot
    be read (a ``__str__`` that raises, a cycle, an odd type) becomes text or disappears."""
    clean = _Cleaner(policy).clean(value, 0)
    return None if clean is _MISSING else clean


def message_text(value: object, policy: Policy) -> str:
    """The text of what the app passed as the message. Dictionaries and lists are redacted field by field
    before becoming text: afterwards, a name with a space and a value with a comma can no longer be told apart
    from the rest."""
    if isinstance(value, str):
        return value
    named = isinstance(value, tuple) and hasattr(value, "_fields")
    if isinstance(value, (Mapping, list, tuple, set, frozenset)) and not named:
        value = redact(value, policy)
    return safe_str(value)


# What the SDK itself puts in a log. Not an app field, so the field limit neither counts nor cuts it.
_LOG_OWN = frozenset(
    {"dt", "level", "message", "service", "env", "release", "user_id", "trace_id", "span_id", "logger"}
)


def _within_ceiling(log: Mapping[Any, Any]) -> dict[Any, Any]:
    """The log with the app's first ``MAX_KEYS`` fields, and with all of the SDK's."""
    out: dict[Any, Any] = {}
    left = MAX_KEYS
    for name, value in log.items():
        if not (isinstance(name, str) and (name in _LOG_OWN or name.startswith("flag."))):
            left -= 1
            if left < 0:
                continue
        out[name] = value
    return out


# The ids the SDK itself sets (the trace's and the error event's) go through untouched, if they have the exact
# shape of an id: 32 or 16 lowercase hexadecimal digits. With any other shape (whatever the app or before_send
# put there), redaction applies as usual.
_TRACE_ID = re.compile(r"[0-9a-f]{32}", re.ASCII)
_SPAN_ID = re.compile(r"[0-9a-f]{16}", re.ASCII)
_IDS: dict[str, tuple[tuple[tuple[str, ...], re.Pattern[str]], ...]] = {
    "log": ((("trace_id",), _TRACE_ID), (("span_id",), _SPAN_ID)),
    "error": (
        (("event_id",), _TRACE_ID),
        (("contexts", "trace", "trace_id"), _TRACE_ID),
        (("contexts", "trace", "span_id"), _SPAN_ID),
    ),
}


def _dig(value: object, path: tuple[str, ...]) -> object:
    for key in path:
        if not isinstance(value, Mapping):
            return None
        value = value.get(key)
    return value


def redact_item(kind: object, data: object, policy: Policy) -> Any:
    """The data of an item (``kind``: "log", "error", "event"…) redacted, with the SDK's ids untouched."""
    if kind == "log" and isinstance(data, Mapping) and len(data) > MAX_KEYS:
        clean: Any = _Cleaner(policy).fields(_within_ceiling(data))
    else:
        clean = redact(data, policy)
    for path, shape in _IDS.get(kind, ()) if isinstance(kind, str) else ():
        value = _dig(data, path)
        if not (isinstance(value, str) and shape.fullmatch(value)):
            continue
        parent = clean if len(path) == 1 else _dig(clean, path[:-1])
        if isinstance(parent, dict) and path[-1] in parent:
            parent[path[-1]] = value
    return clean
