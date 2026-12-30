"""A statement in a text: what tells one from the words of an app, and the values written in it, which go
(``contract/driver_text.json``, ``statements``). What repeats one is in ``_driver_text``, and what logs one in
``_query_log``.

Only searches that go forward, with no expression that can go back: the text comes from outside.
"""

from __future__ import annotations

import re
from collections.abc import Callable

from ._objects import REDACTED, end_of_quoted

# The spaces, for a character class: the same ones in every language. Python's `\s` doesn't have `\ufeff`, which would
# hide a name from the search, and has `\x1c`, which would end a value too early.
SPACES = r" \t\n\r\f\v\u0085\u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000\ufeff"
# What is not ASCII and may be part of a word: everything but those
WIDE = (
    r"\u0080-\u0084\u0086-\u009f\u00a1-\u167f\u1681-\u1fff\u200b-\u2027\u202a-\u202e\u2030-\u205e\u2060-\u2fff"
    r"\u3001-\ufefe\uff00-\U0010ffff"
)


class Seeker:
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
            at = self._text.find(mark, start) if isinstance(mark, str) else find(mark, self._text, start)
            if at < 0:
                at = len(self._text)
            self._found[mark] = at
        return at


def find(pattern: re.Pattern[str], text: str, start: int) -> int:
    found = pattern.search(text, start)
    return found.start() if found else len(text)


# how long what may be a word or a name is, at most
SHORT = 300
NAME = re.compile(r"[A-Za-z0-9_.$ -]+")

# a space, or one written out, as in a `repr`
A_SPACE = f"[{SPACES}]"
ANY = rf"(?:{A_SPACE}|\\[nrt])"
GAP = ANY + "{1,20}"
MAYBE = ANY + "{0,20}"
# `"public"."full name"`, users, `shop`.`users`, [users]
_NOT_SPACE = A_SPACE.replace("[", "[^", 1)
TABLE = r'(?:"[^"\n]{1,100}"|`[^`\n]{1,100}`|\[[^\]\n]{1,100}\]|' + _NOT_SPACE.replace("[^", '[^"`(\\[', 1) + "){1,300}"
ALIAS = (
    rf"(?:{GAP}(?:as{GAP})?"
    r'(?:\w{1,60}|"[^"\n]{1,60}"|`[^`\n]{1,60}`|\[[^\]\n]{1,60}\]))?'
)
# What MySQL, SQLite and Postgres take between the first word and the table: `update or ignore t`, `delete quick from t`
UPDATE = rf"update{GAP}(?:(?:or{GAP}(?:abort|fail|ignore|replace|rollback)|low_priority|ignore|only){GAP}){{0,2}}"
DELETE = rf"delete(?:{GAP}(?:low_priority|quick|ignore)){{0,3}}{GAP}from{GAP}(?:only{GAP})?"
REPLACE = rf"replace(?:{GAP}(?:low_priority|delayed))?"
_LONGER = re.compile(
    rf"\b(?:merge(?={GAP}into\b)|"
    rf"update(?={GAP}(?:(?:or|low_priority|ignore|only)\b|[^\n]{{1,300}}?\bjoin\b))|"
    rf"delete(?={GAP}(?:low_priority|quick|ignore|from{GAP}only)\b)|"
    rf"replace(?={GAP}(?:low_priority|delayed)\b)|"
    rf"insert(?={GAP}(?:\w{{1,20}}{GAP}){{0,3}}into{GAP}{_NOT_SPACE}{{1,300}}{GAP}as\b))",
    re.IGNORECASE | re.ASCII,
)


def blank_words(text: str) -> str:
    """The text with ``x`` in the place of the first word of a ``merge`` and of the statements with more words than the
    plain ones."""
    return _LONGER.sub(lambda found: "x" * len(found.group()), text)


# MySQL's `do`, which runs a function and gives nothing back
DO = rf"do{GAP}(?:cast|convert|sleep|get_lock|release_lock|json_\w{{1,30}})\("

