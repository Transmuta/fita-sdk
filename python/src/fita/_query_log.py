"""The queries an ORM logs, without the values in them (``contract/driver_text.json``, ``query_logs``): the query stays,
and its parameters, written after it, go, with the values the app wrote by hand.

What says that a text is one of them is its shape: what the ORM writes before the query, or a whole statement at the
beginning of the text or of a line. ``User Load balancer (2ms)`` and ``args=(1, 2)`` are the app's own words.
"""

from __future__ import annotations

import re
from collections.abc import Callable, Mapping
from typing import NamedTuple

from ._command_log import LOGGER as COMMANDS
from ._objects import REDACTED, end_of_nested, end_of_quoted
from ._statement import (
    A_SPACE,
    ALIAS,
    ASSIGNMENT,
    DELETE,
    DO,
    FIRST_WORD,
    GAP,
    MAYBE,
    PLACEHOLDER,
    REPLACE,
    SAID,
    SPACES,
    TABLE,
    UPDATE,
    Seeker,
    Statements,
    Values,
    find,
    last_in,
)

# the colours of a terminal, also written out: Rails, GORM and TypeORM put them in the middle of the query
_COLOR = re.compile(r"(?:\x1b|\\u001b|\\x1b|\\e|\\033)\[[0-9;]{0,20}m", re.IGNORECASE)
_HAS_COLOR = re.compile(r"\[[0-9;]{0,20}m")

# What comes before a query, and nothing else
_CERTAIN = (
    # Ecto: `QUERY OK source="users" db=0.5ms idle=12.3ms`, and the query in the next line
    r"QUERY (?:OK|ERROR)(?=[^\n]{0,300} db=[0-9])[^\n]{0,500}?"
    rf"(?:\n|\\n| (?=(?i:select|insert|update|delete|with){A_SPACE}))",
    # GORM
    r"\[[0-9]{1,9}(?:\.[0-9]{1,9})?ms\] \[rows:-?[0-9]{0,18}\] ",
    # Prisma, and TypeORM's debug
    r"prisma:query ",
    r"typeorm:query:(?:log|error|slow) ",
    # EF Core
    rf"CommandTimeout='[0-9]{{1,9}}'\]{A_SPACE}{{0,4}}",
    # knex's debug
    rf"""__knexQueryUid\\?["']?: ?\\?["'][\w-]{{1,50}}\\?["'],{A_SPACE}{{0,20}}\\?["']?sql\\?["']?: ?\\?["'`]""",
)
# Sequelize, which writes the parameters after the query with nothing around them: `…; "ana", 41`
_SEQUELIZE = r"Execut(?:ing|ed) \((?:default|[0-9a-f-]{36})\): "
# SQLite did not understand the statement, which comes in the next line, or in GRDB's error between backticks
_SQLITE = r'": syntax error(?:\n|\\n)|\bwhile executing `'
# Django: `(0.001) SELECT …; args=('ana',); alias=default`
_DJANGO = r"\([0-9]{1,9}\.[0-9]{3}\) "
# What an app may write too: only before a statement
_MAYBE_QUERY = (
    # Rails: `User Load (0.5ms)  SELECT …`
    rf"\([0-9]{{1,9}}(?:\.[0-9]{{1,9}})?ms\){A_SPACE}{{1,4}}",
    # TypeORM and Drizzle
    r"\b[Qq]uery(?: failed| is slow)?: ",
    # SQLite, with the statement in the next line
    r"\bno such (?:function|table|column|module): [^\n\\]{1,300}(?:\n|\\n)",
    # Hibernate
    r"Hibernate: ",
    r"\[Hibernate\] ",
    r"\bSlow query took [0-9]{1,18} milliseconds \[",
    # Hibernate 5
    r"\bSlowQuery: [0-9]{1,18} milliseconds\. SQL: '",
)
# Any of them, in groups: what is certain, Sequelize, SQLite and Django
_LEAD = re.compile(f"({'|'.join(_CERTAIN)})|({_SEQUELIZE})|({_SQLITE})|({_DJANGO})|{'|'.join(_MAYBE_QUERY)}", re.ASCII)
# a text with none of these has nothing for the expression above
_LEAD_SIGNS = (
    *("QUERY ", "[rows:", ":query", "CommandTimeout='", "__knexQueryUid", "Execut", "uery", "Hibernate"),
    *("syntax error", "while executing `", "no such "),
)
_TIMED = re.compile(r"\([0-9]{1,9}(?:\.[0-9]{1,9})?(?:ms)?\)")
# Any of the words a query starts with, for a log that is known to be of one
_VERB = re.compile(
    rf"{A_SPACE}*(?:select|insert|replace|merge|update|delete|with|call|do|create|alter|drop|set|show|explain|pragma|"
    r"truncate|values|exec|execute|begin)\b",
    re.IGNORECASE | re.ASCII,
)
_BLANKS = re.compile(f"{A_SPACE}{{0,20}}")

