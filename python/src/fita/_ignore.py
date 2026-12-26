"""``ignore_errors`` (``contract/ignore_errors.json``), as in Sentry: errors that never go to Fita. A text matches
when it appears, with the same case, in the message or in ``Type: message``; an expression, when it finds itself in
either; and a class, when the error is of it. An empty text matches nothing: it would ignore every error."""

from __future__ import annotations

import re
from collections.abc import Callable, Sequence
from typing import Any

Matcher = str | re.Pattern[str] | type[BaseException]


def _is_matcher(item: object) -> bool:
    if isinstance(item, re.Pattern):
        # an expression over bytes finds nothing in a text
        return isinstance(item.pattern, str)
    return isinstance(item, str) or (isinstance(item, type) and issubclass(item, BaseException))


def ignore_matchers(option: object, warn: Callable[[str], None]) -> list[Matcher]:
    """The app's patterns; what is not one is left out, with a warning."""
    if option is None:
        return []
    if not isinstance(option, (list, tuple, set, frozenset)):
        warn("ignore_errors must be a list of texts, regular expressions or exception classes: none is ignored.")
        return []
    given = [item for item in option if item != ""]
    kept: list[Any] = [item for item in given if _is_matcher(item)]
    if len(kept) != len(given):
        warn("ignore_errors takes texts, regular expressions and exception classes: the other items are left out.")
    return kept


def is_ignored(matchers: Sequence[Matcher], error: object, kind: str, message: str) -> bool:
    """Whether the error, of type ``kind`` and with this message, is one the app chose not to send."""
    texts = (message, f"{kind}: {message}")
    for matcher in matchers:
        if isinstance(matcher, str):
            found = any(matcher in text for text in texts)
        elif isinstance(matcher, re.Pattern):
            found = any(matcher.search(text) is not None for text in texts)
        else:
            found = isinstance(error, matcher)
        if found:
            return True
    return False