# The beginning of a statement. The first word is not enough: "select a plan" and "update the app" are not one
_STATEMENT = re.compile(
    MAYBE
    + "(?:"
    + "|".join(
        (
            rf"(?:insert(?:{GAP}\w{{1,20}}){{0,3}}|{REPLACE}){GAP}into{GAP}{TABLE}{MAYBE}"
            r"(?:\(|(?:as|values|select|with|default|set|overriding)\b)",
            rf"merge{GAP}into{GAP}{TABLE}{ALIAS}{GAP}using\b",
            rf"{DELETE}{TABLE}{ALIAS}{GAP}(?:where|using|order|limit|returning)\b",
            rf"with{GAP}(?:recursive{GAP})?{TABLE}{MAYBE}(?:\([^()]{{1,1000}}\){MAYBE})?as{MAYBE}"
            rf"(?:(?:not{GAP})?materialized{MAYBE})?\(",
            DO,
            rf"call{GAP}[\w.]{{1,300}}\(",
            rf"(?:create|alter){GAP}(?:user|role){GAP}[^\n]{{1,300}}?(?:password|identified)\b",
            rf"(select)(?={ANY})",
        )
    )
    + ")",
    re.IGNORECASE | re.ASCII,
)
# An assignment, and the `update` that has one
ASSIGNMENT = rf"set{GAP}{_NOT_SPACE.replace('[^', '[^=', 1)}{{1,300}}{MAYBE}="
_SET = re.compile(ASSIGNMENT, re.IGNORECASE | re.ASCII)
_UPDATE = re.compile(rf"{MAYBE}update{GAP}[^\n]{{1,300}}?{GAP}{ASSIGNMENT}", re.IGNORECASE | re.ASCII)
# What a `select` starts with when it reads from no table: a literal, a function or an operation
_SELECTED = re.compile(
    GAP
    + "(?:"
    + "|".join(
        (
            r"""\\?['"$]""",
            rf"""\({MAYBE}(?:['"\d(]|select\b)""",
            rf"""\d[\w.]{{0,300}}(?:{MAYBE}(?:[,)]|::)|{GAP}(?:as\b|[-+*/%]{GAP}['"\d]))""",
            rf"[\w.]{{1,300}}(?:{MAYBE}(?:[,(=<>|]|!=|::)|{GAP}[+*/%~]{GAP})",
        )
    )
    + ")",
    re.IGNORECASE | re.ASCII,
)
_FROM = re.compile(rf"""{ANY}from{GAP}["`\[(\\A-Za-z_{WIDE}]""", re.IGNORECASE | re.ASCII)
FIRST_WORD = re.compile(
    rf"(?:insert|replace|merge|update|delete|with|do|call|create|alter|select)(?={ANY})", re.IGNORECASE | re.ASCII
)

LETTER = f"A-Za-z0-9_{WIDE}"
# what a quote is part of the value before: `'O'Brien'`, which nobody escaped
IN_VALUE = re.compile(f"[{LETTER}]")
_VALUE_STOP = {"'": re.compile(r"['\\]"), '"': re.compile(r'["\\]')}
# With the exponent and its sign, except in a hexadecimal
_DIGITS = r"(?:0[xX][A-Za-z0-9_.]*|\.?[0-9](?:[A-Za-z0-9_.]*[eE][+-][0-9]+|[A-Za-z0-9_.]*))"
_NUMBER = re.compile(_DIGITS)
TAG = rf"\$(?:[A-Za-z_{WIDE}][{LETTER}]*)?\$"
_WORDS = rf"[A-Za-z_$@#{WIDE}][{LETTER}$@#]*(?:\.[0-9][A-Za-z0-9_]*)?"
# The pieces of a statement: what opens a value, a placeholder, a number, and the words, whose digits stay
_STATEMENT_PIECE = re.compile(rf"""['"\[\]{{]|\\[nrt]|{TAG}|[$?:][0-9]+|#?{_DIGITS}|{_WORDS}""")


def is_name(text: str, start: int, end: int) -> bool:
    """Whether what is between double quotes is a name, and not the value of who mixed up the quotes."""
    return end - start <= SHORT and NAME.fullmatch(text, start, end) is not None


def closes(text: str, at: int) -> bool:
    """Whether the quote at ``at`` closes the value."""
    return IN_VALUE.match(text, at + 1) is None


def number_end(text: str, at: int) -> int:
    """The end of the number at ``at`` (``1.5``, ``0xFF``, ``1e-5``), or ``at`` when there is none."""
    found = _NUMBER.match(text, at)
    return found.end() if found else at


class Statements:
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
                self._set = find(_SET, self._text, at)
            return self._set < len(self._text) and _UPDATE.match(self._text, at) is not None
        if not found.group(1):
            return True
        start = found.end()
        if _SELECTED.match(self._text, start):
            return True
        if self._table < start:
            self._table = find(_FROM, self._text, start)
        return self._table < (len(self._text) if before is None else before)


