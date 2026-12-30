"""What never leaves the app (https://fita.sh/docs/sdk, "What never leaves the app").

Every log, error, event and span goes through here before entering the queue. Two layers:

- **credentials**: password, secret, token, API key, private key, credential, ``authorization``, cookie and
  CSRF, anywhere in the field name; and, in any text, ``Bearer …``, a JWT, the value of a URL parameter with
  a secret's name (``?token=…``) and the hidden-name field of an object the app turned into text
  (``str(body)``, a JSON, a ``repr``). ``Bearer …`` and a JWT have no option that releases them, and neither do
  the password of a connection address and the row in a database's error (``_driver_text``);
- **personal data**: CPF, CNPJ, card and CVV, as a whole word of the field name and by format in any text (a
  card number that passes Luhn, a CPF or CNPJ with the right check digits). ``patterns: False`` turns off the
  search by format.

What cannot be a secret stays: ``True``, ``False`` and a count of tokens (``prompt_tokens: 812``). And ``allow``
lets any exact name through, credentials included, with a warning.

Field names go through the same text search, and are compared ignoring case, ``-`` and ``_``
(``accessToken``, ``X-Api-Key``, ``user_password``). Size has limits too: text up to 32,768 characters,
10 levels, 200 fields per object and 100 items per list. In a log, the 200 are the app's fields: the SDK's
own are never cut. The rules are the ones in ``contract/redact.json``, version 2.
"""

from __future__ import annotations

import dataclasses
import datetime as _dt
import enum
import functools
import itertools
import math
import re
from collections.abc import Callable, Iterable, Mapping
from dataclasses import dataclass, field
from typing import Any

from ._command_log import command_of, hide_document_field, is_document_field
from ._details import plain_error
from ._driver_text import hide_driver_text, hide_passwords
from ._objects import REDACTED, SPACE, Cover, bare_value, hide_objects
from ._query_log import (
    NOTHING_KNOWN,
    Known,
    has_query,
    hide_piece,
    is_bind,
    is_gorm,
    is_listed,
    is_query_field,
    known_of,
    waits_for_parameters,
)
from ._text import error_text, safe_str
from ._tokens import hide_tokens

