"""The Fita SDK for Python (https://fita.sh/docs/sdk): logs, errors, metrics, analytics
and feature flags.

::

    import fita

    fita.init(service="checkout")  # the secret key comes from FITA_KEY

    with fita.with_user(order.customer_id):
        if fita.flag("free-shipping", False):
            ...
        fita.info("charged", order=order.id)

Standard library only: installing it brings in no third-party code. Traces live in the
``fita-sh[tracing]`` extra (``fita.tracing``).
"""

from __future__ import annotations

from ._client import Client
from ._version import VERSION

__version__ = VERSION

_client = Client()

init = _client.init
debug = _client.debug
info = _client.info
warn = _client.warn
error = _client.error
capture_error = _client.capture_error
identify = _client.identify
track = _client.track
metric = _client.metric
flag = _client.flag
variant = _client.variant
get_all_flags = _client.get_all_flags
get_browser_flags = _client.get_browser_flags
to_html_json = _client.to_html_json
with_user = _client.with_user
with_fields = _client.with_fields
span = _client.span
heartbeat = _client.heartbeat
with_heartbeat = _client.with_heartbeat
ready = _client.ready
flush = _client.flush
close = _client.close

__all__ = [
    "Client",
    "capture_error",
    "close",
    "debug",
    "error",
    "flag",
    "flush",
    "get_all_flags",
    "get_browser_flags",
    "heartbeat",
    "identify",
    "info",
    "init",
    "metric",
    "ready",
    "span",
    "to_html_json",
    "track",
    "variant",
    "warn",
    "with_fields",
    "with_heartbeat",
    "with_user",
]
