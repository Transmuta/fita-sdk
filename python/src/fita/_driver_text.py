"""What a driver writes in a text and never leaves the app (``contract/driver_text.json``): the password in a
connection address (``postgres://shop:password@db/shop``), and the values of the row that a database quotes in the
message of its error (``Key (email)=(…) already exists.``), with the statement a library repeats beside it. The app
repeats that text in its own errors and logs, so ``hide_driver_text`` looks for it in every text, and no option lets it
through. What says where it broke stays: the
user and the host of the address, the constraint, the table and the columns.

``without_row`` takes out more, the whole detail and the statement, from a text known to be a driver's error.

Only searches that go forward, with no expression that can go back: the text comes from outside.
"""

from __future__ import annotations

import re
from collections.abc import Callable, Iterator
from typing import NamedTuple

REDACTED = "[redacted]"
# The spaces, for a character class: the same ones in every language. Python's `\s` doesn't have `\ufeff`, which would
# hide a name from the search, and has `\x85` and `\x1c`, which would end a value too early.
SPACES = r" \t\n\r\f\v\u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000\ufeff"

# The lines Postgres adds to its message, in the languages of the server Fita's customers use
_ADDED = "DETAIL|DETALHE|DETALLE|CONTEXT|CONTEXTO|QUERY|CONSULTA|STATEMENT|COMANDO|SENTENCIA"
_PIECE = "(?:LINE|LINHA|L[IÍ]NEA) [0-9]{1,9}"

# ----- the error of a driver -----

# Those lines, and SQLAlchemy's statement and parameters. A statement written with the values in it has the row too.
_ROW = re.compile(
    rf"\n(?:(?:{_ADDED}|{_PIECE}):.*?(?=\n[A-Z]{{4,}}(?: \d+)?:|\n\[|\n\(Background|\Z)"
    r"|\[(?:SQL|parameters): .*?\](?=\n\[parameters: |\n\(Background|\n[A-Z]{4,}:|\Z))",
    re.DOTALL,
)


def without_row(text: str) -> str:
    """A database error's text without the lines that have the values of the row."""
    return _ROW.sub("", text)


# ----- any text -----

# Where the next value to hide is, from a position on, or `None` at the end
_Next = Callable[[int], "tuple[int, int] | None"]


def _hide(text: str, following: _Next) -> str:
    """The text with what is between each start and end that ``following`` gives hidden."""
    out: list[str] = []
    done = 0
    while span := following(done):
        out += (text[done : span[0]], REDACTED)
        done = span[1]
    return "".join((*out, text[done:])) if out else text


class _Seeker:
    """The search of one text, which only goes forward: a mark already found further on, or that is in no other
    place, isn't looked for again. Without this, a text with the same beginning thousands of times would be read to
    the end each time."""

    def __init__(self, text: str) -> None:
        self._text = text
        self._found: dict[str | re.Pattern[str], int] = {}

    def __call__(self, mark: str | re.Pattern[str], start: int) -> int:
        """Where ``mark`` is from ``start`` on, or the end of the text."""
        at = self._found.get(mark, -1)
        if at < start:
            at = self._text.find(mark, start) if isinstance(mark, str) else _find(mark, self._text, start)
            if at < 0:
                at = len(self._text)
            self._found[mark] = at
        return at


def _find(pattern: re.Pattern[str], text: str, start: int) -> int:
    found = pattern.search(text, start)
    return found.start() if found else len(text)


# what ends an address in a text
_OUTSIDE = re.compile(rf"""[{SPACES}"'`<>]""")
_USER_END = re.compile(rf"""[{SPACES}"'`<>/?#@:]""")
_HOST_END = re.compile(rf"""[{SPACES}"'`<>/?#@]""")
_PORT = re.compile(rf"""[0-9]*(?=\Z|[/?#,;)\]}}{SPACES}"'`<>])""")
# a password with a space in it, which only a wrong address has: up to the `@`, near and on the same line
_WITH_SPACES = re.compile(r"""[^\n"'`<>@]{1,100}(?=@)""")