_WRITTEN_WORD = re.compile(rf"{A_SPACE}{{0,20}}([a-z]{{5,7}}){A_SPACE}", re.IGNORECASE | re.ASCII)
_MISSPELT = ("select", "insert", "update", "delete")
# One letter away from them too, and words of an app: `elect`, `invert 5 images`, `updated 5 users`
_WORDS = re.compile(r"(?:elect|invert|inset|(?:select|insert|update|delete)[sdr])\Z")

# Where the query was called from, in the next line: `↳ app/models/user.rb:12`. And the stack
_CALLER = re.compile(rf"(?:\n|\\n)(?:{A_SPACE}{{0,20}}↳|{A_SPACE}{{1,20}}at )")
# Sequelize's parameters
_AFTER_QUERY = re.compile(r'; (?=\\*"|[0-9{\[-]|(?:null|true|false)\b)', re.ASCII)
# Django's
_ARGS = re.compile(r"; args=(?=[\[({])")
# The database's name, which ends the line in the newer ones, and may be written in a value of the older ones
_ALIAS = "; alias="
_ALIAS_END = re.compile(rf"""; alias=[^{SPACES}'"()\[\]{{}},;]+{A_SPACE}*""")
# SQLAlchemy's, in a log of their own: `[generated in 0.00012s] ('ana', 41)`
_ENGINE = re.compile(
    rf"\[(?:generated in|cached since|insertmanyvalues|no key|caching disabled|raw sql|"
    rf"dialect [^{SPACES}]{{1,100}} does not support caching)(?: [^\]\n]{{1,200}})?\] (?=[\[({{])"
)
# The same with the logger's name to say it: an older SQLAlchemy's parameters, and the rows it read
_ROW = re.compile(rf"{A_SPACE}*(?:Row )?(?=[\[({{])")
# Only that, from the start to the end: `[app] (0.001) SELECT …` is not
_IN_ROW = rf"""{A_SPACE}*(?:["'0-9\[({{<-]|\w+\(|None|True|False|nil|null|true|false)(?s:.*)"""
_WHOLE_ROW = re.compile(rf"{A_SPACE}*(?:Row )?(?:\({_IN_ROW}\)|\[{_IN_ROW}\]|\{{{_IN_ROW}\}}){A_SPACE}*\Z", re.ASCII)
_CLOSER = {"[": "]", "(": ")", "{": "}"}

