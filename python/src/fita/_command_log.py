"""What MongoDB's own drivers log of each command, with their log at debug (``contract/command_log.json``): the whole
of it in ``command``, and what came back in ``reply``, each a document in JSON. The command and the names of the fields
stay, as in a span's query, and each value becomes ``?``. The driver cuts a long one, and nothing there says where a
value ends: a document that is not whole goes whole.

The names come from MongoDB's specification, which every driver follows. An app also has a ``command`` of its own: what
says that it is this log is ``commandName`` beside a ``requestId`` that is a number, or the name of PyMongo's logger.
"""

from __future__ import annotations

import json
import re
from collections.abc import Mapping
from itertools import compress, product

from ._document import MAX_OUT, mongo_document
from ._edits import Edit
from ._objects import REDACTED, end_of_nested, end_of_quoted
from ._statement import SPACES

LOGGER = "pymongo.command"

_NUMBER = re.compile("-?[0-9]+")


def _no_constant(name: str) -> None:
    raise ValueError(name)


def _hide_document(text: str, command: str = "") -> str | None:
    """The document without its values, or nothing when it is not whole."""
    try:
        # the numbers as they are: only the shape matters, and one with thousands of digits would be refused
        json.loads(text, parse_int=str, parse_float=str, parse_constant=_no_constant)
    except (ValueError, RecursionError):
        return None
    out = mongo_document(text, command)
    # what comes after that size was not read
    return None if len(out) > MAX_OUT else out


def _is_number(value: object) -> bool:
    if isinstance(value, str):
        return _NUMBER.fullmatch(value) is not None
    return (isinstance(value, int) and not isinstance(value, bool)) or (isinstance(value, float) and value.is_integer())


def command_of(fields: Mapping[str, object]) -> str | None:
    """The name of the command whose log has these fields, or nothing when it is another log."""
    command = request = None
    for name, value in fields.items():
        # most names have another size
        if len(name) == 11 and command is None and name.lower() == "commandname":
            command = value
        elif len(name) == 9 and request is None and name.lower() == "requestid":
            request = value
    return command if isinstance(command, str) and _is_number(request) else None


def is_document_field(name: str) -> bool:
    """Whether the field is the one with a document. .NET writes it with a capital."""
    return name.lower() in ("command", "reply")


def hide_document_field(value: object, command: str) -> str:
    """What goes out of that field. The event the app listens to has the document as an object, which goes whole."""
    hidden = _hide_document(value, command) if isinstance(value, str) and len(value) <= MAX_OUT else None
    return REDACTED if hidden is None else hidden


# what is between a name and its value: `command: '{`, `command{`, and `\\\"command\\\":\\\"{`, some levels down
_BETWEEN = r"""[ :=>"'`\\\]]"""
# a number, and not an id that starts with one
_REQUEST = re.compile(
    rf"requestid(?:{_BETWEEN}{{1,40}}-?[0-9]{{1,20}}(?![A-Za-z0-9_-])|-?[0-9])", re.IGNORECASE | re.ASCII
)
# What comes right before a document: `command: '{…`, `"reply":"{\"…`, `command{…`, and `Command reply: {…`
_FIELD = rf"(?:command|reply){_BETWEEN}{{0,40}}"
# .NET, the values alone: `… Command started insert shop {…`, and with how long it took
_NAME = rf"[^{SPACES}{{]{{1,300}}"
_DOTNET = rf"""Command (?:started|succeeded) {_NAME} {_NAME} (?:[0-9.,E+-]{{1,30}} )?\\{{0,20}}["']?"""
# Ruby: `localhost:27017 req:7 conn:1:1 sconn:9 | shop.insert | STARTED | {"insert"=>…`
_RUBY = r" \| STARTED \| "
# The spec's sentence, which is Java's: `Command "insert" started on … The request ID is 7 and … Command: {…`
_IS_SENTENCE = re.compile("The request ?ID is -?[0-9]")
_IS_DOTNET = re.compile(_DOTNET)
_IS_RUBY = re.compile(r"\breq:[0-9]{1,20} [^|\n]{0,300}\|[^|\n]{0,300} \| STARTED \| ", re.ASCII)
# The expression for each group of them, by whether the text has the fields', .NET's and Ruby's
_LEADS = {
    which: re.compile(
        rf"(?:{'|'.join(compress((_FIELD, _DOTNET, _RUBY), which))})(?=\{{)",
        re.IGNORECASE | re.ASCII,
    )
    for which in product((False, True), repeat=3)
    if any(which)
}
# Elixir's driver has a log of its own: `CMD insert "people" [documents: […]] db=0.4ms`
_ELIXIR = re.compile(
    rf"""(?:\A|[{SPACES}"']|\[[0-9]{{1,3}}m)CMD [A-Za-z]{{1,40}} """
    r"""(?:\\{0,20}"[^"\n]{0,300}"|-|[0-9]{1,20}) (?=\[)"""
)
_ELIXIR_END = re.compile(r" db=[0-9][0-9.e+-]*ms")