# What Go puts between the statement and the error: `insert …: Error 1062 (23000): Duplicate entry …`
SAID = re.compile(
    r": (?=Error [0-9]{4}(?: \([A-Za-z0-9_]{5}\))?: |ERROR: |ERROR [0-9]{4} |pq: |SQLSTATE\[|SQL logic error|near \"|"
    r"no such (?:table|column): |(?:UNIQUE|NOT NULL|CHECK|FOREIGN KEY) constraint failed)"
)
# The list or the object with the parameters: ` [["email", "ana"]]`, ` ["ana", 7]`, ` {"bindings": […]}`. A name of SQL
# Server is between brackets too, and starts with a letter: `from [users]`
_PARAMETERS = re.compile(
    rf"""{A_SPACE}(?:\[(?={A_SPACE}{{0,20}}(?:\\?["'`]|[0-9\[{{(<~%#-]|(?:nil|null|none|true|false)\b))"""
    rf"""|\{{(?={A_SPACE}{{0,20}}\\?["']))""",
    re.IGNORECASE | re.ASCII,
)
# What a mobile app writes before the list, whose values may have no quotes: `… = ? args: [ana, 41]`
_LABEL = re.compile(
    rf"[^\w](?:args|bindArgs|arguments|params|parameters|bindings){A_SPACE}{{0,2}}(?::|=>?)?{A_SPACE}{{0,2}}\Z",
    re.IGNORECASE | re.ASCII,
)
# The mark of a parameter: `?`, `$1`, `%s`, `%(name)s`, `:name`, `@name`
PLACEHOLDER = re.compile(rf"\?|\$[0-9]|%s|%\(\w|[{SPACES}(=,]:[a-z]|@\w", re.IGNORECASE | re.ASCII)
_IS_SPACE = re.compile(A_SPACE)
_TOOK = re.compile(rf"[0-9]+(?:\.[0-9]+)?(?:ms|[uµμn]?s)(?![{LETTER}])")

_TABLE_AT = re.compile(rf"\b(?:from|into|update|join|table){GAP}", re.IGNORECASE | re.ASCII)

# a table between backticks may have those words before it, and none is a name between them
_UPDATED = re.compile(rf"{UPDATE}\\?`", re.IGNORECASE | re.ASCII)

_AFTER_ESCAPE = re.compile(rf"(?:^|[^\w$])escape(?:{A_SPACE}|\\[nrt]){{0,20}}\Z", re.IGNORECASE | re.ASCII)


def is_escape_mark(text: str, start: int, quote: str) -> bool:
    """``like '%a%' escape '\\'``, as Django and Tortoise end their searches on SQLite: right after that word, the
    backslash is the whole value, and escapes no quote."""
    return (
        text.startswith("\\" + quote, start)
        and not text.startswith(quote, start + 2)
        and _AFTER_ESCAPE.search(text[max(0, start - 50) : start - 1]) is not None
    )


def last_in(text: str, mark: str, start: int, end: int) -> int:
    """The last ``mark`` between ``start`` and ``end``, or ``end`` when it isn't there."""
    at = text.rfind(mark, start, end)
    return at if at >= 0 else end


def _value_end(text: str, start: int, quote: str) -> int:
    """The end of a value between quotes: ``''`` and ``\\'`` are part of it."""
    if is_escape_mark(text, start, quote):
        return start + 1
    stop = _VALUE_STOP[quote]
    at = find(stop, text, start)
    while at < len(text):
        if text[at] == "\\" or text.startswith(quote, at + 1):
            at += 2
        elif closes(text, at):
            return at
        else:
            at += 1
        at = find(stop, text, at)
    return len(text)


def _before_table(text: str, at: int) -> str:
    """What comes before the name of the table that ``_TABLE_AT`` found at ``at``: a quote, or something else."""
    if _UPDATED.match(text, at):
        return "`"
    found = _TABLE_AT.match(text, at)
    end = found.end() if found else at
    return text[end + 1 : end + 2] if text.startswith("\\", end) else text[end : end + 1]


def has_table_in(text: str, quote: str) -> bool:
    """Whether the name of the query's first table is between ``quote``."""
    at = find(_TABLE_AT, text, 0)
    return at < len(text) and _before_table(text, at) == quote