# `left join b on`
_JOINED = rf"(?:(?:left|right|full|inner|outer|cross|natural){GAP}){{0,3}}join{GAP}{TABLE}{ALIAS}{GAP}(?:on|using)\b"
_CONDITION = (
    rf"where{GAP}[^\n]{{0,300}}?"
    rf"(?:[=<>]|\bin{MAYBE}\(|\bi?like\b|\bbetween\b|\bis{GAP}(?:not{GAP})?null\b)"
)
# What follows the table of a `select`, in a statement and not in a sentence ("select a plan from the list")
_AFTER_TABLE = re.compile(
    rf"{GAP}from{GAP}{TABLE}{ALIAS}(?:,{MAYBE}\({MAYBE}values{MAYBE}\(|{GAP}(?:{_CONDITION}|{_JOINED}|"
    rf"(?:order|group){GAP}by\b|(?:limit|offset){GAP}[0-9$?:@%]))",
    re.IGNORECASE | re.ASCII,
)
# The other statements, when nothing else says that the text is one
_WHOLE = re.compile(
    rf"(?:(?:insert(?:{GAP}\w{{1,20}}){{0,3}}|{REPLACE}){GAP}into{GAP}{TABLE}"
    rf"(?:{GAP}as{GAP}[\w\"]{{1,60}})?{MAYBE}(?:\([^()]{{1,2000}}\){MAYBE})?"
    r"(?:values|select|default|overriding|set)\b|"
    rf"{UPDATE}{TABLE}{ALIAS}(?:{GAP}{_JOINED}[^\n]{{1,300}}?)?{GAP}{ASSIGNMENT}|"
    rf"{DELETE}{TABLE}{ALIAS}{GAP}(?:{_CONDITION}|using\b)|"
    rf"merge{GAP}into{GAP}{TABLE}{ALIAS}{GAP}using(?:{MAYBE}\({MAYBE}(?:select|values|with)\b|"
    rf"{GAP}{TABLE}{ALIAS}{GAP}on\b[^\n]{{1,300}}?=)|"
    rf"with{GAP}(?:recursive{GAP})?{TABLE}{MAYBE}(?:\([^()]{{1,1000}}\){MAYBE})?as{MAYBE}"
    rf"(?:(?:not{GAP})?materialized{MAYBE})?\({MAYBE}(?:select|insert|update|delete|values)\b|{DO})",
    re.IGNORECASE | re.ASCII,
)
_FROM = re.compile(f"{GAP}from{GAP}", re.IGNORECASE)
# The first word of a whole statement, with what may be before it: the beginning, a line, or what a logger writes
# (`DEBUG: `, `[db] `)
_WHOLE_WORD = re.compile(rf"(?:\A|\n|\\n|[:\])>|]|\*/){A_SPACE}{{0,4}}({FIRST_WORD.pattern})", re.IGNORECASE | re.ASCII)
# The same, and what a program writes between two errors, or before one that is in a list, an object or brackets
_JOINED_WORD = re.compile(
    rf"""(?:\A|\n|\\n|[:\])>|;,(\["'`]|\*/|{A_SPACE}-|caused by){A_SPACE}{{0,4}}({FIRST_WORD.pattern})""",
    re.IGNORECASE | re.ASCII,
)
# how long what comes before the word is, at most
_BEFORE_WORD = 14
# a library's error, whose statement ends where it says
_REPEATED = ("[SQL: ", "### SQL: ", "Failed query: ")

# ` - ` and what a driver says, and not the rest of a subtraction (`a - b and`)
_BY_DASH = re.compile(
    rf""" - (?![\w."$?:]+{A_SPACE}*(?:\Z|[,)=<>;+*/|-]|(?:and|or|from|as|then|where|order|group|limit)\b))(?=[a-z])""",
    re.IGNORECASE | re.ASCII,
)

# A text that is worth reading has the word of a statement, or of what an ORM writes around one
_MAY_BE = re.compile(
    rf"select|insert|update|delete|replace|merge|(?:with|call|do|create|alter){A_SPACE}|cast\(|\] [\[({{]|\[rows:|"
    r"execut|syntax error|args=|query|hibernate|[0-9]ms\)|\.[0-9]{3}\) ",
    re.IGNORECASE,
)
# The same, with nothing that costs: most texts have none of them
_MAY_BE_WORDS = (
    *("select", "insert", "update", "delete", "replace", "merge", "with", "call", "do", "create", "alter", "cast("),
    *("] ", "[rows:", "execut", "syntax error", "args=", "query", "hibernate", "ms)", ") "),
)


def _may_be(text: str) -> bool:
    low = text.lower()
    for word in _MAY_BE_WORDS:  # a generator would cost twice as much, in every text of the app
        if word in low:
            return _MAY_BE.search(text) is not None
    return False


