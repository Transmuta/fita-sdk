"""The client the integrations use: the package's own, which ``fita.init`` turns on."""

from __future__ import annotations

from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from ._client import Client


def current_client() -> Client:
    """The current client. Read on every call, not at import time: the integrations load before
    ``fita.init``."""
    import fita

    return fita._client