def _hide_passwords(text: str) -> str:
    """``scheme://user:password@host``: the password, which may have ``/``, ``:`` and ``@`` in it when the app didn't
    encode it."""
    seek = _Seeker(text)
    at = end = 0

    def following(start: int) -> tuple[int, int] | None:
        nonlocal at, end
        at = max(at, start)
        while (found := text.find("://", at)) >= 0:
            at = found + 3
            colon = _find(_USER_END, text, at)
            # `[::1]` is a host, and what comes after a host is its port
            if not text.startswith(":", colon) or text[at] == "[":
                continue
            value = colon + 1
            if _PORT.match(text, value):
                continue
            if end < value:
                end = _find(_OUTSIDE, text, value)
            last = seek("@", value)
            if last >= end:
                if spaced := _WITH_SPACES.match(text, value):
                    at = spaced.end()
                    return value, at
                # no `@` until the end of the address: no other one starts in it with a password
                at = end
                continue
            while text.startswith("@", more := _find(_HOST_END, text, last + 1)):
                last = more
            at = last
            if last > value:
                return value, last
        return None

    return _hide(text, following)


# Where the value that starts at a position ends, or -1 when it isn't one
_End = Callable[[str, int, _Seeker], int]


def _line_end(start: int, seek: _Seeker) -> int:
    """Where the line of ``start`` ends. In a ``repr``, the line break is written as ``\\n``."""
    return min(seek("\n", start), seek("\\n", start))


def _to_last(mark: str) -> _End:
    """The value goes up to the last ``mark`` of its line, or to the end of the text: it may have a line break."""

    def end(text: str, start: int, seek: _Seeker) -> int:
        at = text.rfind(mark, start, _line_end(start, seek))
        return at if at >= 0 else len(text)

    return end


def _up_to(*marks: str) -> _End:
    """The value goes up to the first of ``marks``. Without one, it isn't a value."""

    def end(text: str, start: int, seek: _Seeker) -> int:
        at = min(seek(mark, start) for mark in marks)
        return at if at < len(text) else -1

    return end


# how long what may be a word or a name is, at most
_SHORT = 300


def _unless(kept: re.Pattern[str], end: _End) -> _End:
    """The same as ``end``, unless what is there is no value: a word of SQL, the name of a column."""

    def other(text: str, start: int, seek: _Seeker) -> int:
        to = end(text, start, seek)
        return -1 if to - start <= _SHORT and kept.fullmatch(text, start, to) else to

    return other


# how far the columns of a key go: `Key (email)=(`
_COLUMNS = 1000
_KEY_END = _up_to(") already exists", ") is not present in", ") is still referenced", ") conflicts with")
_LAST_PARENTHESIS = _to_last(")")
_ROW_END = re.compile(r"""\)\.?(?=\Z|[\n"'\\\]])""")
# the quote that closes a piece of the query: the value can have quotes of its own
_NEAR_END = re.compile(rf""""(?=\Z|[{SPACES}\\),.:;'\]}}])""")
_WORD = re.compile(r"""[A-Za-z_]+|[^A-Za-z0-9_'"]+""")
_NAME = re.compile(r"[A-Za-z0-9_.$ -]+")
_NOT_NAME = re.compile(r"[^A-Za-z0-9_.$ -]")
_REPEATED = "' for key"
_LAST_REPEATED = _to_last(_REPEATED)


def _key(text: str, start: int, seek: _Seeker) -> int:
    """In any language of the server: ``Key (email)=(ana@example.com) already exists.``"""
    # only what is near: from the start of the text, each one would read it all again
    before = text[max(0, start - _COLUMNS) : start - 3]
    opening = before.rfind(" (")
    if opening < 0 or "\n" in before[opening:]:
        return -1
    end = _KEY_END(text, start, seek)
    return end if end >= 0 else _LAST_PARENTHESIS(text, start, seek)


def _repeated(text: str, start: int, seek: _Seeker) -> int:
    end = _LAST_REPEATED(text, start, seek)
    return end if end < len(text) else seek(_REPEATED, start)


def _unless_named(text: str, start: int, seek: _Seeker) -> int:
    """The rest of the line, unless what is there, with no quotes around it, is a name and nothing else."""
    if text.startswith(("'", '"', "\\"), start):
        return -1
    to = _line_end(start, seek)
    end = min(seek(_NOT_NAME, start), to)
    named = end == to or (text[end] in "\"'\\)]},;:…" and closes(text, end))
    return -1 if named else to


# how far the value is from the start of a sentence with something in between: `for type integer: "`
_BETWEEN = 300
# the same for Prisma, which writes lines of the app's code there
_CODE = 2000