def _whole_statement(text: str, start: int = 0, word: re.Pattern[str] = _WHOLE_WORD) -> int:
    """The start of a whole statement from ``start`` on, with nothing before it that says so, or the end of the text."""
    table = -1
    at = max(0, start - _BEFORE_WORD)
    while found := word.search(text, at):
        at = found.start(1)
        if at >= start and not text.endswith(_REPEATED, 0, at):
            if _WHOLE.match(text, at):
                return at
            if text[at : at + 6].lower() == "select":
                if table < at:
                    table = find(_FROM, text, at)
                if _AFTER_TABLE.match(text, table):
                    return at
        at += 1
    return len(text)


def _past_comments(text: str, seek: Seeker, at: int) -> int:
    """What comes after the comments at a place: Rails and sqlcommenter write some before the statement."""
    while True:
        blanks = _BLANKS.match(text, at)
        opening = blanks.end() if blanks else at
        if not text.startswith("/*", opening):
            return at
        end = seek("*/", opening + 2)
        if end == len(text):
            return at
        at = end + 2


def _is_near(word: str, other: str) -> bool:
    """Whether ``word`` is the other with one letter missing, added or changed, or with two neighbours swapped."""
    if word == other or abs(len(word) - len(other)) > 1:
        return False
    i = 0
    while i < min(len(word), len(other)) and word[i] == other[i]:
        i += 1
    if len(word) < len(other):
        return word[i:] == other[i + 1 :]
    if len(word) > len(other):
        return word[i + 1 :] == other[i:]
    swapped = word[i : i + 2] == other[i : i + 2][::-1]
    return word[i + 1 :] == other[i + 1 :] or (swapped and word[i + 2 :] == other[i + 2 :])


def _is_misspelt(text: str, at: int) -> bool:
    """``selct 'ana'``: a database repeats it, and an ORM logs it. Only where something else says it is a query."""
    found = _WRITTEN_WORD.match(text, at)
    word = found.group(1).lower() if found else ""
    return bool(word) and not _WORDS.match(word) and any(_is_near(word, other) for other in _MISSPELT)


def _line_end(text: str, at: int) -> int:
    end = text.find("\n", at)
    return end if end >= 0 else len(text)


class Known(NamedTuple):
    """What else is known of a text besides what is written in it."""

    #: the error is MySQL's or MariaDB's: its driver's class, or its number with its state
    mysql: bool = False
    #: the logger is the one of an ORM's queries
    query: bool = False
    #: the logger is the one of PyMongo's commands (``_command_log``)
    command: bool = False
    #: the library of Python the logger is of, when it has a format of its own (``_library``)
    library: str = ""
    #: what GORM logs: the values it writes are between double quotes, where its names are not
    gorm: bool = False


NOTHING_KNOWN = Known()

# The libraries of Python that write a query in a format of their own: more than the contract asks.
#   peewee: `('SELECT … WHERE ("t1"."email" = ?)', ['ana'])`, a tuple that this SDK writes as a list
#   Tortoise: `SELECT … WHERE "email"=$1: ['ana']`
#   databases: `Query: select … where email = ? Args: ('ana',)`
#   aiosqlite: `executing functools.partial(<built-in method execute of …>, 'select … = ?', ('ana',))`
_OWN = {
    "peewee": re.compile(r"[\[(](?=['\"])"),
    "tortoise.db_client": re.compile(r"(?=[\w/(])", re.ASCII),
    "databases": re.compile("Query: "),
    "aiosqlite": re.compile(r"[^\n]{0,20}functools\.partial\(<[^\n]{1,300}?>, (?=['\"])"),
}
_OWN_PARAMETERS = {
    "peewee": re.compile(r"['\"], (?=[\[({])"),
    "tortoise.db_client": re.compile(r": (?=\[)"),
    "databases": re.compile(r" Args: (?=[\[({])"),
    "aiosqlite": re.compile(r"['\"], (?=[\[({])"),
}


