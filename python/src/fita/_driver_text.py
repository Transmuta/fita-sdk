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
from functools import partial
from typing import NamedTuple

from ._command_log import command_edits, elixir_edits
from ._edits import blank_hidden, hide_any, keep_both
from ._objects import REDACTED, end_of_value
from ._query_log import (
    NOTHING_KNOWN,
    AfterSentence,
    IsAfter,
    Known,
    hide_each_statement,
    hide_opening,
    hide_query_fields,
    hide_query_log,
    hide_row,
)
from ._statement import (
    A_SPACE,
    FIRST_WORD,
    IN_VALUE,
    NAME,
    SAID,
    SHORT,
    SPACES,
    Seeker,
    Statements,
    Values,
    blank_words,
    closes,
    find,
)

# The lines Postgres adds to its message, in the languages of the server Fita's customers use
_ADDED = "DETAIL|DETALHE|DETALLE|CONTEXT|CONTEXTO|QUERY|CONSULTA|STATEMENT|COMANDO|SENTENCIA"
_PIECE = r"(?:LINE|LINHA|L[IÍ]NEA) (?:[0-9]{1,9}|\[redacted\])"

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


# what ends an address in a text
_OUTSIDE = re.compile(rf"""[{SPACES}"'`<>]""")
_USER_END = re.compile(rf"""[{SPACES}"'`<>/?#@:]""")
_HOST_END = re.compile(rf"""[{SPACES}"'`<>/?#@]""")
_PORT = re.compile(rf"""[0-9]*(?=\Z|[/?#,;)\]}}{SPACES}"'`<>])""")
# a password with a space in it, which only a wrong address has: up to the `@`, near and on the same line
_WITH_SPACES = re.compile(r"""[^\n"'`<>@]{1,100}(?=@)""")


def hide_passwords(text: str) -> str:
    """``scheme://user:password@host``: the password, which may have ``/``, ``:`` and ``@`` in it when the app didn't
    encode it."""
    seek = Seeker(text)
    at = end = 0

    def following(start: int) -> tuple[int, int] | None:
        nonlocal at, end
        at = max(at, start)
        while (found := text.find("://", at)) >= 0:
            at = found + 3
            colon = find(_USER_END, text, at)
            # `[::1]` is a host, and what comes after a host is its port
            if not text.startswith(":", colon) or text[at] == "[":
                continue
            value = colon + 1
            if _PORT.match(text, value):
                continue
            if end < value:
                end = find(_OUTSIDE, text, value)
            last = seek("@", value)
            if last >= end:
                if spaced := _WITH_SPACES.match(text, value):
                    at = spaced.end()
                    return value, at
                # no `@` until the end of the address: no other one starts in it with a password
                at = end
                continue
            while text.startswith("@", more := find(_HOST_END, text, last + 1)):
                last = more
            at = last
            if last > value:
                return value, last
        return None

    return _hide(text, following)


# Where the value that starts at a position ends, or -1 when it isn't one
_End = Callable[[str, int, Seeker], int]


def _line_end(start: int, seek: Seeker) -> int:
    """Where the line of ``start`` ends. In a ``repr``, the line break is written as ``\\n``."""
    return min(seek("\n", start), seek("\\n", start))


def _to_last(mark: str) -> _End:
    """The value goes up to the last ``mark`` of its line, or to the end of the text: it may have a line break."""

    def end(text: str, start: int, seek: Seeker) -> int:
        at = text.rfind(mark, start, _line_end(start, seek))
        return at if at >= 0 else len(text)

    return end


def _up_to(*marks: str) -> _End:
    """The value goes up to the first of ``marks``. Without one, it isn't a value."""

    def end(text: str, start: int, seek: Seeker) -> int:
        at = min(seek(mark, start) for mark in marks)
        return at if at < len(text) else -1

    return end


def _unless(kept: re.Pattern[str], end: _End) -> _End:
    """The same as ``end``, unless what is there is no value: a word of SQL, the name of a column."""

    def other(text: str, start: int, seek: Seeker) -> int:
        to = end(text, start, seek)
        return -1 if to - start <= SHORT and kept.fullmatch(text, start, to) else to

    return other


