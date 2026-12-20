"""The project's key and the ingest address (https://fita.sh/docs/sdk, "Configuration").

The key tells the region and the kind: ``fita_<region>_sec_…`` (secret, server only) and
``fita_<region>_pub_…`` (public, for browsers and phones). The public API's key (``fita_<region>_api_…``)
does not send data, and is rejected here so it does not end up in the wrong place.

The address is the region's (``https://in-br.fita.sh``) or the ``host`` from the configuration, which can
only be HTTPS. HTTP is accepted only for the machine itself (``localhost``, ``127.0.0.1``, ``[::1]``), in
development: the key goes in every request, and cannot cross the network unencrypted.
"""

from __future__ import annotations

import re
from collections.abc import Callable
from dataclasses import dataclass
from typing import NoReturn
from urllib.parse import urlsplit

_KEY = re.compile(r"fita_([a-z]{2})_(sec|pub)_[A-Za-z0-9_-]{8,200}", re.ASCII)
_API_KEY = re.compile(r"fita_[a-z]{2}_api_", re.ASCII)
_HOSTNAME = re.compile(r"[a-z0-9.-]+", re.ASCII)
_LOCAL = {"localhost", "127.0.0.1", "::1"}
_DEFAULT_PORTS = {"http": 80, "https": 443}


class Secret:
    """A text that does not show up in dumps: ``repr``, ``str``, ``pickle`` and tracebacks with local
    variables (what rich and Sentry write) show ``[redacted]``. Only ``reveal()`` returns it, at the moment
    of sending."""

    __slots__ = ("_reveal",)

    def __init__(self, value: str) -> None:
        # in a function, not in an attribute: whoever walks the objects does not reach the text
        self._reveal: Callable[[], str] = lambda: value

    def reveal(self) -> str:
        """The text, to put in the request."""
        return self._reveal()

    def __repr__(self) -> str:
        return "[redacted]"

    def __eq__(self, other: object) -> bool:
        return isinstance(other, Secret) and self.reveal() == other.reveal()

    def __hash__(self) -> int:
        return hash(self.reveal())

    def __copy__(self) -> Secret:
        return self

    def __deepcopy__(self, memo: object) -> Secret:
        return self

    def __reduce__(self) -> NoReturn:
        raise TypeError("a Fita key cannot be serialized")


@dataclass(frozen=True)
class Key:
    """An ingest key with the right format, and what it says about itself."""

    value: Secret
    region: str
    kind: str  # "secret" or "public"


def parse_key(raw: object) -> Key | str:
    """The parsed key, or the reason (a text) why it cannot be used."""
    if not isinstance(raw, str) or raw.strip() == "":
        return "no key"
    value = raw.strip()
    if _API_KEY.match(value):
        return "the public API key does not send data: use the project's ingest key"
    m = _KEY.fullmatch(value)
    if not m:
        return "the key is not in Fita's format (fita_br_sec_… or fita_br_pub_…)"
    return Key(value=Secret(value), region=m.group(1), kind="secret" if m.group(2) == "sec" else "public")


def safe_host(raw: str) -> str | None:
    """The ingest address, without a trailing slash, or ``None`` if it is not safe."""
    if not isinstance(raw, str):
        return None
    text = raw.strip()
    if text == "" or any(ch.isspace() or ord(ch) < 0x20 for ch in text):
        return None
    try:
        url = urlsplit(text)
        port = url.port
    except ValueError:
        return None
    scheme = url.scheme.lower()
    host = url.hostname or ""
    if url.username is not None or url.password is not None or url.query or url.fragment:
        return None
    if host == "":
        return None
    local = host in _LOCAL
    if not (scheme == "https" or (scheme == "http" and local)):
        return None
    if ":" in host:
        if host != "::1":
            return None
        netloc = "[::1]"
    else:
        try:
            ascii_host = host.encode("idna").decode("ascii") if not host.isascii() else host
        except UnicodeError:
            return None
        if not _HOSTNAME.fullmatch(ascii_host):
            return None
        netloc = ascii_host
    if port is not None and port != _DEFAULT_PORTS[scheme]:
        netloc = f"{netloc}:{port}"
    return f"{scheme}://{netloc}{url.path}".rstrip("/")


def region_host(region: str) -> str:
    """The address for the key's region."""
    return f"https://in-{region}.fita.sh"