def known_of(logger: object) -> Known:
    """What the name of the logger says of a log."""
    if not isinstance(logger, str):
        return NOTHING_KNOWN
    if is_query_logger(logger):
        return Known(query=True)
    if logger == COMMANDS:
        return Known(command=True)
    return Known(library=logger) if logger in _OWN else NOTHING_KNOWN


class _Lead(NamedTuple):
    """Where a log of a query starts: at what the ORM writes before the query, or before its parameters."""

    start: int
    end: int
    #: what comes after the query: Sequelize's parameters, or Django's
    parameters: re.Pattern[str] | None = None
    #: SQLAlchemy's, with the parameters alone
    engine: bool = False
    gorm: bool = False


class _Leads:
    """The leads of one text. One with no query after it, where an app may write it, isn't one."""

    def __init__(self, text: str, query: bool) -> None:
        self._text = text
        self._query = query
        self._starts = Statements(text)
        self._seek = Seeker(text)
        self._last: list[_Lead | None] = [None, None]
        # whether there may be another one further on
        self._more = [
            any(sign in text for sign in _LEAD_SIGNS) or _TIMED.search(text) is not None,
            "] " in text,
        ]

    def _starts_query(self, end: int, sequelize: str | None, sqlite: str | None, django: str | None) -> bool:
        text, seek = self._text, self._seek
        start = _past_comments(text, seek, end)
        if self._starts(start) or _is_misspelt(text, start) or (django and seek(_ALIAS, start) < len(text)):
            return True
        any_word = self._query or sequelize or sqlite or (django and seek("; args=", start) < len(text))
        return bool(any_word) and _VERB.match(text, start) is not None

    def _of_query(self, at: int) -> _Lead | None:
        text = self._text
        while found := _LEAD.search(text, at):
            at = found.end()
            certain, sequelize, sqlite, django = found.groups()
            if text.endswith(_REPEATED, 0, at):
                continue
            if certain or self._starts_query(at, sequelize, sqlite, django):
                after = _AFTER_QUERY if sequelize else _ARGS if django else None
                return _Lead(found.start(), at, after, gorm="[rows:" in found.group())
        return None

    def _of_engine(self, at: int) -> _Lead | None:
        found = _ENGINE.search(self._text, at)
        return _Lead(found.start(), found.end(), engine=True) if found else None

    def __call__(self, at: int) -> _Lead | None:
        """The first one from ``at`` on, which only goes forward."""
        for i, search in enumerate((self._of_query, self._of_engine)):
            last = self._last[i]
            if self._more[i] and (last is None or last.start < at):
                self._last[i] = search(at)
                self._more[i] = self._last[i] is not None
        found = [lead for lead in self._last if lead and lead.start >= at]
        return min(found) if found else None


# Whether a sentence of a driver starts from one place on and before another, where a query would start. That query may
# be in the value the sentence repeats, which whoever fills in a form chooses, so the sentence is read first
IsAfter = Callable[[int, int], bool]
AfterSentence = Callable[[str], IsAfter]