def command_edits(text: str, logged: bool = False) -> list[Edit]:
    """The documents of the command in the text, without their values. ``logged`` says that it came from PyMongo's
    logger."""
    if "{" not in text:
        return []
    low = text.lower()
    has_command = "command" in low
    if not has_command and not (logged and "reply" in low) and "started" not in low:
        return []
    which = (
        logged or ("commandname" in low and _REQUEST.search(text) is not None) or _IS_SENTENCE.search(text) is not None,
        has_command and _IS_DOTNET.search(text) is not None,
        "STARTED" in text and _IS_RUBY.search(text) is not None,
    )
    return _document_edits(text, _LEADS[which]) if any(which) else []


_MARK = re.compile(r"""\\*["'`]\Z""")


def _document_edits(text: str, lead: re.Pattern[str]) -> list[Edit]:
    edits: list[Edit] = []
    done = 0
    while found := lead.search(text, done):
        at = found.end()
        quoted = _MARK.search(found.group())
        mark = quoted.group() if quoted else ""
        done = end_of_quoted(text, at, mark) - len(mark) if mark else _end_of_document(text, at)
        hidden = _hide_escaped(text[at:done], mark[-1:]) if done > at else None
        if hidden is None:
            # where the values end, nobody knows
            return [*edits, Edit(at - len(mark), len(text), REDACTED)]
        edits.append(Edit(at, done, hidden, whole=True))
    return edits


# `{\"insert\"…`: whatever is around the document, its own quotes have backslashes
_IS_ESCAPED = re.compile(rf"\{{[{SPACES}]*\\")
_BRACKET = re.compile('["{}]')
_TEXT_STOP = re.compile(r'["\\]')


def _end_of_document(text: str, start: int) -> int:
    """Where the document that opens at ``start``, with no quotes around it, ends, or -1 when it does not."""
    if _IS_ESCAPED.match(text, start):
        return end_of_nested(text, start)
    depth = 0
    at = start
    while found := _BRACKET.search(text, at):
        at = found.end()
        if found.group() == "{":
            depth += 1
        elif found.group() == "}":
            depth -= 1
            if depth == 0:
                return at
        else:
            while (stop := _TEXT_STOP.search(text, at)) and stop.group() == "\\":
                at = stop.end() + 1
            if not stop:
                return -1
            at = stop.end()
    return -1


# How many texts there may be one inside the other: a line of JSON in a field of another
_MAX_LEVELS = 4
_ESCAPED = re.compile(r"\\(?:u([0-9a-fA-F]{4})|x([0-9a-fA-F]{2})|(.))", re.DOTALL)
_LETTERS = {"n": "\n", "r": "\r", "t": "\t", "b": "\b", "f": "\f"}
_TO_ESCAPE = re.compile(r"""[\\"'`]""")


def _unescaped(found: re.Match[str]) -> str:
    code = found.group(1) or found.group(2)
    return chr(int(code, 16)) if code else _LETTERS.get(found.group(3), found.group(3))


def _hide_escaped(written: str, quote: str) -> str | None:
    """The document as it is in a text inside another, with the backslashes of each: it goes out the same way."""
    mark = '"' if _IS_ESCAPED.match(written) else quote
    text = written
    for level in range(_MAX_LEVELS + 1):
        hidden = _hide_document(text)
        if hidden is not None:
            for _ in range(level):
                hidden = _TO_ESCAPE.sub(lambda c: f"\\{c.group()}" if c.group() in ("\\", mark) else c.group(), hidden)
            return hidden
        if "\\" not in text:
            return None
        text = _ESCAPED.sub(_unescaped, text)
    return None


def elixir_edits(text: str) -> list[Edit]:
    """The arguments of the command that Elixir's driver logs."""
    lead = _ELIXIR.search(text) if "CMD " in text else None
    if not lead:
        return []
    end = len(text)
    for found in _ELIXIR_END.finditer(text, lead.end()):
        end = found.start()
    return [Edit(lead.end(), end, REDACTED)]