class _Sentence(NamedTuple):
    """What comes before a value, and where it ends."""

    start: str
    end: _End
    #: after ``start`` comes something and then this: ``for type integer: ``. At most ``within`` characters further on
    then: str = ""
    #: the quote that opens the value, which a ``repr`` may have escaped
    quote: str = ""
    within: int = _BETWEEN


def _last_of_text(text: str, start: int, _seek: _Seeker) -> int:
    at = text.rfind(")", start)
    return at if at >= 0 else len(text)


_LAST_QUOTE = _to_last('"')
_LAST_SINGLE = _to_last("'")
_LAST_BRACE = _to_last("}")


def _to_reason(text: str, start: int, seek: _Seeker) -> int:
    """Up to the last `` (`` of the line, which starts the reason. A ``\\n`` written out is the value's."""
    at = text.rfind(" (", start, seek("\n", start))
    return at if at >= 0 else len(text)


def _missing(what: str) -> _Sentence:
    """``column "…" does not exist``: a name stays, and the value of who mixed up the quotes doesn't."""
    return _Sentence(f"{what} ", _unless(_NAME, _up_to('" does not exist', '\\" does not exist')), quote='"')


# The sentences of the databases, by what all of them have. Most texts have none of that, and cost nothing else
_SENTENCES: tuple[tuple[str, tuple[_Sentence, ...]], ...] = (
    # Postgres
    (
        "(",
        (
            _Sentence(")=(", _key),
            _Sentence("Failing row contains (", lambda text, start, _seek: _find(_ROW_END, text, start)),
        ),
    ),
    (
        '"',
        (
            _Sentence("invalid input syntax for ", _LAST_QUOTE, ": ", '"'),
            _Sentence("invalid input value for ", _LAST_QUOTE, ": ", '"'),
            _Sentence("malformed array literal: ", _LAST_QUOTE, quote='"'),
            _Sentence("malformed record literal: ", _LAST_QUOTE, quote='"'),
            _Sentence("field value out of range: ", _LAST_QUOTE, quote='"'),
            _Sentence("value ", _up_to('" is out of range', '\\" is out of range'), quote='"'),
            _Sentence(
                " at or near ",
                _unless(_WORD, lambda text, start, _seek: _find(_NEAR_END, text, start + 1)),
                quote='"',
            ),
            _missing("column"),
            # SQLite
            _Sentence("near ", _unless(_WORD, _up_to('": syntax error', '\\": syntax error')), quote='"'),
            _Sentence("unrecognized token: ", _LAST_QUOTE, quote='"'),
        ),
    ),
    # MySQL and MariaDB
    (
        "'",
        (
            _Sentence("Duplicate entry ", _repeated, quote="'"),
            _Sentence("Truncated incorrect ", _LAST_SINGLE, " value: ", "'"),
            _Sentence(" value: ", _up_to("' for column", "' for function"), quote="'"),
            _Sentence(" near ", _up_to("' at line "), quote="'"),
        ),
    ),
    # SQL Server
    ("(", (_Sentence("The duplicate key value is (", lambda _text, start, seek: seek(").", start)),)),
    (
        "'",
        (
            _Sentence("varchar value ", _up_to("' to data type"), quote="'"),
            _Sentence("Truncated value: ", _LAST_SINGLE, quote="'"),
        ),
    ),
    # Oracle
    ("(", (_Sentence("row with column values (", _LAST_PARENTHESIS),)),
    # MongoDB
    ("{", (_Sentence("dup key: {", _LAST_BRACE),)),
    # what a library adds: Drizzle's and SQLAlchemy's parameters
    (
        "params: ",
        (
            _Sentence("\nparams: ", lambda text, _start, _seek: len(text)),
            _Sentence("\\nparams: ", lambda text, _start, _seek: len(text)),
        ),
    ),
    ("[", (_Sentence("[parameters: ", _to_last("]")),)),
    # Go, about an address it could not read
    (
        '"',
        (
            _Sentence("invalid port ", _up_to('" after host', '\\" after host'), quote='"'),
            _Sentence("invalid URL escape ", _LAST_QUOTE, quote='"'),
            # Postgres, a value that does not fit its format
            _Sentence("invalid value ", _up_to('" for "', '\\" for \\"'), quote='"'),
        ),
    ),
    # Java's Postgres driver: a value of the wrong type, and the statement with a quote that never closes
    (
        "Bad value for type ",
        (
            _Sentence("Bad value for type ", lambda _text, start, seek: _line_end(start, seek), " : "),
            _Sentence("Bad value for type timestamp/date/time: ", lambda _text, start, seek: _line_end(start, seek)),
        ),
    ),
    (
        " in SQL ",
        (_Sentence(" started at position ", lambda _text, start, seek: seek(". Expected ", start), " in SQL "),),
    ),
    # Laravel writes the values in the statement with no quotes: the whole of it goes
    ("(", (_Sentence(" (Connection: ", _last_of_text, ", SQL: "), _Sentence(" (SQL: ", _last_of_text))),
    (
        '"',
        (
            # more of Postgres
            _missing("role"),
            _missing("database"),
            _missing("relation"),
            _Sentence("invalid value for parameter ", _LAST_QUOTE, ": ", '"'),
            _Sentence(" in tsquery: ", _LAST_QUOTE, quote='"'),
            _Sentence("time zone ", _up_to('" not recognized', '\\" not recognized'), quote='"'),
            # more of SQLite
            _Sentence(
                "no such column: ", _unless(_NAME, _up_to('" - should this be', '\\" - should this be')), quote='"'
            ),
        ),
    ),
    ("no such column: ", (_Sentence("no such column: ", _unless_named),)),
    (
        "'",
        (
            _Sentence("bad JSON path: ", _LAST_SINGLE, quote="'"),
            # more of MySQL
            _Sentence("XPATH syntax error: ", _LAST_SINGLE, quote="'"),
            _Sentence(" can't be set to the value of ", _LAST_SINGLE, quote="'"),
            # as a `repr` writes it: more than the contract asks, and so is the second end of the next one
            _Sentence(" can\\'t be set to the value of ", _LAST_SINGLE, quote="'"),
            _Sentence("Unknown column ", _unless(_NAME, _up_to("' in '", "\\' in \\'")), quote="'"),
            _Sentence("Unknown database ", _unless(_NAME, _LAST_SINGLE), quote="'"),
            # more of MongoDB
            _Sentence("Failed to parse ", _up_to("' in $convert"), " ", "'"),
            _Sentence("Error parsing date string ", _up_to("'; "), quote="'"),
        ),
    ),
    ('"', (_Sentence("unrecognized time zone identifier: ", _LAST_QUOTE, quote='"'),)),
    (
        "{",
        (
            _Sentence(" with non-numeric argument: {", _LAST_BRACE),
            _Sentence(" of non-numeric type. {", _up_to("} has the field ")),
            _Sentence("Cannot create field ", _LAST_BRACE, " in element {"),
        ),
    ),
    ("unknown operator: ", (_Sentence("unknown operator: ", _unless_named),)),
    # an expression starts with it
    ("$", (_Sentence("Unknown expression ", _unless_named),)),
    # Redis, and its client for Python
    (
        "'",
        (
            _Sentence("no such command: ", _LAST_SINGLE, quote="'"),
            _Sentence("unknown command ", _up_to("', with args beginning"), quote="'"),
        ),
    ),
    ("`", (_Sentence("unknown command ", _up_to("`, with args beginning"), quote="`"),)),
    ("'", (_Sentence("with args beginning with: ", _LAST_SINGLE, quote="'"),)),
    ("`", (_Sentence("with args beginning with: ", _to_last("`"), quote="`"),)),
    (
        "'",
        (
            _Sentence("unknown subcommand ", _up_to("'. Try "), quote="'"),
            _Sentence(" for CONFIG SET - ", _LAST_SINGLE, quote="'"),
            _Sentence("Error in ACL SETUSER modifier ", _up_to("': "), quote="'"),
            _Sentence("user_script:", _LAST_SINGLE, " near ", "'"),
        ),
    ),
    ("Command # ", (_Sentence("Command # ", _up_to(") of pipeline caused error"), " ("),)),
    # Prisma: the object of the call, with the values in it, up to the blank line
    (
        "` invocation",
        (
            _Sentence("` invocation", lambda _text, start, seek: seek("\n\n", start), "{\n", within=_CODE),
            _Sentence("` invocation", lambda _text, start, seek: seek("\\n\\n", start), "{\\n", within=_CODE),
        ),
    ),
    # MongoDB repeats the filter of a query it could not plan: more than the contract asks
    (
        "error processing query: ns=",
        (
            _Sentence(
                "error processing query: ns=",
                lambda _text, start, seek: min(seek("\nSort: ", start), seek("\\nSort: ", start)),
                "Tree: ",
            ),
        ),
    ),
    # asyncpg, which refuses a parameter before it goes to the database: more than the contract asks
    ("for query argument $", (_Sentence("for query argument $", _to_reason, ": "),)),
    ("invalid UUID ", (_Sentence("invalid UUID ", _up_to("': ", "\\': "), quote="'"),)),
    ("invalid UUID ", (_Sentence("invalid UUID ", _up_to('": ', '\\": '), quote='"'),)),
)


