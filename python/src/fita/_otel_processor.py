"""The processor: receives each span that ends and decides when it goes.

A span of a sampled trace goes out right away. A span of an unsampled trace waits: the first span with an
error decides the trace, which goes out whole right away, along with whatever ends later ("a request with an
error always becomes a whole trace"); this process's root span ending without any error drops it. An error is
the ``ERROR`` status, the ``error.type`` attribute, the ``exception`` event or a server span with an HTTP
status of 500 or above.

Waiting has limits (spans per trace, traces waiting, spans held in total, and time); past any of them, the
trace, which has had no error so far, is left out, with a warning. Before ``fita.init``, it keeps up to 2,000
spans. It also keeps the root span of each trace in this process (the request), to put the user and the variant
on it.
"""

from __future__ import annotations

import sys
import threading
import time
from collections import OrderedDict
from typing import Any

from opentelemetry.sdk.trace import ReadableSpan, SpanProcessor
from opentelemetry.trace import SpanKind, StatusCode

from . import _bridge
from ._otel_export import resource_spans
from ._threads import finalizing
from ._version import VERSION

MAX_WAITING = 2000
MAX_ROOTS = 10_000

# The waiting limits for unsampled traces, the same in every language: memory does not grow with
# traffic.
HELD_TRACES = 1000
HELD_SPANS = 1000
HELD_TOTAL = 50_000
HELD_SECONDS = 60.0
DECIDED = 10_000
# how many spans of the routine are remembered, to leave out what they start
MAX_DROPPED = 50_000


class _Held:
    """An unsampled trace that is waiting: since when, and the spans that have already ended."""

    __slots__ = ("since", "spans")

    def __init__(self, since: float) -> None:
        self.since = since
        self.spans: list[ReadableSpan] = []


def _is_error(span: ReadableSpan) -> bool:
    """Whether the span had an error: the status, ``error.type``, the ``exception`` event or a 5xx on the server
    (a 5xx on an outgoing call, without the error status, does not count)."""
    status = span.status
    if status is not None and status.status_code is StatusCode.ERROR:
        return True
    attributes = span.attributes or {}
    if attributes.get("error.type") is not None:
        return True
    if any(event.name == "exception" for event in span.events):
        return True
    if span.kind is not SpanKind.SERVER:
        return False
    code = attributes.get("http.response.status_code", attributes.get("http.status_code"))
    try:
        return int(code) >= 500  # type: ignore[arg-type]
    except (TypeError, ValueError):
        return False


def _warn_once(topic: str, message: str, _done: set[str] = set()) -> None:  # noqa: B006 (on purpose)
    if topic in _done:
        return
    _done.add(topic)
    try:
        sink = _bridge.sink
        if sink is not None:
            sink.warn(topic, message)
        else:
            sys.stderr.write(f"[fita] {message}\n")
    except Exception:
        pass


class _Routine:
    """The traces nobody is behind: the request to the health probe, to the metrics scrape or to a static file, and
    everything it starts (``fita._routine``). It is decided when the request's span starts, by its path, and follows
    its descendants by span id. Never by the trace id: a later request that reuses the same one from outside (a
    ``traceparent`` anyone can send) is traced as usual."""

    def __init__(self) -> None:
        self._dropped: OrderedDict[int, None] = OrderedDict()

    def starts(self, span: Any) -> bool:
        parent = span.parent
        if not (parent is not None and parent.span_id in self._dropped):
            if span.kind is not SpanKind.SERVER or not (parent is None or parent.is_remote):
                return False
            attributes = span.attributes or {}
            method = attributes.get("http.request.method", attributes.get("http.method"))
            path = attributes.get("url.path", attributes.get("http.target"))
            sink = _bridge.sink
            if sink is None or not sink.ignores(method, path):
                return False
        self._dropped[span.get_span_context().span_id] = None
        if len(self._dropped) > MAX_DROPPED:
            self._dropped.popitem(last=False)
        return True

    def has(self, span_id: int) -> bool:
        return span_id in self._dropped

    def clear(self) -> None:
        self._dropped.clear()


