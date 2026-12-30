"""The breadcrumbs (``contract/breadcrumbs.json``): the last steps of a request before an error, which go along with
it in Sentry's format. One trail per request, never one for the whole process, which would put one user's steps on
another user's error."""

from __future__ import annotations

import re
import time
from collections import deque
from typing import Any
from urllib.parse import quote, urlsplit

from ._driver_text import hide_driver_text
from ._objects import REDACTED
from ._query_log import known_of
from ._redact import Policy, around_secrets, make_policy

# how many steps a request keeps, and how much of a log's message goes in one
MAX_CRUMBS = 50
MAX_MESSAGE = 300
# how much of it is read
MAX_READ = 32 * 1024
LEVELS = {"debug": "debug", "info": "info", "warn": "warning", "error": "error"}

# an unusual space may be part of a secret, and as a plain one it would end it before the redaction
_SPACES = re.compile(r"[ \t\n\v\f\r]+")

# the hosts that carry the secret in the path; `*.` takes the subdomains
_SECRET_HOSTS = (
    "hooks.slack.com",
    "discord.com",
    "discordapp.com",
    "api.telegram.org",
    "webhook.office.com",
    "*.webhook.office.com",
    "outlook.office.com",
)
_MIN_MIXED = 16
_MIN_ANY = 32


_DEFAULT = make_policy()


class Trail:
    """The last steps, oldest first."""

    def __init__(self) -> None:
        # a log stays as it came until an error needs the trail: most requests have none
        self._steps: deque[dict[str, Any] | tuple[float, str, str, str | None]] = deque(maxlen=MAX_CRUMBS)

    def log(self, level: str, message: str, logger: str | None = None) -> None:
        """A log the app wrote: the level and the message, without its fields. ``logger`` says when it is a query."""
        # a message of megabytes is not kept whole
        self._steps.append((time.time(), LEVELS[level], message[:MAX_READ], logger))

    def http(self, method: str, url: str) -> dict[str, Any]:
        """An outgoing request that starts. ``answered`` adds the status to what comes back."""
        step = {"timestamp": time.time(), "category": "http", "type": "http", "data": {"method": method, "url": url}}
        self._steps.append(step)
        return step

    def values(self, policy: Policy = _DEFAULT) -> list[dict[str, Any]]:
        """The steps so far."""
        return [step if isinstance(step, dict) else _log_step(*step, policy) for step in self._steps.copy()]


def _log_step(when: float, level: str, message: str, logger: str | None, policy: Policy) -> dict[str, Any]:
    return {"timestamp": when, "category": "log", "level": level, "message": short(message, logger, policy)}


def answered(step: dict[str, Any], status: object) -> None:
    """The response to an outgoing request came. The data is replaced, not changed: another thread may be sending
    the trail."""
    if isinstance(status, int):
        step["data"] = {**step["data"], "status_code": int(status)}


def short(text: str, logger: str | None = None, policy: Policy = _DEFAULT) -> str:
    """The text without line breaks or extra spaces, up to the limit. What a driver wrote is found by its
    lines and by its end, which the redaction of the event no longer sees."""
    known = known_of(logger)
    hidden = around_secrets(text, policy, lambda it: hide_driver_text(it, known))
    clean = _SPACES.sub(" ", hidden).strip()
    return clean[: MAX_MESSAGE - 1] + "…" if len(clean) > MAX_MESSAGE else clean


def _is_secret_host(host: str) -> bool:
    return any(host.endswith(h[1:]) if h.startswith("*.") else host == h for h in _SECRET_HOSTS)


def _is_secret_segment(segment: str) -> bool:
    if len(segment) >= _MIN_ANY or "@" in segment or ":" in segment or "%40" in segment:
        return True
    return (
        len(segment) >= _MIN_MIXED
        and any("0" <= ch <= "9" for ch in segment)
        and any("a" <= ch.lower() <= "z" for ch in segment)
    )


def clean_url(raw: str, full_paths: bool = False) -> str:
    """An absolute URL as a step carries it: without the query and the fragment (where tokens, emails and searches
    live) and without the user and password of the address. The path keeps its words and plain numbers, but not
    what can be a secret, unless ``full_paths``. Another scheme keeps only its name; what cannot be read, nothing."""
    try:
        url = urlsplit(raw)
        host, port = url.hostname, url.port
    except ValueError:
        return ""
    if url.scheme not in ("http", "https"):
        return f"{url.scheme}:" if url.scheme else ""
    if not host:
        return ""
    where = f"[{host}]" if ":" in host else host
    origin = f"{url.scheme}://{where}" if port is None else f"{url.scheme}://{where}:{port}"
    path = quote(url.path or "/", safe="/%:@!$&'()*+,;=~[]")
    if full_paths:
        return origin + path
    if _is_secret_host(host):
        return f"{origin}/" if path == "/" else f"{origin}/{REDACTED}"
    return origin + "/".join(REDACTED if _is_secret_segment(part) else part for part in path.split("/"))
