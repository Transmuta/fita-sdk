"""The requests nobody is behind: neither a trace nor a point of ``http.server.request.duration``.

- **the routine** (``contract/routine.json``): the orchestrator's health probe and the scrape of the metrics
  endpoint. Kubernetes calls the probe every few seconds in every pod, and each call was a trace;
- **the static files** (``contract/static-assets.json``): a page with 30 scripts made 30 traces with no route. What
  Sentry's ``ignoreStaticAssets`` leaves out, plus the folders where SvelteKit, Next and Nuxt serve their build.
"""

from __future__ import annotations

import posixpath
import re
from collections.abc import Iterable, Sequence
from urllib.parse import unquote

DEFAULT_IGNORED_PATHS = ("/health", "/healthz", "/ready", "/readyz", "/livez", "/metrics")

_STATIC_EXTENSION = re.compile(r"\.(ico|png|jpg|jpeg|gif|svg|css|js|woff|woff2|ttf|eot|webp|avif)\Z")
_STATIC_FILES = frozenset(
    # the last one is SvelteKit's version, which the page asks for to know a new deploy is out
    ("/robots.txt", "/sitemap.xml", "/manifest.json", "/browserconfig.xml", "/_app/version.json")
)
_BUILD_FOLDERS = ("/_app/immutable/", "/_next/static/", "/_nuxt/")

_YES = frozenset(("true", "1", "on", "yes"))
_NO = frozenset(("false", "0", "off", "no"))


def read_switch(value: str | None) -> bool | None:
    """A yes-or-no environment variable, or ``None`` when the code decides."""
    raw = (value or "").strip().lower()
    return True if raw in _YES else False if raw in _NO else None


def read_path_list(value: str | None) -> list[str]:
    """The app's list, from ``FITA_IGNORE_PATHS``: separated by commas, empty pieces dropped."""
    return [piece.strip() for piece in (value or "").split(",") if piece.strip()]


def _normalize(path: str) -> str:
    """The path with the leading slash and without the trailing one."""
    return "/" + path.strip("/") if path.strip("/") else "/"


def ignored_paths(extra: Iterable[object], keep_routine: bool) -> list[str]:
    """The list in force: the default one plus the app's, or none when the app keeps the routine."""
    if keep_routine:
        return []
    own = [_normalize(path.strip()) for path in extra if isinstance(path, str) and path.strip()]
    return list(dict.fromkeys((*DEFAULT_IGNORED_PATHS, *own)))


def _bare(path: str) -> str:
    return re.split(r"[?#]", path, maxsplit=1)[0]


def is_ignored_path(path: object, paths: Sequence[str]) -> bool:
    """Whether the request's path is in the list: equal to one of them, or under one of them. The path is read as
    the server routes it, with ``.`` and ``..`` resolved: ``/healthz/../admin`` is not the probe."""
    if not isinstance(path, str) or not paths:
        return False
    # the leading slashes are one: normpath would keep two
    bare = posixpath.normpath("/" + unquote(_bare(path)).lstrip("/"))
    return any(bare == ignored or bare.startswith(f"{ignored}/") for ignored in paths)


def is_static_asset(method: object, path: object) -> bool:
    """Whether the request is a GET to a static file or to a framework's build."""
    if not isinstance(method, str) or method.upper() != "GET" or not isinstance(path, str):
        return False
    bare = _bare(path)
    return _STATIC_EXTENSION.search(bare) is not None or bare in _STATIC_FILES or bare.startswith(_BUILD_FOLDERS)