class FitaProcessor(SpanProcessor):
    """Delivers the spans to the main package, holds those of unsampled traces until it knows whether there was
    an error, and keeps the root span of each trace."""

    def __init__(self) -> None:
        self.enabled = True
        # reentrant: the GC may end one of the app's spans in the middle of a computation here
        self._lock = threading.RLock()
        self._roots: dict[int, Any] = {}
        self._routine = _Routine()
        self._waiting: list[ReadableSpan] = []
        self._held: OrderedDict[int, _Held] = OrderedDict()
        self._held_spans = 0
        self._decided: OrderedDict[int, bool] = OrderedDict()

    def root(self, trace_id: int) -> Any:
        """The trace's root span in this process, while it has not ended."""
        return self._roots.get(trace_id)

    def on_start(self, span: Any, parent_context: Any = None) -> None:
        """Keeps the root span: one without a parent, with a remote parent, or a server span."""
        if not self.enabled or finalizing():
            return
        try:
            with self._lock:
                if self._routine.starts(span):
                    return
            parent = span.parent
            local = parent is None or parent.is_remote
            if not local and span.kind is not SpanKind.SERVER:
                return
            trace_id = span.get_span_context().trace_id
            with self._lock:
                if trace_id in self._roots:
                    return
                if len(self._roots) >= MAX_ROOTS:
                    self._roots.clear()
                self._roots[trace_id] = span
        except Exception:
            pass

    def on_end(self, span: ReadableSpan) -> None:
        """Sends the span, or holds it until the trace is decided."""
        if not self.enabled or finalizing():
            return
        try:
            ctx = span.get_span_context()
            if ctx is None:
                return
            with self._lock:
                if self._routine.has(ctx.span_id):
                    return
                root = self._roots.get(ctx.trace_id)
                if root is not None and root.get_span_context().span_id == ctx.span_id:
                    del self._roots[ctx.trace_id]
            if ctx.trace_flags.sampled:
                self._deliver([span])
                return
            batch = self._hold(span, ctx.trace_id)
        except Exception:
            return
        if batch:
            self._deliver(batch)

    def _hold(self, span: ReadableSpan, trace_id: int) -> list[ReadableSpan]:
        """Holds a span of an unsampled trace. The first span with an error decides the trace, and the whole
        trace is returned; this process's root span without any error drops it."""
        error = _is_error(span)
        parent = span.parent
        local_root = parent is None or parent.is_remote
        now = time.monotonic()
        with self._lock:
            decided = self._decided.get(trace_id)
            if decided is not None:
                # a span that ends later follows the trace's decision
                return [span] if decided else []
            held = self._held.get(trace_id)
            if held is None:
                self._expire(now)
                if len(self._held) >= HELD_TRACES:
                    self._decide(next(iter(self._held)), False)
                    _warn_once(
                        "held",
                        f"more than {HELD_TRACES} unsampled traces waiting to end at the same time: the "
                        "oldest ones, with no error so far, were left out.",
                    )
                held = _Held(now)
                self._held[trace_id] = held
            if error:
                # what was waiting goes along, and so does whatever ends later
                spans = [*held.spans, span]
                self._decide(trace_id, True)
                return spans
            if local_root:
                self._decide(trace_id, False)
                return []
            if len(held.spans) >= HELD_SPANS:
                self._decide(trace_id, False)
                _warn_once(
                    "spans",
                    f"an unsampled trace went over {HELD_SPANS} spans without an error: it was left out.",
                )
                return []
            held.spans.append(span)
            self._held_spans += 1
            if self._held_spans > HELD_TOTAL:
                while self._held_spans > HELD_TOTAL and self._held:
                    self._decide(next(iter(self._held)), False)
                _warn_once(
                    "memory",
                    f"more than {HELD_TOTAL} spans held waiting for unsampled traces to end: the oldest "
                    "traces, with no error so far, were left out.",
                )
            return []

    def _decide(self, trace_id: int, keep: bool) -> None:
        held = self._held.pop(trace_id, None)
        if held is not None:
            self._held_spans -= len(held.spans)
        self._decided[trace_id] = keep
        if len(self._decided) > DECIDED:
            self._decided.popitem(last=False)

    def _expire(self, now: float) -> None:
        while self._held:
            trace_id, held = next(iter(self._held.items()))
            if held.since > now - HELD_SECONDS:
                return
            self._decide(trace_id, False)
            _warn_once(
                "wait",
                f"an unsampled trace went more than {HELD_SECONDS:.0f} s without its root span ending and "
                "without an error: it was left out.",
            )

    def _deliver(self, spans: list[ReadableSpan]) -> None:
        try:
            sink = _bridge.sink
            with self._lock:
                if sink is None:
                    self._waiting.extend(spans)
                    if len(self._waiting) > MAX_WAITING:
                        del self._waiting[: len(self._waiting) - MAX_WAITING]
                    return
                batch = self._waiting + spans if self._waiting else spans
                self._waiting = []
            if not batch:
                return
            r = sink.resource()
            resource: dict[str, Any] = {
                "service.name": r.get("service"),
                "deployment.environment.name": r.get("env"),
                "telemetry.sdk.name": "fita-sh",
                "telemetry.sdk.language": "python",
                "telemetry.sdk.version": VERSION,
            }
            if r.get("release"):
                resource["service.version"] = r["release"]
            sink.send_spans(resource_spans(batch, resource, sink.clean, sink.full_paths()))
        except Exception:
            # traces never take the app down: a span that could not be converted is left out
            pass

    def flush_waiting(self) -> None:
        """Sends the spans from before ``fita.init``. A trace still waiting without an error is not sent."""
        if self._waiting and _bridge.sink is not None:
            self._deliver([])

    def shutdown(self) -> None:
        with self._lock:
            self._roots.clear()
            self._routine.clear()
            self._held.clear()
            self._held_spans = 0
            self._decided.clear()

    def force_flush(self, timeout_millis: int = 30000) -> bool:
        self.flush_waiting()
        return True
