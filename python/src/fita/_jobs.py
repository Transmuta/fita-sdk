"""What runs apart from the code around it: a named piece of work that becomes a span (``fita.span``), and a job
that says how it went (``fita.with_heartbeat``, ``contract/heartbeats.json``).

A heartbeat goes in the errors' queue as the Sentry check-in. Fita only marks a heartbeat whose option to accept
it is on: a leaked key alone cannot silence the alert of a backup.
"""

from __future__ import annotations

import math
import time
from collections.abc import Callable, Mapping
from typing import Any

from . import _bridge
from ._block import Block
from ._config import Config
from ._errors import event_id
from ._scope import Scopes

MAX_SLUG = 128
MAX_NAME = 200
SLUG_HINT = f"heartbeat needs the heartbeat's slug, as text of up to {MAX_SLUG} characters: nothing was sent."

# (slug, status, duration in seconds)
Beat = Callable[[object, str, float | None], None]


def heartbeat_body(c: Config, slug: object, status: str, duration: object = None) -> dict[str, Any] | None:
    """The check-in, or ``None`` when the slug won't do."""
    name = slug.strip() if isinstance(slug, str) else ""
    if not name or len(name) > MAX_SLUG:
        return None
    body: dict[str, Any] = {"check_in_id": event_id(), "monitor_slug": name, "status": status, "environment": c.env}
    if c.release:
        body["release"] = c.release
    number = isinstance(duration, (int, float)) and not isinstance(duration, bool)
    if number and math.isfinite(duration) and duration >= 0:  # type: ignore[arg-type,operator]
        body["duration"] = round(float(duration), 3)  # type: ignore[arg-type]
    return body


def _failed(error: BaseException | None) -> bool:
    """Whether the job failed: ``sys.exit()`` and ``sys.exit(0)`` are how a script ends well."""
    if isinstance(error, SystemExit):
        return error.code not in (None, 0)
    return error is not None


class HeartbeatBlock(Block):
    """``fita.with_heartbeat(slug)``: at the end, says whether the job ran or failed, and how long it took."""

    def __init__(self, beat: Beat, slug: object) -> None:
        super().__init__()
        self._beat = beat
        self._slug = slug
        self._started = 0.0

    def _again(self) -> HeartbeatBlock:
        return HeartbeatBlock(self._beat, self._slug)

    def _open(self) -> None:
        self._started = time.perf_counter()

    def _close(self, error: BaseException | None) -> None:
        self._beat(self._slug, "error" if _failed(error) else "ok", time.perf_counter() - self._started)


class SpanBlock(Block):
    """``fita.span(name)``: a span around the app's own code. Without traces, the code just runs."""

    def __init__(self, scopes: Scopes, name: object, attributes: Mapping[str, Any]) -> None:
        super().__init__()
        self._scopes = scopes
        self._name = name
        self._attributes = attributes
        self._span: Any = None

    def _again(self) -> SpanBlock:
        return SpanBlock(self._scopes, self._name, self._attributes)

    def _open(self) -> None:
        if isinstance(self._name, str) and self._name:
            name = self._name[:MAX_NAME]
            self._span = _bridge.traced(lambda t: t.start_span(name, self._attributes))

    def _activate(self) -> Any:
        return _bridge.traced(lambda t: t.enter_span(self._span)) if self._span is not None else None

    def _deactivate(self, token: Any) -> None:
        if token is not None:
            _bridge.traced(lambda t: t.leave_span(token))

    def _close(self, error: BaseException | None) -> None:
        if self._span is not None:
            self._scopes.remember(error)
            _bridge.traced(lambda t: t.end_span(self._span, error))
