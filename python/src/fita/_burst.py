"""The burst cap on logs (``contract/burst.json``): a loop that logs without stopping spends the plan's GB before
anyone sees it.

Within a window of ``period`` seconds, at most ``max_logs`` logs go out; the window starts with the first log after
the previous one ended. What was dropped is said once, in a log of the SDK's own, before the next window's first
log or at the flush. Logs at warn and above count apart, in a window of their own: a flood of info cannot bury
them. The defaults are Logtail's: 10,000 logs per 5 s.
"""

from __future__ import annotations

import threading
from collections.abc import Callable, Mapping
from typing import NamedTuple


class BurstLimits(NamedTuple):
    """At most ``max_logs`` logs per ``period`` seconds. ``max_logs`` 0 turns the cap off."""

    max_logs: int = 10_000
    period: float = 5.0


DEFAULT_BURST = BurstLimits()


class _Window:
    def __init__(self, limits: BurstLimits) -> None:
        self._limits = limits
        self._start: float | None = None
        self._count = 0
        self._dropped = 0

    def admit(self, now: float) -> tuple[bool, int]:
        said = 0
        if self._start is None or now >= self._start + self._limits.period:
            said, self._dropped = self._dropped, 0
            self._start, self._count = now, 0
        keep = self._count < self._limits.max_logs
        if keep:
            self._count += 1
        else:
            self._dropped += 1
        return keep, said

    def drain(self) -> int:
        dropped, self._dropped = self._dropped, 0
        return dropped


class Burst:
    """The windows of one client."""

    def __init__(self, limits: BurstLimits) -> None:
        self._on = limits.max_logs > 0
        self._limits = limits
        self.after_fork()

    def after_fork(self) -> None:
        """In the child of a ``fork``: what the parent dropped, the parent says."""
        # reentrant: the GC may run an app's __del__ that logs in the middle of the count
        self._lock = threading.RLock()
        self._low, self._high = _Window(self._limits), _Window(self._limits)

    def admit(self, now: float, high: bool) -> tuple[bool, int]:
        """Whether the log written at ``now`` goes out, and how many the window before it dropped (to say first).
        ``high`` is a log at warn or above."""
        if not self._on:
            return True, 0
        with self._lock:
            return (self._high if high else self._low).admit(now)

    def drain(self) -> int:
        """How many were dropped and not said yet; the window goes on, counting drops from zero."""
        with self._lock:
            return self._low.drain() + self._high.drain()


def burst_limits(option: object, warn: Callable[[str], None]) -> BurstLimits:
    """The ``burst`` option: ``False`` turns it off, and an unreadable value is the default."""
    if option is None or option is True:
        return DEFAULT_BURST
    if option is False:
        return DEFAULT_BURST._replace(max_logs=0)
    if isinstance(option, Mapping):
        most, period = option.get("max", DEFAULT_BURST.max_logs), option.get("period", DEFAULT_BURST.period)
        whole = isinstance(most, int) and not isinstance(most, bool) and most >= 0
        if whole and isinstance(period, (int, float)) and not isinstance(period, bool) and 0 < period < float("inf"):
            return BurstLimits(int(most), float(period))
    warn(
        'burst must be False or {"max": logs, "period": seconds}, with numbers from 0 up: using '
        f"{DEFAULT_BURST.max_logs} logs per {DEFAULT_BURST.period:g} s."
    )
    return DEFAULT_BURST


def burst_message(count: int) -> str:
    """The text of the SDK's own log that says what was dropped."""
    return f"fita: {count} logs dropped by the burst cap"
