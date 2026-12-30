"""``Bearer …`` and a JWT in a text, which no option lets through (``contract/redact.json``, ``about``).

They go before anything else reads the text. What hides the values of a statement takes a number out of the middle of a
token (``Bearer 8S-joRp…``), and what is left no longer looks like one: it would go out.
"""

from __future__ import annotations

import re

from ._objects import REDACTED, SPACE

# the colour of a terminal, also written out, which a logger puts around a word
COLOUR = r"(?:\x1b|\\u001b|\\x1b|\\e|\\033)\[[0-9;]{0,20}m"
# `Bearer <token>`: 8 or more token characters. Something short with only letters is a word ("Bearer
# authentication failed"), and stays.
_BEARER = re.compile(
    rf"(^|[^a-z0-9]|{COLOUR})(bearer(?:{COLOUR})?[{SPACE}]+(?:{COLOUR})?)([a-z0-9._~+/=-]{{8,}})", re.IGNORECASE
)
_WORD = re.compile(r"[a-z]{1,19}\.?", re.IGNORECASE)
# A JWT on its own. What comes before it cannot be from its alphabet: otherwise, a repeated "eyJ" would
# restart the search every three letters.
_JWT = re.compile(rf"(^|[^A-Za-z0-9_-]|{COLOUR})eyJ[A-Za-z0-9_-]+\.eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]*")


def _bearer(match: re.Match[str]) -> str:
    return match.group(0) if _WORD.fullmatch(match.group(3)) else match.group(1) + match.group(2) + REDACTED


def hide_tokens(text: str) -> str:
    """The text without its tokens."""
    if "earer" in text or "EARER" in text.upper():
        text = _BEARER.sub(_bearer, text)
    if "eyJ" in text:
        text = _JWT.sub(lambda m: m.group(1) + REDACTED, text)
    return text