def _hide_sentence(text: str, sentence: _Sentence) -> str:
    opening, end, then, quote, within = sentence
    seek = _Seeker(text)
    at = 0

    def following(start: int) -> tuple[int, int] | None:
        nonlocal at
        at = max(at, start)
        while (found := text.find(opening, at)) >= 0:
            at = value = found + len(opening)
            if then:
                value = seek(then, at) + len(then)
                if value - at > within:
                    continue
            if quote:
                while text.startswith("\\", value):
                    value += 1
                if not text.startswith(quote, value):
                    continue
                value += 1
            to = end(text, value, seek)
            if to > value:
                return value, to
        return None

    return _hide(text, following)


# with the two spaces only Postgres writes
_LINE = re.compile(rf"(?:\n|\\n)(?:(?:{_ADDED}):  |{_PIECE}: )")
# what may come after one: another of its lines, a library's, or the stack
_AFTER_LINE = re.compile(r"(?:\n|\\n)(?:[A-ZÇÃÉÍ]{4,12}(?: [0-9]{1,9})?: |\[|\(|[ \t]+(?:at |\.\.\. )|Caused by: )")
_HIDDEN_ALREADY = re.compile(r"(?:\)=\(|contains \()\[redacted\]")


def _hide_lines(text: str) -> str:
    seek = _Seeker(text)

    def following(start: int) -> tuple[int, int] | None:
        while found := _LINE.search(text, start):
            start = found.end()
            # the sentence stays when its value is already gone: it says the constraint's columns
            end = min(_line_end(start, seek), start + 2 * _COLUMNS)
            if not text.startswith(REDACTED, start) and not _HIDDEN_ALREADY.search(text, start, end):
                return start, _find(_AFTER_LINE, text, start)
        return None

    return _hide(text, following)