# how far the columns of a key go: `Key (email)=(`
_COLUMNS = 1000
_KEY_END = _up_to(") already exists", ") is not present in", ") is still referenced", ") conflicts with")
_LAST_PARENTHESIS = _to_last(")")
_ROW_END = re.compile(r"""\)\.?(?=\Z|[\n"'\\\]])""")
# the quote that closes a piece of the query: the value can have quotes of its own
_NEAR_END = re.compile(rf""""(?=\Z|[{SPACES}\\),.:;'\]}}])""")
_WORD = re.compile(r"""[A-Za-z_]+|[^A-Za-z0-9_'"]+""")
_NOT_NAME = re.compile(r"[^A-Za-z0-9_.$ -]")
_REPEATED = "' for key"
_LAST_REPEATED = _to_last(_REPEATED)


def _key(text: str, start: int, seek: Seeker) -> int:
    """In any language of the server: ``Key (email)=(ana@example.com) already exists.``"""
    # only what is near: from the start of the text, each one would read it all again
    before = text[max(0, start - _COLUMNS) : start - 3]
    opening = before.rfind(" (")
    if opening < 0 or "\n" in before[opening:]:
        return -1
    end = _KEY_END(text, start, seek)
    return end if end >= 0 else _LAST_PARENTHESIS(text, start, seek)


def _repeated(text: str, start: int, seek: Seeker) -> int:
    end = _LAST_REPEATED(text, start, seek)
    return end if end < len(text) else seek(_REPEATED, start)


def _unless_named(text: str, start: int, seek: Seeker) -> int:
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


def _to_last_of_text(mark: str) -> _End:
    """The value goes up to the last ``mark`` of the text."""

    def end(text: str, start: int, _seek: Seeker) -> int:
        at = text.rfind(mark, start)
        return at if at >= 0 else len(text)

    return end


_LAST_PARENTHESIS_OF_TEXT = _to_last_of_text(")")
_LAST_BRACKET = _to_last_of_text("]")
_LAST_QUOTE = _to_last('"')
_LAST_SINGLE = _to_last("'")
_LAST_BRACE = _to_last("}")


def _parameters(text: str, start: int, seek: Seeker) -> int:
    """SQLAlchemy writes them as a ``repr``, whose ``\\n`` is a value's and doesn't end the line."""
    at = text.rfind("]", start, seek("\n", start))
    return at if at >= 0 else len(text)


# Python's words for a text that is not an address
_NO_ADDRESS = " does not appear to be an IPv4 or IPv6 "
_QUOTED = re.compile(r"(?:\A|[^\w])b?(['\"])", re.ASCII)


def _to_reason(text: str, start: int, seek: Seeker) -> int:
    """Up to the last `` (`` of the line, which starts the reason. A ``\\n`` written out is the value's."""
    line = seek("\n", start)
    # the reason that repeats the value
    at = text.rfind(_NO_ADDRESS, start, line)
    if at < 0:
        at = text.rfind(" (", start, line)
    return at if at >= 0 else len(text)


_END_MARK = "], CommandType='"
# EF Core hid the values itself
_NO_VALUES = re.compile(r"(?:@?\w{1,100}='\?'(?: \([^()]{0,100}\))*(?:, )?){1,300}\]", re.ASCII)


def _to_command_type(text: str, start: int, seek: Seeker) -> int:
    """The last end mark of the line, because a value may have one, or the first one further on. With none the text was
    cut, and it goes to the end, unless there is no value: ``@p='?'``."""
    following = seek(_END_MARK, start)
    if following < len(text):
        return max(following, text.rfind(_END_MARK, start, seek("\n", start)))
    return -1 if _NO_VALUES.match(text, start) else len(text)


_FORMATS = (" into binary format for ", " into text format for ")


def _to_format(text: str, start: int, seek: Seeker) -> int:
    """The last `` into text format for `` of the line."""
    end = seek("\n", start)
    if min(seek(mark, start) for mark in _FORMATS) >= end:
        return -1
    return max(text.rfind(mark, start, end) for mark in _FORMATS)