class _Log:
    """One text, and the queries found in it."""

    def __init__(self, text: str, mysql: bool, gorm: bool) -> None:
        self._text = text
        self._gorm = gorm
        self._values = Values(text, mysql)
        self._seek = Seeker(text)
        self.found = False

    def _group(self, opening: int, to: int) -> int:
        """Hides what is in the group that opens at ``opening``, up to the last bracket that closes one before ``to``,
        since a value has them too."""
        self.found = True
        end = last_in(self._text, _CLOSER[self._text[opening]], opening + 1, to)
        self._values.cover(opening + 1, end)
        return end

    def _own(self, library: str) -> None:
        """The log of a library with a format of its own: everything after the query is a parameter."""
        text = self._text
        lead = _OWN[library].match(text)
        if not lead:
            return
        self.found = True
        at = lead.end()
        parameters = _OWN_PARAMETERS[library].search(text, at)
        stop = parameters.start() if parameters else len(text)
        if lead.group() and text[at : at + 1] in ("'", '"'):
            # the query is in a `repr`, whose quotes are not of a value
            stop = parameters.start() if parameters else last_in(text, text[at], at + 1, len(text))
            at += 1
        at = self._values.hide(at, stop, lambda start: max(start, stop), log=True)
        if parameters:
            opening = parameters.end()
            start = max(at, opening + 1)
            self._values.cover(start, last_in(text, _CLOSER[text[opening]], start, len(text)))

    def _query(
        self,
        start: int,
        parameters: re.Pattern[str] | None = None,
        bare: bool = False,
        gorm: bool = False,
        leads: _Leads | None = None,
    ) -> int:
        """Hides the query that starts at ``start``, up to where it was called from, and the ``parameters`` after it.
        What looks like any of them inside a value isn't one. ``bare`` is when nothing before the query says that it is
        one: what comes after it may be what the driver says. With ``leads``, it is before any of them, and ends at the
        next one."""
        self.found = True
        text, seek = self._text, self._seek
        at = start
        while True:
            opens = seek(parameters, at) if parameters else len(text)
            to = min(seek(_CALLER, at), opens)
            if bare:
                to = min(to, seek(_BY_DASH, at), seek(SAID, at))
            if leads and (lead := leads(at)) and lead.start:
                to = min(to, lead.start)
            at = self._values.hide(at, to, log=True, texts=gorm or self._gorm, begin=start)
            if at > to:
                continue
            if to == len(text) or to != opens or parameters is None:
                return to
            found = parameters.match(text, opens)
            opening = found.end() if found else opens
            if parameters is _AFTER_QUERY:
                self._values.cover(opening, len(text))
                return len(text)
            end = _line_end(text, opening)
            alias = text.rfind(_ALIAS, opening + 1, end)
            self._group(opening, alias if alias >= 0 and _ALIAS_END.fullmatch(text, alias, end) else end)
            return end

    def each_statement(self, joined: bool) -> str:
        """Hides every whole statement, each one up to where the driver says something, to the start of a log, or to the
        quote it is between."""
        text, seek = self._text, self._seek
        word = _JOINED_WORD if joined else _WHOLE_WORD
        leads = _Leads(text, False)
        start = _whole_statement(text, 0, word)
        while start < len(text):
            opening = _OPENING_QUOTE.search(text, max(0, start - 12), start)
            mark = opening.group() if opening else ""
            past = end_of_quoted(text, start, mark) if mark else -1
            quote = past - len(mark) if past >= 0 else len(text)
            at = start
            while True:
                lead = leads(at)
                to = min(quote, lead.start if lead else quote, seek(_CALLER, at), seek(_BY_DASH, at), seek(SAID, at))
                if to < at:
                    break
                at = self._values.hide(at, to, log=True, texts=self._gorm, begin=start)
                if at <= to:
                    break
            start = _whole_statement(text, max(to, start + 1), word)
        return self._values.text()

    def hide(self, query: bool, library: str, is_after: IsAfter | None, only_leads: bool = False) -> str:
        text = self._text
        if library in _OWN and not only_leads:
            # besides what any logger's text loses: knowing the library never hides less
            self._own(library)
        leads = _Leads(text, query)
        # what comes first is what the text is: a lead further on may be in a value, which anybody writes
        lead = leads(0)
        first = lead.start if lead else len(text)
        at = 0
        start = _past_comments(text, self._seek, 0) if query else 0
        if only_leads:
            pass
        elif query and first > 0 and (_VERB.match(text, start) or _is_misspelt(text, start)):
            at = self._query(0, leads=leads)
        elif first > 0:
            whole = _whole_statement(text)
            if whole < first and not (is_after and is_after(0, whole)):
                at = self._query(whole, bare=True, leads=leads)
        while lead := leads(at):
            if is_after and is_after(at, lead.start):
                return self._values.text()
            if lead.engine:
                at = self._group(lead.end, _line_end(text, lead.end))
            else:
                at = self._query(lead.end, lead.parameters, gorm=lead.gorm)
        return self._values.text()


