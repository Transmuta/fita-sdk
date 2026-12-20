"""Trace sampling: records every span, and only decides the trace's ``sampled`` flag (the one that goes on to
other services in the ``traceparent``). What to do with an unsampled trace is up to the processor.

The child of a span in this process follows its parent; without a parent, or with a remote one (the
``traceparent``), sampling is by ``trace_id``, with the same cut in every language (``contract/traces.json``).
The remote flag does not decide: browsers and phones send every ``traceparent`` marked as sampled.
"""

from __future__ import annotations

import math
import os
from collections.abc import Callable
from typing import Any

from opentelemetry import trace
from opentelemetry.sdk.trace.sampling import Decision, Sampler, SamplingResult

from . import _bridge

# the sampling cut: the last 52 bits of the trace_id (contract/traces.json)
_TAIL = (1 << 52) - 1
_CUT = float(1 << 52)


def drawn(trace_id: int, rate: float) -> bool:
    """Whether the trace is sampled at the fraction ``rate``: the last 52 bits of the ``trace_id`` below
    ``rate`` × 2^52. A fraction of 1 or more samples everything; 0 or less, nothing."""
    if rate >= 1:
        return True
    if not rate > 0:
        return False
    return float(trace_id & _TAIL) < rate * _CUT


class FitaSampler(Sampler):
    """Records every span, and samples at the current fraction (``rate``)."""

    def __init__(self, rate: Callable[[], float]) -> None:
        self._rate = rate

    def should_sample(
        self,
        parent_context: Any,
        trace_id: int,
        name: str,
        kind: Any = None,
        attributes: Any = None,
        links: Any = None,
        trace_state: Any = None,
    ) -> SamplingResult:
        parent = trace.get_current_span(parent_context).get_span_context()
        valid = parent is not None and parent.is_valid
        if valid and not parent.is_remote:
            sampled = parent.trace_flags.sampled
        else:
            try:
                rate = self._rate()
            except Exception:
                rate = 1.0
            sampled = drawn(trace_id, rate)
        state = parent.trace_state if valid else None
        decision = Decision.RECORD_AND_SAMPLE if sampled else Decision.RECORD_ONLY
        return SamplingResult(decision, attributes, state)

    def get_description(self) -> str:
        return "FitaSampler"


def _parse_rate(value: object) -> float | None:
    if value is None or isinstance(value, bool):
        return None
    try:
        rate = float(value)  # type: ignore[arg-type]
    except (TypeError, ValueError):
        return None
    if not math.isfinite(rate):
        return None
    return min(1.0, max(0.0, rate))


def rate_source(option: float | None) -> Callable[[], float]:
    """The sampled fraction, in this order: ``FITA_SAMPLE_RATE``, the ``sample_rate`` of ``fita.init``, the one
    of ``fita.tracing.start``, and 1. ``fita.init`` may come after ``start``: the fraction is read on each new
    trace."""
    raw = os.environ.get("FITA_SAMPLE_RATE", "").strip()
    from_env = _parse_rate(raw) if raw else None
    from_start = _parse_rate(option)

    def rate() -> float:
        if from_env is not None:
            return from_env
        sink = _bridge.sink
        if sink is not None:
            try:
                value = _parse_rate(sink.sample_rate())
            except Exception:
                value = None
            if value is not None:
                return value
        return from_start if from_start is not None else 1.0

    return rate