def _to_sort(_text: str, start: int, seek: Seeker) -> int:
    return min(seek("\nSort: ", start), seek("\\nSort: ", start), seek(" planner returned error", start))


def _to_knex_uid(text: str, start: int, seek: Seeker) -> int:
    """The bracket right before what only knex writes next."""
    uid = seek("__knexQueryUid", start)
    # with none between the two, looking back for each one would read the text again
    return text.rfind("]", start, uid) if uid < len(text) and seek("]", start) < uid else -1


def _mixed(text: str, start: int, seek: Seeker) -> int:
    """A piece of the statement with a value in it, in a database that says nothing after the quote."""
    to = seek(_NEAR_END, start)
    return to if seek("'", start) < to else -1


# what Postgres expected to find in a JSON
_EXPECTED = (
    "end of input",
    'array element or "]"',
    '"," or "]"',
    '":"',
    "JSON value",
    "string",
    'string or "}"',
    '"," or "}"',
)


def _missing(what: str) -> _Sentence:
    """``column "…" does not exist``: a name stays, and the value of who mixed up the quotes doesn't."""
    return _Sentence(f"{what} ", _unless(NAME, _up_to('" does not exist', '\\" does not exist')), quote='"')


# The sentences of the databases, by what all of them have. Most texts have none of that, and cost nothing else
_SENTENCES: tuple[tuple[str, tuple[_Sentence, ...]], ...] = (
    # Postgres
    (
        "(",
        (
            _Sentence(")=(", _key),
            _Sentence("Failing row contains (", lambda text, start, _seek: find(_ROW_END, text, start)),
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
                _unless(_WORD, lambda text, start, _seek: find(_NEAR_END, text, start + 1)),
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
    ("[parameters: ", (_Sentence("[parameters: ", _parameters),)),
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
    (
        "(",
        (
            _Sentence(" (Connection: ", _LAST_PARENTHESIS_OF_TEXT, ", SQL: "),
            _Sentence(" (SQL: ", _LAST_PARENTHESIS_OF_TEXT),
        ),
    ),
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
                "no such column: ", _unless(NAME, _up_to('" - should this be', '\\" - should this be')), quote='"'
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
            _Sentence("Unknown column ", _unless(NAME, _up_to("' in '", "\\' in \\'")), quote="'"),
            _Sentence("Unknown database ", _unless(NAME, _LAST_SINGLE), quote="'"),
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
    # a number that does not fit, with the expression around it, in MySQL
    ("'", (_Sentence(" value is out of range in ", _LAST_SINGLE, quote="'"),)),
    # what Postgres says of a JSON, without the label of its line
    (
        '"',
        (
            _Sentence("Token ", _up_to('" is invalid', '\\" is invalid'), quote='"'),
            *(_Sentence(f"Expected {what}, but found ", _LAST_QUOTE, quote='"') for what in _EXPECTED),
        ),
    ),
    ("JSON data, line ", (_Sentence("JSON data, line ", lambda _text, start, seek: _line_end(start, seek), ": "),)),
    # asyncpg, which refuses a parameter before it goes to the database, and cuts it
    ("for query argument $", (_Sentence("invalid input for query argument $", _to_reason, ": "),)),
    # pgx, which writes any value of Go there
    ("unable to encode ", (_Sentence("unable to encode ", _to_format),)),
    ("'", (_Sentence("invalid UUID ", _LAST_SINGLE, quote="'"),)),
    ('"', (_Sentence("invalid UUID ", _LAST_QUOTE, quote='"'), _Sentence("near ", _mixed, quote='"'))),
    # MongoDB, the query it could not run
    ("error processing query: ", (_Sentence("error processing query: ", _to_sort, "Tree: ", within=_CODE),)),
    (
        "[",
        (
            # Hibernate's parameters, and what it read
            _Sentence("binding parameter ", _LAST_BRACKET, "- ["),
            _Sentence("extracted value ", _LAST_BRACKET, "-> ["),
            _Sentence("extracted value ", _LAST_BRACKET, "- ["),
            # EF Core's
            _Sentence("[Parameters=[", _to_command_type),
            # TypeORM's and Drizzle's, when the query is in a text of its own
            _Sentence("-- PARAMETERS: [", _to_last("]")),
            _Sentence("-- params: [", _to_last("]")),
            # knex's
            _Sentence("bindings: [", _to_knex_uid),
            _Sentence('bindings":[', _to_knex_uid),
            _Sentence('bindings\\":[', _to_knex_uid),
        ),
    ),
    # Prisma: the object of the call, with the values in it, up to the blank line
    (
        "` invocation",
        (
            _Sentence("` invocation", lambda _text, start, seek: seek("\n\n", start), "{\n", within=_CODE),
            _Sentence("` invocation", lambda _text, start, seek: seek("\\n\\n", start), "{\\n", within=_CODE),
        ),
    ),
)


def _hide_sentence(text: str, sentence: _Sentence, limit: int) -> str:
    """The values after one sentence, where it starts before ``limit``."""
    opening, end, then, quote, within = sentence
    seek = Seeker(text)
    at = 0

    def following(start: int) -> tuple[int, int] | None:
        nonlocal at
        at = max(at, start)
        while 0 <= (found := text.find(opening, at)) < limit:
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
    seek = Seeker(text)

    def following(start: int) -> tuple[int, int] | None:
        while found := _LINE.search(text, start):
            start = found.end()
            # the sentence stays when its value is already gone: it says the constraint's columns
            end = min(_line_end(start, seek), start + 2 * _COLUMNS)
            if not text.startswith(REDACTED, start) and not _HIDDEN_ALREADY.search(text, start, end):
                return start, find(_AFTER_LINE, text, start)
        return None

    return _hide(text, following)


# what MongoDB puts in `errInfo` when a document does not pass the collection's validation
_CONSIDERED = re.compile(
    rf"""(?:failingDocumentId|consideredValues?)(?:\\*["'])?[{SPACES}]{{0,20}}(?:=>|[:=])[{SPACES}]{{0,20}}"""
)


def _hide_considered(text: str, limit: int) -> str:
    def following(start: int) -> tuple[int, int] | None:
        while (found := _CONSIDERED.search(text, start)) and found.end() <= limit:
            start = found.end()
            end = end_of_value(text, start)
            if end > start:
                return start, end
        return None

    return _hide(text, following)


def _hide_not_address(text: str, rest: int) -> str:
    """Python's ``'ana' does not appear to be an IPv4 or IPv6 interface``, where the value comes before the sentence."""
    at = 0

    def following(start: int) -> tuple[int, int] | None:
        nonlocal at
        while (found := text.find(_NO_ADDRESS, at)) >= 0:
            line = max(start, at, text.rfind("\n", at, found) + 1)
            at = found + len(_NO_ADDRESS)
            # asyncpg's, whose sentence has the value twice
            if text.find("invalid input for query argument $", line, found) >= 0:
                continue
            opening = found
            while opening > line and "0" <= text[opening - 1] <= "9":
                opening -= 1
            if opening < found:
                return opening, found
            # the first quote of the line that opens a value: this one may have others inside
            base = max(0, line - 1)
            for quote in _QUOTED.finditer(text[base:found]):
                opening = base + quote.end()
                if rest > 0 and opening > len(text) - rest:
                    break
                if quote.group(1) == text[found - 1] and opening < found - 1:
                    return opening, found - 1
        return None

    return _hide(text, following)


# ----- the statement a library repeats -----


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


# What comes before a statement, and what may come after it: SQLAlchemy, Drizzle, MyBatis and Ruby's sqlite3
_WRITTEN: tuple[tuple[str, tuple[str, ...]], ...] = (
    ("[SQL: ", ("]\n", "]\\n")),
    ("Failed query: ", ("\nparams: ", "\\nparams: ")),
    ("### SQL: ", ("\n###", "\\n###")),
    (":\n", ()),
    (":\\n", ()),
)


def _hide_written(text: str, start: str, ends: tuple[str, ...], mysql: bool, sentences: AfterSentence | None) -> str:
    """The values in the statement a library wrote in the text, one kind of library at a time."""
    seek = Seeker(text)
    starts = Statements(text)
    values = Values(text, mysql)
    is_after = sentences(text) if sentences else None
    last = 0
    found = text.find(start)
    while found >= 0 and not (is_after and is_after(last, found)):
        at = found + len(start)
        # after a colon, only when it is a statement, or what SQLite did not understand
        if ends or starts(at) or text.endswith('": syntax error', 0, found):
            at = values.hide(at, min((seek(mark, at) for mark in ends), default=len(text)))
        last = at
        found = text.find(start, at)
    return values.text()


def _hide_in_brackets(text: str, mysql: bool, sentences: AfterSentence | None) -> str:
    """Spring's ``SQL […]`` and ``bad SQL grammar […]``, and Hibernate's ``[ERROR: …] [select …]``."""
    starts = Statements(text)
    values = Values(text, mysql)
    is_after = sentences(text) if sentences else None
    last = 0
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
            if is_after and is_after(last, found + 1):
                break
            at = last = values.hide(at, len(text), lambda start: _last_bracket(text, start), bracket=True)
        found = text.find(" [", at)
    return values.text()


_DASH = " - "
# the first line of the stack, or another one: what the driver said ends before it
_FRAME = re.compile(rf"(?:\n|\\n){A_SPACE}{{1,20}}at ")
# a database that did not understand the statement repeats it from the word that is wrong
_NEAR = re.compile(r"""(?= - |: (?:Error [0-9]|ERROR|pq: |near ))[^\n'"]{1,250} near \\?['"]([A-Za-z_]{0,100})""")
_WRITTEN_BREAK = re.compile(r"\\[nrt]")


def _starts_word(text: str, at: int) -> bool:
    return not (at > 0 and IN_VALUE.match(text, at - 1)) or (at > 1 and _WRITTEN_BREAK.match(text, at - 2) is not None)


def _wrong_words(text: str, word: str, start: int, end: int) -> Iterator[int]:
    """Where the word the database did not understand is, as a whole word."""
    at = text.find(word, start, end) if word else -1
    while at >= 0:
        after = at + len(word)
        if _starts_word(text, at) and (after >= end or not IN_VALUE.match(text, after)):
            yield at
        at = text.find(word, at + 1, end)


def _until(stop: int, end: int) -> Callable[[int], int]:
    """Where a value that never closes ends: where the error starts, unless the value starts after it."""
    return lambda start: stop if start <= stop else end


def _hide_before_error(text: str, mysql: bool, sentences: AfterSentence | None = None, to_last: bool = False) -> str:
    """knex's ``insert into … values ('ana') - duplicate key …``, anywhere in the text, and the same with a colon in
    the place of the dash when what comes after it is a database's error."""
    starts = Statements(text)
    values = Values(text, mysql)
    is_after = sentences(text) if sentences else None
    near = find(_NEAR, text, 0)
    said = find(SAID, text, 0)
    first = find(FIRST_WORD, text, 0)
    at = 0
    while at < len(text):
        end = find(_FRAME, text, at)
        following = max(end, at) + 1
        dash = text.rfind(_DASH, at, end)
        colon = -1
        while said < end:
            if said >= at:
                colon = said
            said = find(SAID, text, said + 1)
        last = max(dash, colon)
        if last < 0:
            at = following
            continue
        if near < at:
            near = find(_NEAR, text, at)
        # with the database's word that it is a statement, its first word is enough, or the wrong one
        start = last
        sure = False
        if near <= last and (wrong := _NEAR.match(text, near)):
            start = next(_wrong_words(text, wrong.group(1), at, near), last)
            sure = text.startswith(_DASH, near)
        if first < at:
            first = find(FIRST_WORD, text, at)
        while first < start:
            if _starts_word(text, first) and (sure or starts(first, last)):
                start = first
            else:
                first = find(FIRST_WORD, text, first + 1)
        stop = last if to_last or colon <= start else colon
        if start < stop and is_after and is_after(at, start):
            break
        at = following
        if start < stop:
            at = max(at, values.hide(start, stop, _until(stop, len(text))))
    return values.text()


def _hide_statements(text: str, mysql: bool, sentences: AfterSentence | None = None) -> str:
    """The values the app wrote by hand in the statement that a library repeats in its error."""
    for start, ends in _WRITTEN:
        if start in text:
            text = _hide_written(text, start, ends, mysql, sentences)
    if _DASH in text or (": " in text and SAID.search(text)):
        text = _hide_before_error(text, mysql, sentences)
    return _hide_in_brackets(text, mysql, sentences) if " [" in text else text


# The text says that the database is MySQL or MariaDB, where what is between double quotes is a text
_MYSQL = re.compile(
    r"error in your SQL syntax|my_?sql|mariadb|\berror \d{4} \(\w{5}\)|\bSQLSTATE\[\w{5}\]: [^\n:]{1,100}: [1-9]\d{3} |"
    r"\bSQLSTATE\[42S\d\d\]|\bER_[A-Z]{2,30}_|\bUnknown column '|\bDuplicate entry '",
    re.IGNORECASE | re.ASCII,
)
_NOT_MYSQL = re.compile(r"\[Microsoft\]|\bORA-[0-9]", re.ASCII)
_MYSQL_SIGNS = ("sql", "mariadb", "error ", "er_", "unknown column '", "duplicate entry '")


def _is_mysql(text: str) -> bool:
    # only the double quotes are read another way
    if '"' not in text or _NOT_MYSQL.search(text):
        return False
    low = text.lower()
    return any(sign in low for sign in _MYSQL_SIGNS) and _MYSQL.search(text) is not None


_ONE_WORD = re.compile(r"[A-Za-z0-9_.-]*")


# Where a sentence that repeats a value starts
_STARTS = tuple(
    dict.fromkeys(
        [
            *(sentence.start for _sign, sentences in _SENTENCES for sentence in sentences),
            "failingDocumentId",
            "consideredValue",
        ]
    )
)


def _next_sentence(text: str) -> Callable[[int], int]:
    """Where the next sentence starts, from a place on, which only goes forward."""
    seek = Seeker(text)
    starts = [start for start in _STARTS if start in text]
    # Python's, whose value comes before it: from the start of its line
    address = text.find(_NO_ADDRESS)
    line = text.rfind("\n", 0, address) + 1 if address >= 0 else len(text)
    following = -1

    def find_next(at: int) -> int:
        nonlocal following
        if following < at:
            own = len(text) if line < at else line
            following = min(own, *(seek(start, at) for start in starts)) if starts else own
        return following

    return find_next


class _Sentences:
    """What comes first is what the text is: a query in the value of a sentence isn't one, nor a sentence in the value
    of a query. So a query after a sentence waits for the sentences before it."""

    def __init__(self) -> None:
        #: how much of the text is left from the first of those queries on
        self.rest = 0

    def __call__(self, text: str) -> IsAfter:
        # most texts have no query, and don't need the sentences looked for
        find_next: Callable[[int], int] | None = None

        def is_after(start: int, to: int) -> bool:
            nonlocal find_next
            find_next = find_next or _next_sentence(text)
            if find_next(start) >= to:
                return False
            self.rest = max(self.rest, len(text) - to)
            return True

        return is_after


def _hide_queries(text: str, known: Known, mysql: bool, sentences: AfterSentence | None = None) -> str:
    # the object before anything reads the statement in it as one of a sentence
    out = _hide_statements(hide_query_fields(text, mysql, sentences), mysql, sentences)
    return hide_query_log(out, known, mysql, sentences)


# What the sentences have: one of these marks, or else one of the texts below. Most texts have none of them
_MARK = re.compile(r"""[\n\\"'`(\[{$]""")
_WITH_NO_MARK = (
    *(sign for sign in dict.fromkeys(sign for sign, _sentences in _SENTENCES) if not _MARK.search(sign)),
    *("failingDocumentId", "consideredValue", _NO_ADDRESS),
)


def _may_have_sentence(text: str) -> bool:
    if _MARK.search(text):
        return True
    for sign in _WITH_NO_MARK:  # a generator would cost twice as much, in every text of the app
        if sign in text:
            return True
    return False


def _hide_sentences(text: str, rest: int = 0) -> str:
    """The values in the sentences of the databases: the ones that start before the last ``rest`` characters."""
    if not _may_have_sentence(text):
        return text
    if "failingDocumentId" in text or "consideredValue" in text:
        text = _hide_considered(text, len(text) - rest)
    if _NO_ADDRESS in text:
        text = _hide_not_address(text, rest)
    # what a sentence hides may be the sign of the next one
    for sentences in [sentences for sign, sentences in _SENTENCES if sign in text]:
        for sentence in sentences:
            if sentence.start in text:
                text = _hide_sentence(text, sentence, len(text) - rest)
    return text


def hide_driver_text(text: str, known: Known = NOTHING_KNOWN) -> str:
    """The text without the passwords and the values a driver wrote in it."""
    # most field names and many values are one word
    if text.isalnum() or _ONE_WORD.fullmatch(text):
        return text
    safe = hide_passwords(text) if "://" in text else text

    def without_commands(text: str, elixir: bool) -> str:
        return keep_both(
            text,
            partial(command_edits, logged=known.command),
            lambda rest, command: _hide_the_rest(rest, known, elixir or command),
        )

    return keep_both(safe, elixir_edits, without_commands)


def _hide_the_rest(text: str, known: Known, logged: bool) -> str:
    """What is not the log of a command: the statements, and what a driver says around them. ``logged`` says that the
    text has one of those logs."""
    if not known.query:
        return _hide_known(text, known, logged)
    # a text that is only a row goes first: a value in it could be taken for the start of a query
    row = hide_row(text)
    return hide_opening(_hide_known(text, known, logged)) if row is None else row


def _hide_known(text: str, known: Known, logged: bool) -> str:
    """What comes first is what the text is, and the rules read it in that order. But where a statement ends is not
    always certain: a value may have a quote nobody escaped, or a database's error in it, and a text may be many logs,
    one after the other. So each rule also reads, alone, the text as it came, and what any of the readings hides is
    hidden."""
    in_order = _hide_in_order(text, known)
    # most texts have neither a value nor a statement, and are read once
    if in_order == text and not FIRST_WORD.search(text):
        return text

    joined = logged or in_order != text

    def statements(it: str, mysql: bool) -> Iterator[tuple[str, str]]:
        yield it, in_order if it == text else _hide_in_order(it, known)
        yield it, _hide_statements(it, mysql)
        if _DASH in it or ": " in it:
            yield it, _hide_before_error(it, mysql, to_last=True)
        yield it, hide_each_statement(it, mysql, known.gorm, joined)
        # as though the statements with more words before the table weren't any: what follows them may be read otherwise
        plainer = blank_words(it)
        if plainer != it:
            yield plainer, _hide_in_order(plainer, known)

    def read(it: str) -> Iterator[tuple[str, str]]:
        mysql = known.mysql or _is_mysql(it)
        yield from statements(it, mysql)
        yield it, hide_query_log(it, known, mysql, only_leads=True)
        said = _hide_sentences(it)
        yield it, said
        # a value in a sentence may have `params: [` in it, which takes what is after it, a query with values too
        told = blank_hidden(it, said)
        if told != it:
            yield told, _hide_in_order(told, known)
        # in standard SQL a backslash escapes nothing: the quote after it closes the value
        standard = it.replace("\\'", "x'")
        if standard != it:
            yield from statements(standard, mysql)

    return hide_any(text, read)


def _hide_in_order(text: str, known: Known) -> str:
    if known.query:
        # knowing the logger never hides less: its rules read what is left of the text after all the others
        text = _hide_once(text, known._replace(query=False))
    return _hide_once(text, known)


def _hide_once(out: str, known: Known) -> str:
    mysql = known.mysql or _is_mysql(out)
    first = _Sentences()
    out = _hide_queries(out, known, mysql, first)
    if first.rest:
        out = _hide_queries(_hide_sentences(out, first.rest), known, mysql)
    out = _hide_sentences(out)
    if "\n" in out or "\\n" in out:
        out = _hide_lines(out)
    return out