# ----- the statement -----

# a space, or one written out, as in a `repr`
_SPACE = f"[{SPACES}]"
_ANY = rf"(?:{_SPACE}|\\[nrt])"
_GAP = _ANY + "{1,20}"
_MAYBE = _ANY + "{0,20}"
# `"public"."full name"`, users, `shop`.`users`, [users]
_NOT_SPACE = _SPACE.replace("[", "[^", 1)
_TABLE = (
    r'(?:"[^"\n]{1,100}"|`[^`\n]{1,100}`|\[[^\]\n]{1,100}\]|' + _NOT_SPACE.replace("[^", '[^"`(\\[', 1) + "){1,300}"
)
_ALIAS = rf"(?:{_GAP}(?:as{_GAP})?\w{{1,60}})?"

# The beginning of a statement. The first word is not enough: "select a plan" and "update the app" are not one
_STATEMENT = re.compile(
    _MAYBE
    + "(?:"
    + "|".join(
        (
            rf"(?:insert(?:{_GAP}\w{{1,20}}){{0,3}}|replace){_GAP}into{_GAP}{_TABLE}{_MAYBE}"
            r"(?:\(|(?:as|values|select|with|default|set|overriding)\b)",
            rf"merge{_GAP}into{_GAP}{_TABLE}{_ALIAS}{_GAP}using\b",
            rf"delete{_GAP}from{_GAP}{_TABLE}{_ALIAS}{_GAP}(?:where|using|order|limit|returning)\b",
            rf"with{_GAP}(?:recursive{_GAP})?{_TABLE}{_MAYBE}(?:\([^()]{{1,1000}}\){_MAYBE})?as{_MAYBE}"
            rf"(?:(?:not{_GAP})?materialized{_MAYBE})?\(",
            rf"call{_GAP}[\w.]{{1,300}}\(",
            rf"(?:create|alter){_GAP}(?:user|role){_GAP}[^\n]{{1,300}}?(?:password|identified)\b",
            rf"(select)(?={_ANY})",
        )
    )
    + ")",
    re.IGNORECASE | re.ASCII,
)
# An assignment, and the `update` that has one
_ASSIGNMENT = rf"set{_GAP}{_NOT_SPACE.replace('[^', '[^=', 1)}{{1,300}}{_MAYBE}="
_SET = re.compile(_ASSIGNMENT, re.IGNORECASE | re.ASCII)
_UPDATE = re.compile(rf"{_MAYBE}update{_GAP}[^\n]{{1,300}}?{_GAP}{_ASSIGNMENT}", re.IGNORECASE | re.ASCII)
# What a `select` starts with when it reads from no table: a literal, a function or an operation
_SELECTED = re.compile(
    _GAP
    + "(?:"
    + "|".join(
        (
            r"""\\?['"$]""",
            rf"""\({_MAYBE}(?:['"\d(]|select\b)""",
            rf"""\d[\w.]{{0,300}}(?:{_MAYBE}(?:[,)]|::)|{_GAP}(?:as\b|[-+*/%]{_GAP}['"\d]))""",
            rf"[\w.]{{1,300}}(?:{_MAYBE}(?:[,(=<>|]|!=|::)|{_GAP}[+*/%~]{_GAP})",
        )
    )
    + ")",
    re.IGNORECASE | re.ASCII,
)
_FROM = re.compile(rf"""{_ANY}from{_GAP}["`\[(\\A-Za-z_\u0080-\U0010ffff]""", re.IGNORECASE | re.ASCII)
_FIRST_WORD = re.compile(
    rf"(?:insert|replace|merge|update|delete|with|call|create|alter|select)(?={_ANY})", re.IGNORECASE | re.ASCII
)

