"""The SDK's queues, one for each type of data: where each one sends to, with which header and how much it
holds. A full or rejected queue does not hold up the others. The queue itself is ``fita._transport.Lane``."""

from __future__ import annotations

from collections.abc import Callable, Mapping

from . import _bridge
from ._config import BATCH, Config, Warn
from ._keys import Secret
from ._transport import USER_AGENT, Lane, SendResult, http_send

# the body of a request, from the items of the batch (each one already in JSON)
Wrap = Callable[[list[bytes]], bytes]


def bearer(c: Config) -> dict[str, str | Secret]:
    """The header of every call to Fita, except the one for errors. The key only becomes text inside the request."""
    return {"authorization": Secret(f"Bearer {c.key.value.reveal()}"), "user-agent": USER_AGENT}


def on_refused(what: str, warn: Warn) -> Callable[[int, str], None]:
    """The warning for a rejected request, with what to do. ``what`` is the name of the data, as people read it."""

    def refused(status: int, code: str) -> None:
        if status == 401:
            hint = "the key was rejected; check FITA_KEY"
        elif status == 403:
            hint = (
                f"rejected ({code}): the plan does not include the product, the workspace is suspended, or this key "
                "cannot be used for this"
            )
        else:
            hint = f"rejected ({status} {code})"
        warn(f"refused:{what}:{status}", f"{what}: {hint}. What was rejected is not sent again.")

    return refused


def _on_dropped(what: str, warn: Warn) -> Callable[[int], None]:
    return lambda count: warn(
        f"dropped:{what}",
        f"the {what} queue is full (is Fita not responding?): {count} items dropped, lowest level first.",
    )


def _inside(before: bytes, after: bytes) -> Wrap:
    """The items in a JSON list, inside whatever the route needs around it."""
    return lambda items: before + b",".join(items) + after


def _first(items: list[bytes]) -> bytes:
    return items[0] if items else b""


# how many errors may be on their way to Fita at the same time
ERRORS_AT_ONCE = 20


def build(c: Config, warn: Warn) -> dict[str, Lane]:
    """The queues, by name. The logs queue has the whole limit, and each of the others a quarter of it."""
    json_headers = {**bearer(c), "content-type": "application/json"}
    # the envelope is Sentry's, with the key in its own header
    sentry_headers: dict[str, str | Secret] = {
        "content-type": "application/x-sentry-envelope",
        "x-sentry-auth": Secret(
            f"Sentry sentry_version=7, sentry_key={c.key.value.reveal()}, sentry_client={USER_AGENT}"
        ),
        "user-agent": USER_AGENT,
    }
    batch = c.batch

    def post(path: str, headers: Mapping[str, str | Secret], wrap: Wrap) -> Callable[[list[bytes]], SendResult]:
        url = f"{c.host}{path}"
        return lambda items: _bridge.quiet(http_send, url, headers, wrap(items))

    def lane(name: str, what: str, path: str, wrap: Wrap, max_items: int, max_buffer: int) -> Lane:
        return Lane(
            name=name,
            max_items=max_items,
            max_bytes=batch.max_bytes,
            max_buffer=max_buffer,
            interval=batch.interval,
            send=post(path, json_headers, wrap),
            on_refused=on_refused(what, warn),
            on_dropped=_on_dropped(what, warn),
        )

    items, quarter = batch.max_items, c.max_buffer // 4
    return {
        "logs": lane("logs", "logs", "/v1/logs", _inside(b"[", b"]"), items, c.max_buffer),
        # one per envelope, and without waiting for the batch to fill: several at once, so a burst arrives before
        # the process ends (contract/sending.json)
        "errors": Lane(
            name="errors",
            max_items=1,
            max_bytes=BATCH.max_bytes,
            max_buffer=quarter,
            interval=0.0,
            send=post("/api/1/envelope/", sentry_headers, _first),
            on_refused=on_refused("errors", warn),
            on_dropped=_on_dropped("errors", warn),
            parallel=ERRORS_AT_ONCE,
        ),
        "events": lane("events", "events", "/v1/events", _inside(b"[", b"]"), items, quarter),
        # one item in the traces or metrics queue already carries many spans or points
        "traces": lane(
            "traces", "traces", "/v1/traces", _inside(b'{"resourceSpans":[', b"]}"), min(100, items), quarter
        ),
        "metrics": lane(
            "metrics", "metrics", "/v1/metrics", _inside(b'{"resourceMetrics":[', b"]}"), min(20, items), quarter
        ),
    }
