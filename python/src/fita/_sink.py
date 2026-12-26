"""Where traces are delivered: ``fita.tracing`` converts the spans and sends them through here, with the same
key, the same redaction and the same queue as everything else (``fita._bridge.SpanSink``)."""

from __future__ import annotations

from typing import Any

from ._config import Config
from ._errors import dumps
from ._guard import Guard
from ._redact import redact
from ._requests import is_routine
from ._targets import is_target
from ._transport import Lane


class Sink:
    """What a client that is on offers to traces."""

    def __init__(self, config: Config, lane: Lane, guard: Guard) -> None:
        self._config = config
        self._lane = lane
        self._guard = guard

    def send_spans(self, resource_spans: dict[str, Any]) -> None:
        if self._lane.closed:
            return
        if self._config.dry_run:
            self._guard.write("(development, not sent) trace")
            return
        self._lane.push(dumps(resource_spans).encode("utf-8"), 1)

    def clean(self, attributes: dict[str, Any]) -> dict[str, Any]:
        cleaned: dict[str, Any] = redact(attributes, self._config.policy)
        return cleaned

    def resource(self) -> dict[str, str | None]:
        return {"service": self._config.service, "env": self._config.env, "release": self._config.release}

    def sample_rate(self) -> float | None:
        return self._config.sample_rate

    def ignores(self, method: object, path: object) -> bool:
        return is_routine(self._config, method, path)

    def is_target(self, url: object) -> bool:
        return is_target(url, self._config.targets)

    def full_paths(self) -> bool:
        return self._config.full_paths

    def warn(self, topic: str, message: str) -> None:
        self._guard.warn(f"tracing:{topic}", message)