class Values:
    """The text with the values of its statements hidden. In ``mysql``, what is between double quotes is a text, and
    never a name, and so it is where the table's name is between backticks."""

    def __init__(self, text: str, mysql: bool = False) -> None:
        self._text = text
        self._mysql = mysql
        self._seek = Seeker(text)
        # whether what is between double quotes is a text, in the statement being read
        self._texts = mysql
        self._hidden: list[tuple[int, int]] = []

    def cover(self, start: int, end: int) -> None:
        """Hides everything from ``start`` to ``end``."""
        if end > start:
            self._hidden.append((start, end))

    def _quoted(self, opening: int, unclosed: Callable[[int], int]) -> int:
        """Hides the value of the quote at ``opening``, and says what comes after it."""
        text = self._text
        quote = text[opening]
        start = opening + 1
        literal = quote == "'" or self._texts
        escaped = quote == '"' and text.endswith("\\", 0, opening)
        if not escaped:
            end = _value_end(text, start, quote) if literal else text.find('"', start)
        elif literal:
            # in a JSON, a quote of the value has more backslashes than the one that ends it
            mark = opening
            while text.endswith("\\", 0, mark):
                mark -= 1
            end = end_of_quoted(text, start, text[mark:start])
            end = end - (start - mark) if end >= 0 else end
        else:
            end = text.find('\\"', start)
            while end > start and text[end - 1] == "\\":
                end -= 1
        if end < 0:
            end = len(text)
        if end == len(text):
            # the quote that ends a `repr`, with nothing after it
            if not IN_VALUE.search(text, start):
                return end
            end = unclosed(start)
        if literal or not is_name(text, start, end):
            self.cover(start, end)
        while escaped and text.startswith("\\", end):
            end += 1
        return end + 1 if text.startswith(quote, end) else end

    def _tagged(self, opening: int, tag: str, unclosed: Callable[[int], int]) -> int:
        """The same for ``$tag$…$tag$``, with the marks."""
        start = opening + len(tag)
        close = self._text.find(tag, start)
        end = unclosed(start) if close < 0 else close + len(tag)
        self.cover(opening, end)
        return end

    def _are_parameters(self, opening: int, begin: int) -> bool:
        """Whether the parameters of the statement that starts at ``begin`` open at ``opening``."""
        text = self._text
        if opening > 0 and _PARAMETERS.match(text, opening - 1):
            return True
        return (
            text[opening] == "["
            and _LABEL.search(text[max(begin, opening - 24) : opening]) is not None
            and self._seek(PLACEHOLDER, begin) < opening
        )

    def _parameters(self, opening: int) -> int:
        """Hides the parameters after the bracket at ``opening``, up to what closes the last of them in the line, or in
        the text for a dump in more than one. Past the end of the statement too: what looks like one may be in a
        parameter."""
        text = self._text
        start = opening + 1
        line = len(text)
        if not _IS_SPACE.match(text, start):
            line = text.find("\n", start)
            line = line if line >= 0 else len(text)
        end = last_in(text, "]" if text[opening] == "[" else "}", start, line)
        self.cover(start, end)
        return min(end + 1, len(text))

    def hide(
        self,
        start: int,
        to: int,
        unclosed: Callable[[int], int] | None = None,
        bracket: bool = False,
        log: bool = False,
        texts: bool = False,
        begin: int | None = None,
    ) -> int:
        """Hides the values from ``start`` to ``to``, or to the ``bracket`` that closes, and says where it stopped.
        ``unclosed`` says where a value that never closes ends. A ``log`` has the parameters written after the query,
        and how long it took. With ``texts``, the ORM writes its values between double quotes, unless its names are:
        where the table is between them. ``begin`` is where the statement starts, when ``start`` is further on."""
        text = self._text
        begin = start if begin is None else begin
        if not self._mysql:
            table = self._seek(_TABLE_AT, begin)
            name = _before_table(text, table) if table < to else ""
            self._texts = name == "`" or (texts and name != '"')
        never = unclosed or (lambda _start: len(text))
        depth = 1
        at = start
        while (found := _STATEMENT_PIECE.search(text, at)) and found.start() < to:
            opening, at = found.span()
            piece = found.group()
            first = piece[0]
            if first in ".0123456789":
                if log and (took := _TOOK.match(text, opening)):
                    at = took.end()
                else:
                    self.cover(opening, at)
            elif log and first in "[{" and self._are_parameters(opening, begin):
                at = self._parameters(opening)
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
                if opening > start and IN_VALUE.match(text, opening - 1):
                    at = number_end(text, opening + 1)
                    self.cover(opening + 1, at)
            elif first == "#" and piece[1:2] and piece[1] in ".0123456789":
                self.cover(opening + 1, at)
        return max(to, at)

    def text(self) -> str:
        if not self._hidden:
            return self._text
        out: list[str] = []
        done = 0
        # one rule may hide again what another one hid, or a piece of it, and that never comes back
        for start, end in sorted(self._hidden):
            if start >= done:
                out += (self._text[done:start], REDACTED)
            done = max(done, end)
        return "".join((*out, self._text[done:]))