_LETTER = r"A-Za-z0-9_\u0080-\U0010ffff"
# what a quote is part of the value before: `'O'Brien'`, which nobody escaped
_IN_VALUE = re.compile(f"[{_LETTER}]")
_VALUE_STOP = re.compile(r"['\\]")
# With the exponent and its sign, except in a hexadecimal
_DIGITS = r"(?:0[xX][A-Za-z0-9_.]*|\.?[0-9](?:[A-Za-z0-9_.]*[eE][+-][0-9]+|[A-Za-z0-9_.]*))"
_NUMBER = re.compile(_DIGITS)
_TAG = rf"\$(?:[A-Za-z_\u0080-\U0010ffff][{_LETTER}]*)?\$"
_WORDS = rf"[A-Za-z_$@#\u0080-\U0010ffff][{_LETTER}$@#]*(?:\.[0-9][A-Za-z0-9_]*)?"
# The pieces of a statement: what opens a value, a placeholder, a number, and the words, whose digits stay
_STATEMENT_PIECE = re.compile(rf"""['"\[\]]|\\[nrt]|{_TAG}|[$?:][0-9]+|#?{_DIGITS}|{_WORDS}""")


def is_name(text: str, start: int, end: int) -> bool:
    """Whether what is between double quotes is a name, and not the value of who mixed up the quotes."""
    return end - start <= _SHORT and _NAME.fullmatch(text, start, end) is not None


def closes(text: str, at: int) -> bool:
    """Whether the quote at ``at`` closes the value."""
    return _IN_VALUE.match(text, at + 1) is None


def number_end(text: str, at: int) -> int:
    """The end of the number at ``at`` (``1.5``, ``0xFF``, ``1e-5``), or ``at`` when there is none."""
    found = _NUMBER.match(text, at)
    return found.end() if found else at


class _Statements:
    """Where the statements of one text start."""

    def __init__(self, text: str) -> None:
        self._text = text
        self._table = self._set = -1

    def __call__(self, at: int, before: int | None = None) -> bool:
        """Whether one starts at ``at``. The table of a ``select`` comes ``before`` what follows the statement."""
        found = _STATEMENT.match(self._text, at)
        if not found:
            # with no assignment further on, there is no reason to read what follows each `update`
            if self._set < at:
                self._set = _find(_SET, self._text, at)
            return self._set < len(self._text) and _UPDATE.match(self._text, at) is not None
        if not found.group(1):
            return True
        start = found.end()
        if _SELECTED.match(self._text, start):
            return True
        if self._table < start:
            self._table = _find(_FROM, self._text, start)
        return self._table < (len(self._text) if before is None else before)


