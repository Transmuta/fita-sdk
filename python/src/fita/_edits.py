"""A rule that takes whole pieces out of a text, before the ones that look for a statement and for what a driver says
around it: a piece may have the very words that tell the others what the text is. ``insert … values ('ana', 'command
{') - duplicate key``, read after the cut, is no longer a statement.

So the others read the text twice, as it came and without the pieces, and only what both of them leave stays. It is so
for any rule, and none of them has to know the others.
"""

from __future__ import annotations

import re
from collections.abc import Callable, Iterable
from typing import NamedTuple

from ._objects import REDACTED
from ._tokens import COLOUR

_COLOUR = re.compile(COLOUR, re.IGNORECASE)
_Span = tuple[int, int]


class Edit(NamedTuple):
    """A piece of a text and what goes in its place."""

    start: int
    end: int
    instead: str
    #: It is a document, whole: what starts inside it, as a sentence in one of its values, also ends inside it.
    whole: bool = False


def _spans_of(text: str, hidden: str) -> list[_Span] | None:
    """Which pieces of ``text`` are not in ``hidden``, where each one became the mark, or nothing when it is another
    text."""
    first, *kept = hidden.split(REDACTED)
    if not kept:
        return [] if text == hidden else None
    if not text.startswith(first):
        return None
    *kept, last = kept
    spans = []
    at = len(first)
    for piece in kept:
        found = text.find(piece, at)
        if found < 0:
            return None
        spans.append((at, found))
        at = found + len(piece)
    end = len(text) - len(last)
    if end < at or not text.endswith(last):
        return None
    return [*spans, (at, end)]


def _carried(spans: list[_Span], edits: list[Edit]) -> list[_Span]:
    """Where the pieces of the text are in the one without the edits. What an edit already took out is left out."""
    out: list[_Span] = []
    following = 0
    # how much further on a place after the edits already seen is
    by = 0
    for start, end in spans:
        at = start
        while following < len(edits) and edits[following].start < end:
            edit = edits[following]
            if edit.start > at:
                out.append((at + by, edit.start + by))
            if edit.end > end:
                at = end
                break
            by += len(edit.instead) - (edit.end - edit.start)
            at = end if edit.whole and edit.start <= start < edit.end else max(at, edit.end)
            following += 1
        if end > at:
            out.append((at + by, end + by))
    return out


def _without_colours(text: str) -> str | None:
    """The log of a query goes out without its colours. Only once: what is left of one inside another may be a colour,
    and each round would read the text again. ``None`` when that says nothing new."""
    plain = _COLOUR.sub("", text)
    return None if plain == text or _COLOUR.search(plain) else plain


def _cut(text: str, spans: list[_Span]) -> str:
    """The text with the mark in the place of the spans, one for the ones that touch."""
    out: list[str] = []
    done = 0
    for start, end in sorted(spans, key=lambda span: span[0]):
        if start > done or start == done == 0:
            out += (text[done:start], REDACTED)
        done = max(done, end)
    return "".join((*out, text[done:]))


def blank_hidden(text: str, hidden: str) -> str:
    """The text with an ``x`` in the place of each character that is not in ``hidden``, which is what a rule left of
    it."""
    # a mark that was already in the text is no piece of it
    spans = None if hidden == text else _spans_of(text, hidden)
    out: list[str] = []
    done = 0
    for start, end in spans or ():
        out += (text[done:start], "x" * (end - start))
        done = end
    return "".join((*out, text[done:]))


def hide_any(text: str, read: Callable[[str], Iterable[tuple[str, str]]]) -> str:
    """What any of the readings hides. ``read`` gives, for each one, the text it read and what it left of it: that text
    is the one that came, or one as long as it, where some words are blank."""
    spans: list[_Span] = []
    for own, left in read(text):
        found = _spans_of(own, left)
        if found is None:
            plain = _without_colours(text)
            return REDACTED if plain is None else hide_any(plain, read)
        spans += found
    return _cut(text, spans)


def keep_both(text: str, rule: Callable[[str], list[Edit]], others: Callable[[str, bool], str]) -> str:
    """What ``others`` leave of the text and of the text without the pieces that ``rule`` takes. They are told whether
    it took any: a text with a database's log in it is not only the app's."""
    edits = rule(text)
    if not edits:
        return others(text, False)
    pieces: list[str] = []
    done = 0
    for edit in edits:
        pieces += (text[done : edit.start], edit.instead)
        done = edit.end
    without = "".join((*pieces, text[done:]))

    read = others(text, True)
    read_without = others(without, True)
    if read == text:
        return read_without
    spans = _spans_of(text, read)
    spans_without = _spans_of(without, read_without)
    if spans is None or spans_without is None:
        plain = _without_colours(text)
        return REDACTED if plain is None else keep_both(plain, rule, others)
    more = _carried(spans, edits)
    seen = iter(spans_without)
    around = next(seen, None)
    for start, end in more:
        while around and around[1] < end:
            around = next(seen, None)
        if not around or around[0] > start:
            break
    else:
        return read_without
    return _cut(without, [*spans_without, *more])
