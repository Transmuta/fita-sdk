"""The object the app turned into text before sending (``contract/redact.json``, ``objects``): a JSON, a ``repr``, a
dump of another language. Only the value of a field with a secret's name goes.

The text comes from outside: every search here only goes forward, and the cost is linear in its size.
"""

from __future__ import annotations

import re
from collections.abc import Callable

REDACTED = "[redacted]"
# A space inside a line, for a character class: the ones of the keyboard and the ones a text gets from a page, a
# document or a phone (`contract/redact.json`, `spaces`). Written out because `\s` is not the same in every language.
SPACE = r" \t\v\f\u0085\u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000\ufeff"

# The object inside a text, by the `objects_about` rule of the contract: the name, what closes it (the quote,
# with the backslashes of a JSON inside another, or the `]` of print_r), and the separator, which does not
# count when followed by another one (`Token::create`, `token == x`). With `(?<!…)`, the search only starts at
# the beginning of a name, and never backtracks.
_NAMED = re.compile(
    r"""(?<![A-Za-z0-9_-])([A-Za-z0-9_-]+)(?:(\\*["'])|(\]))?"""
    rf"""[{SPACE}]*(=>|:|=(?!>))(?![:=])([{SPACE}]*)(?=(\\*["'])?)"""
)
_MARK = re.compile(r"""\\*["']""")
_IS_SPACE = re.compile(f"[{SPACE}]")
# what opens, what closes and the quote, inside which brackets do not count. The `(?<!…)` reads each run of
# backslashes only once
_NESTED = re.compile(r"""([{\[])|([}\]])|(?<!\\)\\*["']""")
# how far the unquoted value goes: after `[name] =>`, the rest of the line; with a quoted name or a colon with
# no space after it, also up to a space; in the others, up to the `)`
_REST_OF_LINE = re.compile(r"[^\r\n]*")
_ONE_WORD = re.compile(r"[^,}\] \r\n]*")
_ONE_ITEM = re.compile(r"[^,}\])\r\n]*")

_BARE_NUMBER = re.compile(r"-?[0-9]+(?:\.[0-9]+)?")


def bare_value(text: str) -> object:
    """What a value written without quotes is: a boolean, a number, or the text itself. What comes after it in a
    sentence or closes the object (``500,``, ``500}``) is not part of it."""
    value = text.rstrip(",;)}]")
    if value.lower() in ("true", "false"):
        return value.lower() == "true"
    return float(value) if _BARE_NUMBER.fullmatch(value) else text


def end_of_quoted(text: str, start: int, mark: str) -> int:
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


def end_of_nested(text: str, start: int) -> int:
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
            position = end_of_quoted(text, position, found.group())
    return -1


def _end_of_bare(stop: re.Pattern[str], text: str, start: int) -> int:
    """The end of the value with no quotes that starts at ``start``, without the spaces after it."""
    value = stop.match(text, start)
    return start + len(value.group().rstrip(" ")) if value else start


# What goes in the place of a value, instead of the mark
Cover = Callable[[str], str]


def hide_objects(text: str, is_secret_name: Callable[..., bool], cover: Cover | None = None) -> str:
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
        glued = separator == ":" and not spaces.startswith(" ") and not text.startswith("//", position)
        # with none of these, it is prose: "the token: expired yesterday"
        if not (
            closing
            or bracket
            or mark
            or glued
            or (before and before in "{[(,")
            or (start > 1 and text[start - 2] in "{[(," and _IS_SPACE.match(before))
        ):
            continue
        if not is_secret_name(name):
            continue
        if mark:
            end = end_of_quoted(text, position + len(mark), mark)
            hidden = mark + REDACTED + (mark if end >= 0 else "")
        elif text.startswith(("{", "["), position):
            end = end_of_nested(text, position)
            hidden = REDACTED
        else:
            stop = _REST_OF_LINE if bracket else _ONE_WORD if closing or glued else _ONE_ITEM
            # trailing spaces are not part of the value: `Login { Senha = s3 }`
            end = _end_of_bare(stop, text, position)
            hidden = REDACTED
            if end == position or not is_secret_name(name, bare_value(text[position:end])):
                continue
        # what does not close (text that was cut) is hidden to the end
        end = end if end >= 0 else len(text)
        out += (text[last:position], cover(text[position:end]) if cover else hidden)
        last = position = end
    return "".join((*out, text[last:])) if out else text


def end_of_value(text: str, start: int) -> int:
    """Where the value of a field that starts at ``start`` ends, whatever it is: quoted, a list, an object or bare."""
    if mark := _MARK.match(text, start):
        end = end_of_quoted(text, mark.end(), mark.group())
    elif text.startswith(("{", "["), start):
        end = end_of_nested(text, start)
    else:
        return _end_of_bare(_ONE_ITEM, text, start)
    return end if end >= 0 else len(text)
