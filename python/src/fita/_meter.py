"""Metrics over time: the one-minute period that closes by itself, and what goes out on ``flush`` and at the
end of the process. Adding up each period belongs to ``fita._metrics.Aggregator``; here we decide when it goes.
"""

from __future__ import annotations

import threading
import time

from ._config import Config
from ._guard import Guard
from ._metrics import Aggregator, payload
from ._runtime import Runtime, serverless
from ._threads import start_daemon
from ._transport import SDK, Lane
from ._uwsgi import in_master

# how many points go in one item of the metrics queue
POINTS_PER_ITEM = 500


class Meter:
    """The current period and its timer, between ``fita.init`` and ``close``."""

    def __init__(self, config: Config, lane: Lane, guard: Guard, interval: float) -> None:
        self._config = config
        self._lane = lane
        self._guard = guard
        self._interval = interval
        self._closed = False
        self._reset()

    def _reset(self) -> None:
        self.aggregator = Aggregator(self._config.policy, self._guard.warn)
        self._since = time.time_ns()
        self._last_read = False
        # in a serverless function, the process freezes between calls, and its numbers mean nothing
        self._runtime = Runtime() if self._config.metrics == "all" and not serverless() else None
        self._stop = threading.Event()

    def start(self) -> None:
        """Starts the timer, which closes one period per minute."""
        if not in_master():
            start_daemon(self._tick, "fita-metrics-timer")

    def _tick(self) -> None:
        stop = self._stop
        while not stop.wait(self._interval):
            self._guard.run("metrics", None, self.send, True)

    @property
    def requests(self) -> Aggregator | None:
        """Where the integrations add up the duration of requests, or ``None`` if they are not measured."""
        return self.aggregator if self._config.metrics == "all" and not self._closed else None

    def measured(self, aggregator: Aggregator, seconds: float, labels: dict[str, str]) -> None:
        """Adds up the duration of a request that ended."""
        # one that started before a fork (or before close) belongs to another aggregator, and does not count here
        if aggregator is self.aggregator and not self._closed:
            self._guard.run(
                "requests", None, aggregator.record, "http.server.request.duration", seconds, labels, "histogram", "s"
            )

    def send(self, read_runtime: bool) -> None:
        """Closes the period: one point per series. ``read_runtime`` also reads the process numbers. The app's
        ``flush`` does not read them: in a function that calls it on every request, they would go out each time."""
        if self._closed:
            return
        if read_runtime and self._runtime is not None:
            self._runtime.read(self.aggregator.record)
        points = self.aggregator.drain()
        start, self._since = self._since, max(self._since, time.time_ns())
        if not points:
            return
        c = self._config
        if c.dry_run:
            self._guard.write(f"(development, not sent) {len(points)} metrics")
            return
        resource = {
            "service.name": c.service,
            "deployment.environment.name": c.env,
            "service.version": c.release or "",
            "host.name": "" if serverless() else c.server_name,
        }
        resource = {k: v for k, v in resource.items() if v}
        for i in range(0, len(points), POINTS_PER_ITEM):
            self._lane.push(payload(points[i : i + POINTS_PER_ITEM], start, self._since, resource, SDK), 1)

    def send_last(self) -> None:
        """The last period, on ``close`` or at the end of the process, which may come through here more than
        once: the process numbers go only once."""
        first, self._last_read = not self._last_read, True
        self.send(first)

    def after_fork(self) -> None:
        """In the child of a ``fork``: what had been added up belongs to the parent, which sends it, and the
        timer and the lock did not come along."""
        if self._closed:
            return
        try:
            self._reset()
            self.start()
        except Exception:
            pass

    def close(self) -> None:
        """Stops the timer. Whatever was still added up has already gone out in ``send_last``."""
        self._closed = True
        self._stop.set()
