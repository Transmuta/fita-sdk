"""A document of MongoDB, or of another database like it, without the values in it: the names of the fields stay, with
the command and its collection. It is how a span's query (``_query_text``) and the log of MongoDB's own drivers
(``_command_log``) are read.
"""

from __future__ import annotations

import re
from collections.abc import Callable

from ._statement import LETTER, SPACES, WIDE, is_name, number_end

# What goes out is at most this size, and what comes after it isn't read (`MAX_STRING`, in `_redact`)
MAX_OUT = 32 * 1024

_WORD = re.compile(rf"[{LETTER}$@#]+")
TEXT_STOP = re.compile(r"""['"\\]""")
_FIELD = re.compile(rf"[{SPACES}]*:")
_PLAIN_DOCUMENT = re.compile(rf"""(?:[A-Za-z_$@#{WIDE}][{LETTER}$@#]*|[^{LETTER}$@#'".-]|[.-](?![0-9]))+""")


def word_end(text: str, at: int) -> int:
    found = _WORD.match(text, at)
    return found.end() if found else at


# A piece of the query: where it ends and, when it isn't to stay, what goes in its place
Piece = tuple[int, "str | None"]
Read = Callable[[str, int], Piece]


def rewrite(text: str, plain: re.Pattern[str], read: Read, value: str = "?") -> str:
    """The text with each piece as ``read`` says, what ``plain`` matches as it is and ``value`` for each number."""
    out: list[str] = []
    done = at = size = 0
    while size + at - done <= MAX_OUT:
        if passed := plain.match(text, at):
            at = passed.end()
        if at >= len(text):
            break
        end, instead = (number_end(text, at), value) if "0" <= text[at] <= "9" else read(text, at)
        if instead is not None:
            out += (text[done:at], instead)
            size += at - done + len(instead)
            done = end
        at = end
    out.append(text[done : done + MAX_OUT + 1])
    return "".join(out)[: MAX_OUT + 1]


def _value(text: str, at: int) -> Piece:
    """A piece of a document: a text, a number or a word."""
    c = text[at]
    if c in "\"'":
        end, field = _text_of(text, at)
        return end, None if field else '"?"'
    start = at + (c == "-")
    if (end := number_end(text, start)) > start:
        return end, '"?"'
    return max(word_end(text, at), at + 1), None


def _text_of(text: str, at: int) -> tuple[int, str]:
    """The end of the text of a document that starts at ``at`` and, when it is the name of a field, that name."""
    end = at + 1
    while (stop := TEXT_STOP.search(text, end)) and stop.group() != text[at]:
        end = stop.end() + (stop.group() == "\\")
    if not stop:
        return len(text), ""
    is_field = _FIELD.match(text, stop.end()) and is_name(text, at + 1, stop.start())
    return stop.end(), text[at + 1 : stop.start()] if is_field else ""


# The commands whose first field has the name of the collection: `{"find":"users"}`
ON_COLLECTION = frozenset(
    """
    aggregate collmod collstats compact count create createindexes delete distinct drop dropindexes find
    findandmodify insert listindexes mapreduce reindex update validate
    """.split()
)
# The commands of MongoDB, and the names its drivers give to an operation
MONGO = ON_COLLECTION.union(
    """
    aborttransaction authenticate buildinfo bulkwrite committransaction connectionstatus countdocuments
    createcollection createindex createuser currentop dbstats deletemany deleteone dropcollection dropdatabase
    dropindex endsessions estimateddocumentcount explain findone findoneanddelete findoneandreplace findoneandupdate
    getmore getparameter hello hostinfo insertmany insertone ismaster killcursors killop listcollections
    listdatabases ping remove renamecollection replaceone runcommand rungetmore saslcontinue saslstart save
    serverstatus startsession updatemany updateone usersinfo watch
    """.split()
)


def is_mongo(word: str) -> bool:
    return word.lower() in MONGO


def document(text: str) -> str:
    return rewrite(text, _PLAIN_DOCUMENT, _value, '"?"')


_FIRST_TEXT = re.compile(rf"""[{SPACES}{{\[]*(?=["'])""")
_COLLECTION = re.compile(rf"""[{SPACES}]*:[{SPACES}]*(["'])""")


def mongo_document(text: str, operation: str) -> str:
    """A command of MongoDB as a document: its first field is the name of the command. ``operation`` is what the span
    says it does, when it says it."""
    found = _FIRST_TEXT.match(text)
    first = found.end() if found else -1

    def read(text: str, at: int) -> Piece:
        if at != first:
            return _value(text, at)
        end, field = _text_of(text, at)
        if not field:
            return end, '"?"'
        if operation and operation != field:
            return end, None
        # a command that isn't one is what somebody sent
        if operation and not is_mongo(field):
            return end, '"?"'
        if field.lower() in ON_COLLECTION and (value := _COLLECTION.match(text, end)):
            close = text.find(value.group(1), value.end())
            if close > value.end() and is_name(text, value.end(), close):
                return close + 1, None
        return end, None

    return rewrite(text, _PLAIN_DOCUMENT, read, '"?"')
