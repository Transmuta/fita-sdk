"""Which addresses the ``traceparent`` goes to in the app's outgoing HTTP calls (``trace_propagation_targets``,
``contract/targets.json``). None by default: the trace's id does not go to another company. The call becomes a span
all the same.

Each target is an exact host (``api.example.com``, or with its port, ``localhost:3001``), the subdomains of one
(``*.example.com``), the beginning of a URL (``https://api.example.com/v2``, which matches ``/v2/orders``, but not
``/v2x``), a regular expression over the whole URL, or ``*``, every address.
"""

from __future__ import annotations

import re
from collections.abc import Callable, Sequence
from urllib.parse import urlsplit

Target = str | re.Pattern[str]


def read_targets(option: object, warn: Callable[[str], None]) -> list[Target]:
    """The option (a list) or the environment variable (separated by commas), without what is not a target."""
    if option is None:
        return []
    items: Sequence[object] = (
        option.split(",")
        if isinstance(option, str)
        else list(option)
        if isinstance(option, (list, tuple, set))
        else [None]
    )
    out: list[Target] = []
    for item in items:
        if isinstance(item, re.Pattern) and isinstance(item.pattern, str):
            out.append(item)
        elif isinstance(item, str):
            if item.strip():
                out.append(item.strip().lower())
        else:
            warn(
                "trace_propagation_targets must be a list of hosts, *.domain, beginnings of a URL or regular "
                "expressions: what is not one was left out."
            )
    return out


def is_target(url: object, targets: Sequence[Target]) -> bool:
    """Does the ``traceparent`` go to this URL?"""
    if not isinstance(url, str) or not targets:
        return False
    try:
        parsed = urlsplit(url)
        name, port = parsed.hostname, parsed.port
    except ValueError:
        return False
    if not parsed.scheme or not name:
        return False
    host = name if port is None else f"{name}:{port}"
    return any(_matches(target, url, host, name) for target in targets)


def _matches(target: Target, url: str, host: str, name: str) -> bool:
    if isinstance(target, re.Pattern):
        return target.search(url) is not None
    if target == "*":
        return True
    if "://" in target:
        lower = url.lower()
        following = lower[len(target) : len(target) + 1]
        return lower.startswith(target) and (following == "" or target.endswith("/") or following in "/?#")
    if target.startswith("*."):
        return name.endswith(target[1:])
    return target in (name, host)
