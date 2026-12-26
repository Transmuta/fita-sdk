"""A value as JSON that can go inside the page's ``<script>``."""

from __future__ import annotations

import json
import re

_UNSAFE = re.compile("[<>&\u2028\u2029]")


def to_html_json(value: object) -> str:
    """The value as JSON to write inside a ``<script>`` of the page, such as ``fita.get_browser_flags()``: ``<``,
    ``>`` and ``&`` become their ``\\u`` escapes, so nothing in a value (a flag's value is written in Fita, not in
    the app) can close the tag or open a comment. It reads back as the same value, as JSON and as JavaScript. In a
    template that escapes HTML by itself, mark it as safe (``{{ flags|safe }}``).

    What JSON cannot say (a cycle, an object) becomes ``null``; it never raises."""
    try:
        text = json.dumps(value, ensure_ascii=True, separators=(",", ":"), allow_nan=False)
    except Exception:
        text = "null"
    return _UNSAFE.sub(lambda match: f"\\u{ord(match.group()):04x}", text)