def _value_end(text: str, start: int) -> int:
    """The end of a value between single quotes: ``''`` and ``\\'`` are part of it."""
    at = _find(_VALUE_STOP, text, start)
    while at < len(text):
        if text[at] == "\\" or text.startswith("'", at + 1):
            at += 2
        elif closes(text, at):
            return at
        else:
            at += 1
        at = _find(_VALUE_STOP, text, at)
    return len(text)


def _last_bracket(text: str, start: int) -> int:
    """For a quote that never closes: the statement goes up to the last bracket, and what the database said stays."""
    # in a text that was cut, the bracket may be the value's
    if text.endswith("…"):
        return len(text)
    at = text.rfind("]; ", start)
    if at < 0:
        at = text.rfind("]", start)
    hidden = text.startswith(REDACTED, start) and at == start + len(REDACTED) - 1
    return len(text) if at < 0 or hidden else at


class _Values:
    """The text with the values of its statements hidden, one after the other."""

    def __init__(self, text: str) -> None:
        self._text = text
        self._out: list[str] = []
        self._done = 0

    def _cover(self, start: int, end: int) -> None:
        self._out += (self._text[self._done : start], REDACTED)
        self._done = end

    def _quoted(self, opening: int, unclosed: Callable[[int], int]) -> int:
        """Hides the value of the quote at ``opening``, and says what comes after it."""
        text = self._text
        quote = text[opening]
        start = opening + 1
        if quote == "'":
            end = _value_end(text, start)
        else:
            end = text.find('\\"' if text.endswith("\\", 0, opening) else '"', start)
            if end < 0:
                end = len(text)
        if end == len(text):
            # the quote that ends a `repr`, with nothing after it
            if not _IN_VALUE.search(text, start):
                return end
            end = unclosed(start)
        if end > start and (quote == "'" or not is_name(text, start, end)):
            self._cover(start, end)
        if text.startswith('\\"', end):
            end += 1
        return end + 1 if text.startswith(quote, end) else end

    def _tagged(self, opening: int, tag: str, unclosed: Callable[[int], int]) -> int:
        """The same for ``$tag$…$tag$``, with the marks."""
        start = opening + len(tag)
        close = self._text.find(tag, start)
        end = unclosed(start) if close < 0 else close + len(tag)
        self._cover(opening, end)
        return end

    def hide(self, start: int, to: int, unclosed: Callable[[int], int] | None = None, bracket: bool = False) -> int:
        """Hides the values from ``start`` to ``to``, or to the bracket that closes, and says where it stopped.
        ``unclosed`` says where a value that never closes ends."""
        text = self._text
        never = unclosed or (lambda _start: len(text))
        depth = 1
        at = start
        while (found := _STATEMENT_PIECE.search(text, at)) and found.start() < to:
            opening, at = found.span()
            piece = found.group()
            first = piece[0]
            if first in ".0123456789":
                self._cover(opening, at)
            elif first == "[":
                depth += 1
            elif first == "]":
                depth -= 1
                if bracket and depth == 0:
                    return at
            elif first in "'\"":
                at = self._quoted(opening, never)
            elif first == "$" and len(piece) > 1 and piece[-1] == "$":
                at = self._tagged(opening, piece, never)
            elif first == ":":
                # `a[1:3]`, and not the placeholder `:1`
                if opening > start and _IN_VALUE.match(text, opening - 1):
                    at = number_end(text, opening + 1)
                    self._cover(opening + 1, at)
            elif first == "#" and piece[1:2] and piece[1] in ".0123456789":
                self._cover(opening + 1, at)
        return max(to, self._done)

    def text(self) -> str:
        return "".join(self._out) + self._text[self._done :] if self._out else self._text


# What comes before a statement, and what may come after it: SQLAlchemy, Drizzle, MyBatis and Ruby's sqlite3
_WRITTEN: tuple[tuple[str, tuple[str, ...]], ...] = (
    ("[SQL: ", ("]\n", "]\\n")),
    ("Failed query: ", ("\nparams: ", "\\nparams: ")),
    ("### SQL: ", ("\n###", "\\n###")),
    (":\n", ()),
    (":\\n", ()),
)