def hide_query_log(
    text: str, known: Known, mysql: bool, sentences: AfterSentence | None = None, only_leads: bool = False
) -> str:
    """The log of a query without its values. With ``sentences``, it stops at the first query that comes after one. With
    ``only_leads``, a statement with nothing before it that says it is a log is not read."""
    query, library = known.query, known.library
    if not query and not library and not _may_be(text):
        return text
    plain = _COLOR.sub("", text) if _HAS_COLOR.search(text) else text
    log = _Log(plain, mysql, known.gorm)
    out = log.hide(query, library, sentences(plain) if sentences else None, only_leads)
    return out if log.found or (query and out != plain) else text


# the quote right before a statement, with its backslashes
_OPENING_QUOTE = re.compile(r"""\\*["'`]\Z""")


def hide_each_statement(text: str, mysql: bool, gorm: bool, joined: bool) -> str:
    """The values of every whole statement of the text, and not only of the first one: errors come one inside another,
    and a text may have many logs. ``joined`` says that the text has something of a database's already: only then does a
    `` - `` or a ``; `` start another one, as in an app's own ``job 7 - insert …`` it does not."""
    return _Log(text, mysql, gorm).each_statement(joined) if _may_be(text) else text


def _opening(text: str, whole: bool) -> str | None:
    """The text with what is between the brackets it starts with hidden, when no lead comes before them."""
    # the brackets of what is already hidden open and close nothing
    plain = text.replace(REDACTED, " " * len(REDACTED))
    row = _ROW.match(plain)
    if not row or (whole and not _WHOLE_ROW.match(plain)):
        return None
    lead = _Leads(text, True)(0)
    if lead and (not whole or lead.start <= row.end()):
        return None
    start = row.end() + 1
    return text[:start] + REDACTED + text[last_in(plain, _CLOSER[plain[row.end()]], start, len(text)) :]


def hide_row(text: str) -> str | None:
    """A text that is only a row, or the parameters alone: ``('ana', 41)``. ``None`` when it is not."""
    return _opening(text, whole=True)


def hide_opening(text: str) -> str:
    """What the text of a query's logger has between the brackets it starts with: ``[db] select …``. It goes after
    everything else, or a statement and a driver's sentence that come later would lose what says what they are."""
    out = _opening(text, whole=False)
    return text if out is None else out


# The loggers that only write queries, or where the queries go, by how their name starts
_LOGGERS = (
    "django.db.backends",
    "sqlalchemy.engine",
    "org.hibernate.sql",
    "org.hibernate.sql_slow",
    "org.hibernate.type",
    "org.hibernate.orm.jdbc",
    "microsoft.entityframeworkcore.database.command",
    "activerecord",
    "ecto",
    "gorm",
    "prisma",
    "typeorm",
    "sequelize",
    "knex",
    "drizzle",
    "doctrine",
)


def is_query_logger(name: object) -> bool:
    """Whether this is the name of the logger of an ORM's queries."""
    if not isinstance(name, str):
        return False
    low = name.lower()
    return low.startswith(_LOGGERS) and any(
        low == logger or low.startswith((f"{logger}.", f"{logger}:")) for logger in _LOGGERS
    )


# The fields with a query's parameters. `instance` is the row, in what Sequelize gives its logger
_BINDS = frozenset({"params", "parameters", "binds", "bind", "bindings", "args", "values", "replacements", "instance"})
_QUERIES = frozenset({"sql", "query", "statement", "raw"})


def is_bind(name: str) -> bool:
    return name.lower() in _BINDS


def is_query_field(name: str) -> bool:
    return name.lower() in _QUERIES


def hide_piece(text: str, mysql: bool = False) -> str:
    """The piece of a query alone (``where``, in what Sequelize gives its logger), without its values."""
    values = Values(text, mysql)
    values.hide(0, len(text))
    return values.text()


def has_query(fields: Mapping[str, object]) -> bool:
    """Whether the object has a query, with its parameters beside it: Django's record, knex, TypeORM's error, Laravel.
    Sequelize's second argument has them alone, and is known by its two flags."""
    if isinstance(fields.get("plain"), bool) and isinstance(fields.get("raw"), bool):
        return True
    for name, text in fields.items():
        if isinstance(text, str) and is_query_field(name):
            start = _past_comments(text, Seeker(text), 0)
            if Statements(text)(start) or (is_gorm(fields) and _is_misspelt(text, start)):
                return True
    return False


