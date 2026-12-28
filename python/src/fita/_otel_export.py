"""OTLP in JSON (``POST /v1/traces``): ids in hexadecimal, times in nanoseconds (as text, because they do not
fit in a JSON integer), the span kind in OTLP's numbering (OpenTelemetry Python's starts at 0; OTLP's, at 1)
and attributes with the type of each value."""

from __future__ import annotations

import math
from collections.abc import Callable, Iterable
from typing import Any
from urllib.parse import unquote, urlsplit

from opentelemetry.sdk.trace import ReadableSpan
from opentelemetry.trace import SpanKind, format_span_id, format_trace_id

from ._driver_text import without_row
from ._query_text import hide_span_query
from ._trail import clean_url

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


def safe_address(attributes: Any) -> dict[str, Any]:
    """The attributes of an outgoing call without what can be a secret in the path of its address (a webhook, a
    token, an e-mail), as in a breadcrumb (``contract/breadcrumbs.json``). The query stays, for the redaction."""
    out = dict(attributes or {})
    path = None
    for name in ("url.full", "http.url"):
        raw = out.get(name)
        address = clean_url(raw) if isinstance(raw, str) else ""
        if address:
            path = unquote(urlsplit(address).path)
            out[name] = address + _query(raw)
    for name in ("url.path", "http.target"):
        raw = out.get(name)
        if isinstance(raw, str):
            if path is None:
                host = out.get("server.address") or out.get("net.peer.name") or "x"
                path = unquote(urlsplit(clean_url(f"https://{host}{raw}")).path) or "/[redacted]"
            out[name] = path + _query(raw)
    return out


def _event(event: Any) -> dict[str, Any]:
    """The attributes of an event. An error recorded by a library's instrumentation comes with all its driver
    wrote."""
    given = dict(event.attributes or {})
    if event.name != "exception":
        return given
    return {name: without_row(value) if isinstance(value, str) else value for name, value in given.items()}


def _query(raw: Any) -> str:
    return "".join(raw.partition("#")[0].partition("?")[1:])


def _span(s: ReadableSpan, clean: Clean, full_paths: bool) -> dict[str, Any]:
    ctx = s.context
    status = s.status
    # before the redaction and its cut, which would take away the quote that ends a value
    name, attributes = hide_span_query(s.name, s.attributes)
    out: dict[str, Any] = {
        "traceId": format_trace_id(ctx.trace_id),
        "spanId": format_span_id(ctx.span_id),
        "name": _text(name, clean),
        "kind": s.kind.value + 1,
        "startTimeUnixNano": str(int(s.start_time or 0)),
        "endTimeUnixNano": str(int(s.end_time or s.start_time or 0)),
        "attributes": _attributes(
            safe_address(attributes) if s.kind is SpanKind.CLIENT and not full_paths else attributes, clean
        ),
        "events": [
            {
                "timeUnixNano": str(int(e.timestamp or 0)),
                "name": _text(e.name, clean),
                "attributes": _attributes(_event(e), clean),
            }
            for e in s.events
        ],
        "status": {"code": status.status_code.value},
    }
    if status.description:
        out["status"]["message"] = _text(without_row(status.description), clean)
    if s.parent is not None and s.parent.span_id:
        out["parentSpanId"] = format_span_id(s.parent.span_id)
    return out


def resource_spans(
    spans: Iterable[ReadableSpan], resource: dict[str, Any], clean: Clean, full_paths: bool = False
) -> dict[str, Any]:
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
        entry["spans"].append(_span(s, clean, full_paths))
    return {"resource": {"attributes": _attributes(resource, clean)}, "scopeSpans": list(scopes.values())}