def _hide_written(text: str, start: str, ends: tuple[str, ...]) -> str:
    """The values in the statement a library wrote in the text, one kind of library at a time."""
    seek = _Seeker(text)
    starts = _Statements(text)
    values = _Values(text)
    found = text.find(start)
    while found >= 0:
        at = found + len(start)
        # after a colon, only when it is a statement, or what SQLite did not understand
        if ends or starts(at) or text.endswith('": syntax error', 0, found):
            at = values.hide(at, min((seek(mark, at) for mark in ends), default=len(text)))
        found = text.find(start, at)
    return values.text()


def _hide_in_brackets(text: str) -> str:
    """Spring's ``SQL […]`` and ``bad SQL grammar […]``, and Hibernate's ``[ERROR: …] [select …]``."""
    starts = _Statements(text)
    values = _Values(text)
    # with the space that comes before each of them: a text full of brackets costs one search
    found = text.find(" [")
    while found >= 0:
        at = found + 2
        opens = (
            text.endswith("SQL grammar", 0, found)
            or (text.endswith("SQL", 0, found) and not text.endswith("executing SQL", 0, found))
            or (text.endswith("]", 0, found) and starts(at))
        )
        if opens:
            at = values.hide(at, len(text), lambda start: _last_bracket(text, start), bracket=True)
        found = text.find(" [", at)
    return values.text()


_DASH = " - "
# the first line of the stack, or another one: what the driver said ends before it
_FRAME = re.compile(rf"(?:\n|\\n){_SPACE}{{1,20}}at ")
# a database that did not understand the statement repeats it from the word that is wrong
_NEAR = re.compile(r"""(?= - )[^\n'"]{2,250} near \\?['"]([A-Za-z_]{0,100})""")
_WRITTEN_BREAK = re.compile(r"\\[nrt]")


def _starts_word(text: str, at: int) -> bool:
    return not (at > 0 and _IN_VALUE.match(text, at - 1)) or (at > 1 and _WRITTEN_BREAK.match(text, at - 2) is not None)


def _wrong_words(text: str, word: str, start: int, end: int) -> Iterator[int]:
    """Where the word the database did not understand is, as a whole word."""
    at = text.find(word, start, end) if word else -1
    while at >= 0:
        after = at + len(word)
        if _starts_word(text, at) and (after >= end or not _IN_VALUE.match(text, after)):
            yield at
        at = text.find(word, at + 1, end)


def _until(dash: int, end: int) -> Callable[[int], int]:
    """Where a value that never closes ends: at the dash, unless it starts after it."""
    return lambda start: dash if start <= dash else end


def _hide_before_dash(text: str) -> str:
    """knex's ``insert into … values ('ana') - duplicate key …``, anywhere in the text."""
    starts = _Statements(text)
    values = _Values(text)
    near = _find(_NEAR, text, 0)
    first = _find(_FIRST_WORD, text, 0)
    at = 0
    while at < len(text):
        end = _find(_FRAME, text, at)
        following = max(end, at) + 1
        dash = text.rfind(_DASH, at, end)
        if dash < 0:
            at = following
            continue
        if near < at:
            near = _find(_NEAR, text, at)
        # with the database's word that it is a statement, its first word is enough, or the wrong one
        sure = near <= dash
        start = dash
        if sure and (wrong := _NEAR.match(text, near)):
            start = next(_wrong_words(text, wrong.group(1), at, near), dash)
        if first < at:
            first = _find(_FIRST_WORD, text, at)
        while first < start:
            if _starts_word(text, first) and (sure or starts(first, dash)):
                start = first
            else:
                first = _find(_FIRST_WORD, text, first + 1)
        at = following
        if start < dash:
            at = max(at, values.hide(start, dash, _until(dash, len(text))))
    return values.text()


def _hide_statements(text: str) -> str:
    """The values the app wrote by hand in the statement that a library repeats in its error."""
    for start, ends in _WRITTEN:
        if start in text:
            text = _hide_written(text, start, ends)
    if _DASH in text:
        text = _hide_before_dash(text)
    return _hide_in_brackets(text) if " [" in text else text


def hide_driver_text(text: str) -> str:
    """The text without the passwords and the values a driver wrote in it."""
    # most field names and many values are one word
    if text.isalnum():
        return text
    out = _hide_statements(_hide_passwords(text) if "://" in text else text)
    # what a sentence hides may be the sign of the next one
    for sentences in [sentences for sign, sentences in _SENTENCES if sign in out]:
        for sentence in sentences:
            if sentence.start in out:
                out = _hide_sentence(out, sentence)
    return _hide_lines(out) if "\n" in out or "\\n" in out else out