# The names of credentials, which count anywhere in the field name (``accesstoken``).
_CREDENTIALS = (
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

# The names of personal data, which count as a whole word of the field name: `card_number` and `cardNumber`, and
# not `discard`. The last three are the ones people write together.
_PERSONAL = re.compile(r"cart(?:ao|oes)|cards?|cvvs?|cpfs?|cnpjs?|creditcards?|debitcards?|cardnumbers?")
_LOWER_UPPER = re.compile(r"([a-z])([A-Z])")
_UPPER_WORD = re.compile(r"([A-Z])([A-Z][a-z])")
_NOT_LETTER = re.compile(r"[^a-z]+")

MAX_STRING = 32 * 1024
MAX_DEPTH = 10
MAX_KEYS = 200
MAX_ITEMS = 100

# the field names whose decision is kept, and up to what length: together, less than 1 MB
_KNOWN_NAMES = 2048
_SHORT_NAME = 64

_NOT_NAME = re.compile(r"[^a-z0-9]")

# Runs of 11 to 19 digits, with a dot, dash, slash or space between them, that touch neither an ASCII letter
# nor a digit on either side: the release's SHA, a UUID and a hexadecimal id are not documents. The cost: a
# CPF glued to letters ("CPF52998224725") is not found in text (a field with a sensitive name is still
# hidden by its name). ASCII digits and letters only: Python's `\d` and `\w` would also match those of other
# scripts.
_DIGIT = re.compile(r"[0-9]")
_DIGIT_RUN = re.compile(r"(^|[^0-9A-Za-z])([0-9](?:[ ./-]?[0-9]){10,18})(?![0-9A-Za-z])")
# A URL parameter: after ?, &, ; or a space, or at the start of the text. The start matters: OpenTelemetry
# records the query without the ? (url.query = "token=…&id=7"), and a log writes "token=abc".
#
# The expression matches only the name and the equals sign, and the secret word is searched for in the name,
# in `_hide_params`. With the word inside the expression, a URL with "key" repeated and no equals sign made
# the search backtrack at every letter: 32 KB, from a single request, stopped the process for 4 seconds.
# Before the name, any space of Python's counts too.
_PARAM = re.compile(rf"(?:^|[?&;\s{SPACE}])([a-z0-9_-]*)=", re.IGNORECASE)
_TIME = re.compile(r"[0-9]+(?:\.[0-9]+)?(?:ms|[uµμn]?s)")
_SECRET_WORD = re.compile(r"token|key|senha|secret|password|passwd|code|signature|sig|auth", re.IGNORECASE)
# an unusual space is part of the value: nobody knows which side of it the secret is on
_PARAM_VALUE = re.compile(r"[^&# \t\n\r\"']*")
# what the object search has already redacted: the quoted value, or the whole `[redacted]`
_PARAM_DONE = re.compile(r"""\\*["']|\[redacted\](?=[,}\])"' \t\n\r&#]|\Z)""")


def _normalize(name: str) -> str:
    return _NOT_NAME.sub("", name.lower())


def _is_credential(normalized: str) -> bool:
    return any(item in normalized for item in _CREDENTIALS)


def _words(name: str) -> list[str]:
    """The words of a name: ``cardNumber``, ``CPFCliente`` and ``user.card_2`` have ``card``, ``cpf`` and
    ``card``."""
    spaced = _UPPER_WORD.sub(r"\1 \2", _LOWER_UPPER.sub(r"\1 \2", name))
    return _NOT_LETTER.split(spaced.lower())


def _is_secret_param(name: str) -> bool:
    return _SECRET_WORD.search(name) is not None


def _harmless(name: str, value: object, is_secret: Callable[[str], bool]) -> bool:
    """Whether the value cannot be a secret: ``has_password: True``, and a count, which is a number under
    ``tokens``, in the plural, with nothing else of a credential in the name. Any other number may be one
    (``reset_token: 482913``)."""
    if isinstance(value, bool):
        return True
    if not isinstance(value, (int, float)):
        return False
    words = _words(name)
    rest = [word for word in words if word != "tokens"]
    return len(rest) < len(words) and not is_secret("".join(rest))


@dataclass
class Policy:
    """The redaction policy: which names are secrets, whether to look for documents in text, and the
    credentials ``allow`` released, for the warning."""

    #: is the value hidden by the field name? Without the value, or with a text, the name alone decides
    is_secret_name: Callable[..., bool]
    #: the same for a parameter in a text (``?code=…``), whose list of names is longer
    is_secret_param: Callable[[str, str], bool]
    patterns: bool = True
    released: list[str] = field(default_factory=list)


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

    allow = o.get("allow")
    names = [n for n in allow if isinstance(n, str) and _normalize(n)] if isinstance(allow, (list, tuple)) else []
    allowed = {_normalize(name) for name in names}

    def chosen(name: str, n: str) -> bool | None:
        """What the app chose comes first: the name it lets through, and the one it hides whatever the value."""
        if n in allowed:
            return False
        if any(item in n for item in added) or any(_safe_search(p, name) for p in expressions):
            return True
        return None

    def verdict(name: str) -> tuple[bool, bool]:
        """Whether the name hides the value, and whether a harmless value still goes out."""
        n = _normalize(name)
        choice = chosen(name, n)
        if choice is not None:
            return choice, False
        return _is_credential(n) or any(_PERSONAL.fullmatch(word) for word in _words(name)), True

    # an app's field names repeat in every log
    remembered = functools.lru_cache(maxsize=_KNOWN_NAMES)(verdict)

    def is_secret_name(name: str, value: object = None) -> bool:
        hidden, unless_harmless = (remembered if len(name) <= _SHORT_NAME else verdict)(name)
        return hidden and not (unless_harmless and _harmless(name, value, _is_credential))

    def is_secret_param(name: str, value: str) -> bool:
        if not _is_secret_param(name):
            return False
        n = _normalize(name)
        choice = chosen(name, n)
        if choice is not None:
            return choice
        # Ecto's time to read the rows, whose name has `code` in it
        is_time = n == "decode" and _TIME.fullmatch(value) is not None
        return not (is_time or _harmless(name, bare_value(value), _is_secret_param))

    return Policy(
        is_secret_name=is_secret_name,
        is_secret_param=is_secret_param,
        patterns=o.get("patterns") is not False,
        released=[name for name in names if _is_credential(_normalize(name))],
    )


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


def _hide_params(text: str, policy: Policy, cover: Cover | None = None) -> str:
    """The text with the value of every parameter that has a secret's name hidden."""
    out: list[str] = []
    start = position = 0
    while True:
        found = _PARAM.search(text, position)
        if found is None:
            break
        position = found.end()
        name = found.group(1)
        if not _is_secret_param(name) or _PARAM_DONE.match(text, position):
            continue
        value = _PARAM_VALUE.match(text, position)
        end = value.end() if value else position
        if not policy.is_secret_param(name, text[position:end]):
            continue
        out += (text[start:position], cover(text[position:end]) if cover else REDACTED)
        # the separator of the next one is not part of the value
        start = position = end
    return "".join((*out, text[start:])) if out else text


# ----- the secrets, before what reads the text as a statement -----

# It stands for a character of a secret: a letter for whoever reads the text, and one that no text has
_FILL = "\ufdd0"
_FILLED = re.compile(f"{_FILL}+")
# what a quote, a bracket, a comma or a space says of the text around it stays
_PIECE = re.compile(rf"""[^{SPACE}\r\n"'`\\$()[\]{{}}<>,;|*%?]+""")
_NUMBER = re.compile(r"[0-9]+(?:\.[0-9]+)?")
# what is between quotes or brackets is all of it the secret's; with none, a word may be the statement's
_CLOSED = re.compile(r"""\\*["'\[{]""")

# `api_key: 8S-4932-…` and `token = 8S-4932-…`: with a space there, the value may be prose or a column
# The name may be between the quotes of a column.
_SPACED = re.compile(rf"""(?<![A-Za-z0-9_-])([A-Za-z0-9_-]+)["`\]]?[{SPACE}]*(?:!=|<>|[:=])[{SPACE}]*""")
_SPACED_VALUE = re.compile(rf"""[^{SPACE}\r\n"'`\\$()[\]{{}}<>,;|*%?:=@&#]+""")
# a number in it that isn't the end of a name (`t1.token`): in a statement, it is hidden
_LOOSE_NUMBER = re.compile(r"\A[0-9]|[^A-Za-z0-9_.][0-9]")
_LETTER = re.compile(r"[A-Za-z]")
# from this size on, a word with letters and digits isn't prose; before a `(`, it is the name of a function
_MIN_SECRET = 16


def _fill(value: str) -> str:
    if _NUMBER.fullmatch(value):
        return value
    is_whole = _CLOSED.match(value) is not None

    def cover(match: re.Match[str]) -> str:
        piece = match.group()
        hides = (is_whole and piece != "redacted") or _DIGIT.search(piece)
        return _FILL * len(piece) if hides else piece

    return _PIECE.sub(cover, value)


def _is_secret_word(value: str, following: str) -> bool:
    return (
        len(value) >= _MIN_SECRET
        and following != "("
        and _DIGIT.search(value) is not None
        and _LETTER.search(value) is not None
    )


def _is_read(value: str, _following: str) -> bool:
    return not _NUMBER.fullmatch(value) and _LOOSE_NUMBER.search(value) is not None


def _hide_spaced(text: str, policy: Policy, is_one: Callable[[str, str], bool], cover: Cover) -> str:
    """The text with the values ``is_one`` accepts, among those of a secret's name and one word, covered."""
    out: list[str] = []
    last = position = 0
    while found := _SPACED.search(text, position):
        # the value may be the next name
        position = found.end()
        value = _SPACED_VALUE.match(text, position)
        if not value or not is_one(value.group(), text[value.end() : value.end() + 1]):
            continue
        if not policy.is_secret_name(found.group(1)):
            continue
        out += (text[last:position], cover(value.group()))
        last = position = value.end()
    return "".join((*out, text[last:])) if out else text


def _may_have_name(text: str) -> bool:
    return ":" in text or "=" in text or "<>" in text


def _fill_secrets(text: str, policy: Policy) -> str:
    """The text with every secret that has a number in it filled, so that nothing sees the number."""
    if not _may_have_name(text):
        return text
    out = _hide_params(hide_objects(text, policy.is_secret_name, _fill), policy, _fill)
    return _hide_spaced(out, policy, _is_read, lambda value: _FILL * len(value))


def around_secrets(text: str, policy: Policy, read: Callable[[str], str], mark: str = REDACTED) -> str:
    """What ``read`` leaves of a text, with each secret in it seen whole. ``read`` hides the values of a statement, and
    takes a number out of the middle of a secret (``token=8S-4932-joRp…``): what is left would no longer be known as
    one. In a span's query the mark is ``?``, and what else the redaction hides comes after."""
    whole = hide_tokens(text)
    if "://" in whole:
        whole = hide_passwords(whole)
    out = read(whole)
    if out == whole:
        return out
    filled = _fill_secrets(whole, policy)
    if filled == whole:
        return out
    hidden = read(filled)
    return _FILLED.sub(mark, _hide_secrets(hidden, policy) if mark == REDACTED else hidden)


def _hide_secrets(text: str, policy: Policy) -> str:
    """The secrets of a text, by the name of the field or of the parameter, and the documents."""
    named = _may_have_name(text)
    out = hide_objects(text, policy.is_secret_name) if named else text
    if policy.patterns and _DIGIT.search(out):
        out = _DIGIT_RUN.sub(_document, out)
    if "=" in out:
        out = _hide_params(out, policy)
    return _hide_spaced(out, policy, _is_secret_word, lambda _: REDACTED) if named else out


def redact_text(value: str, policy: Policy, known: Known = NOTHING_KNOWN) -> str:
    """The text without credentials (``Bearer`` and the JWT, always; the field and the parameter with a secret's name),
    without what a driver wrote in it (the password of an address, the row), and without cards, CPF and CNPJ when
    ``patterns`` is on. Order matters: a document or a number replaced in the middle of a token would break it apart,
    and in ``authorization=Bearer abc`` the field and the parameter only go up to the space."""
    text = value[:MAX_STRING] + "…" if len(value) > MAX_STRING else value
    return _hide_secrets(around_secrets(text, policy, lambda it: hide_driver_text(it, known)), policy)


# what MongoDB says of a document that does not pass the collection's validation: the value it had
_CONSIDERED = frozenset({"failingDocumentId", "consideredValue", "consideredValues"})
_MYSQL_CLASS = re.compile(r"my_?sql|mariadb", re.IGNORECASE)
_MYSQL_CODE = re.compile(r"ER_[A-Z]")
# how a stack names the file of a driver
_MYSQL_FILE = re.compile(r"[\\/](?:mysql2?|mariadb|pymysql|MySQLdb|aiomysql|asyncmy)[\\/]")


def _is_empty(value: object) -> bool:
    return value is None or isinstance(value, bool) or (isinstance(value, (list, tuple, set, frozenset)) and not value)


def _is_mysql_error(error: Mapping[str, object]) -> bool:
    """The error of a MySQL or MariaDB driver: its number with its state, its code, or its class."""

    def has(name: str) -> object:
        value = error.get(name)
        return error.get(f"error.{name}") if value is None else value

    code = has("code")
    if isinstance(code, str) and _MYSQL_CODE.match(code):
        return True
    if type(has("errno")) is int and isinstance(has("sqlState"), str):
        return True
    stack = error.get("stack")
    return any(
        isinstance(text, str) and _MYSQL_CLASS.search(text) for text in map(error.get, ("name", "type", "module"))
    ) or (isinstance(stack, str) and _MYSQL_FILE.search(stack) is not None)


def _is_mysql_item(data: object) -> bool:
    """Whether the item is about an error of MySQL or MariaDB. What the app wrote beside it repeats the statement."""

    def is_one(value: object) -> bool:
        return isinstance(value, Mapping) and _is_mysql_error(value)

    if any(is_one(value) for value in (data, *(_dig(data, (name,)) for name in ("error", "err", "extra")))):
        return True
    chain = _dig(data, ("exception", "values"))
    for value in chain[:MAX_ITEMS] if isinstance(chain, list) else ():
        if is_one(value):
            return True
        frames = _dig(value, ("stacktrace", "frames"))
        for frame in frames[-MAX_ITEMS:] if isinstance(frames, list) else ():
            names = (_dig(frame, ("filename",)), _dig(frame, ("module",)))
            if any(isinstance(name, str) and _MYSQL_CLASS.search(name) for name in names):
                return True
    return False


# what disappears instead of becoming text: a function, for example, says nothing in a log
_MISSING: Any = object()


def _first_of(fields: Mapping[str, object], *names: str) -> object:
    return next((fields[name] for name in names if fields.get(name) is not None), None)


class _Cleaner:
    """One pass over the value, tracking the objects open along the way, to find cycles."""

    def __init__(self, policy: Policy) -> None:
        self._policy = policy
        self._open: set[int] = set()

    def clean(self, v: object, depth: int, known: Known) -> Any:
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
                return self._text(str(v), known)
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
            return self._object(v, depth, known)
        except Exception:
            return "[unreadable]"
        finally:
            self._open.discard(id(v))

    def fields(self, log: Mapping[Any, Any], known: Known) -> dict[str, Any]:
        """The fields of a log, which already comes within the limit."""
        return self._pairs(log.items(), 0, known)

    def _name(self, name: str) -> str:
        """The name is the app's text as much as the value is. A plain word has nothing to look for."""
        return name if name.isidentifier() and name.isalpha() and len(name) <= _SHORT_NAME else self._text(name)

    def _text(self, value: str, known: Known = NOTHING_KNOWN) -> str:
        return redact_text(value, self._policy, known)

    def _object(self, v: object, depth: int, known: Known) -> Any:
        if isinstance(v, (bytes, bytearray, memoryview)):
            return f"[{len(v)} bytes]"
        if isinstance(v, _dt.datetime):
            if v.tzinfo is None:
                return v.isoformat()
            return v.astimezone(_dt.timezone.utc).isoformat().replace("+00:00", "Z")
        if isinstance(v, (_dt.date, _dt.time)):
            return v.isoformat()
        if isinstance(v, enum.Enum):
            return self.clean(v.value, depth, known)
        if isinstance(v, BaseException):
            return self._pairs(plain_error(v).items(), depth, known)
        if isinstance(v, (list, tuple, set, frozenset)):
            # copied before redacting: redaction takes time, and another thread of the app may change the collection
            items = list(itertools.islice(v, MAX_ITEMS))
            # a namedtuple also goes as a list, and the name of each position decides just like a field's
            names = getattr(v, "_fields", ()) if isinstance(v, tuple) else ()
            for i, name in enumerate(names[: len(items)]):
                if self._policy.is_secret_name(name, items[i]):
                    items[i] = REDACTED
            cleaned = [self.clean(item, depth + 1, known) for item in items]
            return [None if item is _MISSING else item for item in cleaned]
        if isinstance(v, Mapping):
            return self._pairs(list(itertools.islice(v.items(), MAX_KEYS)), depth, known)
        if dataclasses.is_dataclass(v):
            pairs = [(f.name, getattr(v, f.name)) for f in dataclasses.fields(v)[:MAX_KEYS]]
            return self._pairs(pairs, depth, known)
        return self._text(safe_str(v), known)

    def _pairs(self, pairs: Iterable[tuple[object, object]], depth: int, known: Known) -> dict[str, Any]:
        named = [(name if isinstance(name, str) else safe_str(name), value) for name, value in pairs]
        fields = dict(named)
        inside = known._replace(mysql=True) if not known.mysql and _is_mysql_error(fields) else known
        query = known.query or has_query(fields)
        # Laravel's log has the query as its message, and the parameters as fields
        listed = depth == 0 and waits_for_parameters(_first_of(fields, "message", "msg"))
        its = inside._replace(query=True, gorm=inside.gorm or is_gorm(fields)) if query else inside
        # a database's sentence in it is read before the piece takes the number that tells which database it is
        aside = inside._replace(query=False)

        def read_piece(text: str) -> str:
            return hide_piece(hide_driver_text(text, aside))

        command = "" if known.command else None
        command = command_of(fields) or command
        out: dict[str, Any] = {}
        for key, value in named:
            if command is not None and is_document_field(key) and not _is_empty(value):
                value = hide_document_field(value, command)
            if (
                key in _CONSIDERED
                or ((query or listed) and is_bind(key) and not _is_empty(value))
                or (listed and is_listed(key, value) and not _is_empty(value))
                or self._policy.is_secret_name(key, value)
            ):
                clean: Any = REDACTED
            elif query and is_query_field(key):
                # only the query's own fields are read as one, and in an ORM's logger the message too
                clean = self.clean(value, depth + 1, its)
            elif query and key == "where" and isinstance(value, str):
                clean = self.clean(around_secrets(value, self._policy, read_piece), depth + 1, inside)
            else:
                clean = self.clean(value, depth + 1, inside)
            if clean is not _MISSING:
                out[self._name(key)] = clean
        return out


def redact(value: object, policy: Policy, known: Known = NOTHING_KNOWN) -> Any:
    """A copy of the value that can become JSON, already without what cannot leave. Never raises: what cannot
    be read (a ``__str__`` that raises, a cycle, an odd type) becomes text or disappears. ``known`` is what the item
    says of its texts: that the logger is an ORM's, or that the database is MySQL."""
    clean = _Cleaner(policy).clean(value, 0, known)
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
    return error_text(value)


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


def _known_of(kind: object, data: object) -> Known:
    """What the item says of its texts. An app's object that raises when read says nothing."""
    try:
        known = known_of(_dig(data, ("logger",))) if kind == "log" else NOTHING_KNOWN
        return known._replace(mysql=True) if _is_mysql_item(data) else known
    except Exception:
        return NOTHING_KNOWN


def redact_item(kind: object, data: object, policy: Policy) -> Any:
    """The data of an item (``kind``: "log", "error", "event"…) redacted, with the SDK's ids untouched."""
    known = _known_of(kind, data)
    if kind == "log" and isinstance(data, Mapping) and len(data) > MAX_KEYS:
        clean: Any = _Cleaner(policy).fields(_within_ceiling(data), known)
    else:
        clean = redact(data, policy, known)
    for path, shape in _IDS.get(kind, ()) if isinstance(kind, str) else ():
        value = _dig(data, path)
        if not (isinstance(value, str) and shape.fullmatch(value)):
            continue
        parent = clean if len(path) == 1 else _dig(clean, path[:-1])
        if isinstance(parent, dict) and path[-1] in parent:
            parent[path[-1]] = value
    return clean
