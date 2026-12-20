"""OTLP in JSON (``POST /v1/traces``): ids in hexadecimal, times in nanoseconds (as text, because they do not
fit in a JSON integer), the span kind in OTLP's numbering (OpenTelemetry Python's starts at 0; OTLP's, at 1)
and attributes with the type of each value."""

from __future__ import annotations

import math
from collections.abc import Callable, Iterable
from typing import Any

from opentelemetry.sdk.trace import ReadableSpan
from opentelemetry.trace import format_span_id, format_trace_id

Clean = Callable[[dict[str, Any]], dict[str, Any]]


def _value(v: object) -> dict[str, Any] | None:
    if isinstance(v, str):
        return {"stringValue": v}
    if isinstance(v, bool):
        return {"boolValue": v}
    if isinstance(v, int):
        return {"intValue": str(v)}
    if isinstance(v, float) and math.isfinite(v):
        return {"doubleValue": v}
    if isinstance(v, (list, tuple)):
        values = [x for x in (_value(item) for item in v) if x is not None]
        return {"arrayValue": {"values": values}}
    return None


def _attributes(source: Any, clean: Clean) -> list[dict[str, Any]]:
    out = []
    for key, raw in clean(dict(source or {})).items():
        v = _value(raw)
        if v is not None:
            out.append({"key": key, "value": v})
    return out


def _text(value: str, clean: Clean) -> str:
    """A loose text with the same redaction: some instrumentations put the URL in the span name."""
    return str(clean({"m": value}).get("m", ""))


def _span(s: ReadableSpan, clean: Clean) -> dict[str, Any]:
    ctx = s.context
    status = s.status
    out: dict[str, Any] = {
        "traceId": format_trace_id(ctx.trace_id),
        "spanId": format_span_id(ctx.span_id),
        "name": _text(s.name, clean),
        "kind": s.kind.value + 1,
        "startTimeUnixNano": str(int(s.start_time or 0)),
        "endTimeUnixNano": str(int(s.end_time or s.start_time or 0)),
        "attributes": _attributes(s.attributes, clean),
        "events": [
            {
                "timeUnixNano": str(int(e.timestamp or 0)),
                "name": _text(e.name, clean),
                "attributes": _attributes(e.attributes, clean),
            }
            for e in s.events
        ],
        "status": {"code": status.status_code.value},
    }
    if status.description:
        out["status"]["message"] = _text(status.description, clean)
    if s.parent is not None and s.parent.span_id:
        out["parentSpanId"] = format_span_id(s.parent.span_id)
    return out


def resource_spans(spans: Iterable[ReadableSpan], resource: dict[str, Any], clean: Clean) -> dict[str, Any]:
    """One ``resourceSpans`` with the spans, grouped by instrumentation scope."""
    scopes: dict[str, dict[str, Any]] = {}
    for s in spans:
        scope = s.instrumentation_scope
        name = scope.name if scope is not None else ""
        version = scope.version if scope is not None else None
        key = f"{name}@{version or ''}"
        entry = scopes.get(key)
        if entry is None:
            entry = {"scope": {"name": name, "version": version} if version else {"name": name}, "spans": []}
            scopes[key] = entry
        entry["spans"].append(_span(s, clean))
    return {"resource": {"attributes": _attributes(resource, clean)}, "scopeSpans": list(scopes.values())}