def is_gorm(fields: Mapping[str, object]) -> bool:
    """What GORM gives a structured logger: ``{"duration": "0.387ms", "rows": 2, "sql": "…"}``."""
    return "rows" in fields and "duration" in fields and isinstance(fields.get("sql"), str)


def waits_for_parameters(message: object) -> bool:
    """Whether the item's message is a query that waits for its parameters: ``select … where "email" = ?``."""
    if not isinstance(message, str) or not PLACEHOLDER.search(message):
        return False
    return Statements(message)(_past_comments(message, Seeker(message), 0))


_NUMBERED = re.compile(r"[0-9]{1,9}")


def is_listed(name: str, value: object) -> bool:
    """The fields with the parameters of the query in the message: numbered, or a list."""
    if _NUMBERED.fullmatch(name):
        return True
    if name.lower() != "context":
        return False
    if isinstance(value, Mapping):
        return all(_NUMBERED.fullmatch(str(key)) for key in value)
    return isinstance(value, (list, tuple))


# a field with a query or with its parameters, in an object turned into text: `"sql":"`, `{ params: [`
_QUERY_FIELD = re.compile(
    rf"""(?:^|[{SPACES},{{(\[])(\\*["'])?(?:({"|".join(sorted(_QUERIES))})|(?:{"|".join(sorted(_BINDS))}))(\\*["'])?"""
    rf"""{A_SPACE}{{0,4}}(?:=>|:){A_SPACE}{{0,20}}(\\*["'`]|[\[{{]|-?[0-9][\w.]*)""",
    re.IGNORECASE | re.ASCII,
)
_HAS_QUERY_FIELD = re.compile("sql|query|statement|raw", re.IGNORECASE)


class _Field(NamedTuple):
    """One of those fields: whether it has the query, and where its value is."""

    query: bool
    start: int
    end: int


def _read_field(text: str, found: re.Match[str], starts: Statements) -> _Field | None:
    opening, query, closing, value = found.groups()
    start = found.end()
    if opening != closing or text.startswith(REDACTED, start - 1):
        return None
    quoted = value[-1] in "\"'`"
    if query and not (quoted and starts(start)):
        return None
    if quoted:
        past = end_of_quoted(text, start, value)
        return _Field(bool(query), start, past - len(value) if past >= 0 else len(text))
    if value in ("[", "{"):
        past = end_of_nested(text, start - 1)
        past = past if past >= 0 else len(text)
        return _Field(False, start, past - 1 if text[past - 1] in "]}" else past)
    return _Field(False, start - len(value), start)


def hide_query_fields(text: str, mysql: bool, sentences: AfterSentence | None = None) -> str:
    """An object with a query, turned into text: ``{"query":"select … = ?","bindings":["ana"],"time":0.5}``. The query
    stays without its values, and the parameters go. With no statement in it, the text is the app's."""
    if ("{" not in text and "[" not in text) or not _HAS_QUERY_FIELD.search(text):
        return text
    # knex's, which has a rule of its own
    if "__knexQueryUid" in text:
        return text
    starts = Statements(text)
    is_after = sentences(text) if sentences else None
    fields: list[_Field] = []
    at = 0
    while found := _QUERY_FIELD.search(text, at):
        at = found.end()
        field = _read_field(text, found, starts)
        if not field:
            continue
        if field.query and is_after and is_after(fields[-1].end if fields else 0, found.start()):
            break
        fields.append(field)
        at = max(at, field.end)
    if not any(field.query for field in fields):
        return text
    out: list[str] = []
    done = 0
    for query, start, end in fields:
        # each one on its own: a quote that never closes would be looked for in the rest of the text, for each of them
        value = text[start:end]
        hidden = hide_piece(value, mysql) if query else REDACTED if value.strip() else value
        out += (text[done:start], hidden)
        done = end
    return "".join((*out, text[done:]))
