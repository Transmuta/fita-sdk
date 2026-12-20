"""The SDK's metrics (``contract/metrics.json``): ``fita.metric`` and the automatic ones add up here, in the
process, and every minute one point per series goes out, instead of one per call.

**The sum goes as a delta** (what happened in the period), not as a total since the process started: with
several processes of the same service on the same machine (Gunicorn workers), each one's totals would clash
in the same series, and a short-lived process would die before its second point.

**The series limit is per process.** A label that changes on every request (the order id) would create one
series per call, which weighs on Fita and on the bill: past the limit, the count adds up in a single series,
with ``otel.metric.overflow``, and the SDK warns about which metric it is.
"""

from __future__ import annotations

import math
import numbers
import threading
import time
from bisect import bisect_left
from collections.abc import Callable, Mapping
from decimal import Decimal
from typing import Any, NamedTuple

from ._errors import dumps
from ._redact import Policy, redact, redact_text

INTERVAL = 60.0
TYPES = ("gauge", "counter", "histogram")
OVERFLOW = {"otel.metric.overflow": "true"}
METHODS = frozenset(("GET", "HEAD", "POST", "PUT", "DELETE", "CONNECT", "OPTIONS", "TRACE", "PATCH"))
# how many different calls the redaction shortcut remembers within a period
MAX_SEEN = 5000


class Limits(NamedTuple):
    """The limits in the contract. Only the contract's test uses others."""

    names: int = 1000
    series_per_metric: int = 500
    series: int = 2000
    forget_hours: float = 24
    labels: int = 20
    name_length: int = 200
    label_name_length: int = 100
    label_value_length: int = 200


LIMITS = Limits()

# The buckets, by unit: the same in every language, because Fita adds the series up bucket by bucket.
BOUNDS: dict[str, tuple[float, ...]] = {
    "s": (0.005, 0.01, 0.025, 0.05, 0.075, 0.1, 0.25, 0.5, 0.75, 1, 2.5, 5, 7.5, 10),
    "By": (1024, 4096, 16384, 65536, 262144, 1048576, 4194304, 16777216, 67108864, 268435456, 1073741824),
    "default": (0, 5, 10, 25, 50, 75, 100, 250, 500, 750, 1000, 2500, 5000, 7500, 10000),
}


def _mode_of(value: object) -> str | None:
    if isinstance(value, bool):
        return "all" if value else "off"
    if not isinstance(value, str):
        return None
    return {"all": "all", "true": "all", "off": "off", "false": "off", "app": "app"}.get(value.strip().lower())


def metrics_mode(option: object, from_env: str | None, public_key: bool, warn: Callable[[str], None]) -> str:
    """What is on (``all``, ``app`` or ``off``): ``FITA_METRICS`` wins over the option, and the public key
    does not send metrics."""
    if public_key:
        return "off"
    for value in (from_env, option):
        if value is None or value == "":
            continue
        mode = _mode_of(value)
        if mode is not None:
            return mode
        warn(f"metrics {value!r} does not exist: use all, app (only the ones from fita.metric) or off.")
    return "all"


def request_labels(method: object, route: object, status: object) -> dict[str, str]:
    """The labels of ``http.server.request.duration``: the route is the template; without it, no URL is sent."""
    verb = method.upper() if isinstance(method, str) else ""
    labels = {"http.request.method": verb if verb in METHODS else "_OTHER"}
    if isinstance(route, str) and route:
        labels["http.route"] = route
    if isinstance(status, int):
        labels["http.response.status_code"] = str(int(status))
    return labels


class _Metric:
    """One of the process's metrics: the type of the first call, the first unit given and the series it has had."""

    __slots__ = ("series", "type", "unit")

    def __init__(self, type: str) -> None:
        self.type = type
        self.unit = ""
        self.series: set[Any] = set()


class Point:
    """A point: one series in the period. In a histogram, ``value`` is the sum."""

    __slots__ = ("bounds", "count", "counts", "key", "labels", "metric", "name", "unit", "value")

    def __init__(self, metric: _Metric, name: str, labels: dict[str, str], key: Any) -> None:
        self.metric = metric
        self.name = name
        self.labels = labels
        self.key = key
        self.unit = ""
        self.value: float = 0
        self.count = 0
        self.counts: list[int] = []
        self.bounds: tuple[float, ...] = ()

    @property
    def type(self) -> str:
        """``gauge``, ``counter`` or ``histogram``."""
        return self.metric.type


def _number(value: object) -> float | None:
    """The finite number of the call. ``Decimal`` (money) and ``numpy`` numbers count as numbers too;
    booleans, text and infinity do not."""
    if isinstance(value, bool) or not isinstance(value, (int, float, numbers.Real, Decimal)):
        return None
    try:
        number = float(value)
    except (OverflowError, ValueError):
        return None
    return number if math.isfinite(number) else None


_SCALARS = (str, int, float)


def _label(value: object) -> str:
    if value is True:
        return "true"
    if value is False:
        return "false"
    # 3.0 and 3 are the same series, as in the languages that have a single number type
    if isinstance(value, float) and value.is_integer() and abs(value) < 1e15:
        return str(int(value))
    return str(value)


def _shortcut(name: str, labels: Mapping[Any, Any]) -> Any:
    """The call as it came, so a repeated one is not redacted again. The type is part of the key: in
    Python, ``1``, ``1.0`` and ``True`` are equal. Any other type of value gets no shortcut."""
    if not labels:
        return name
    key: list[Any] = [name]
    for label, value in labels.items():
        kind = value.__class__
        if label.__class__ is not str or kind not in (str, int, float, bool):
            return None
        key += (label, kind, value)
    return tuple(key)


class Aggregator:
    """The sums of the period. Safe to call from several threads at once."""

    def __init__(
        self,
        policy: Policy,
        warn: Callable[[str, str], None],
        limits: Limits = LIMITS,
        now: Callable[[], float] = time.monotonic,
    ) -> None:
        self._policy = policy
        self._warn = warn
        self._limits = limits
        self._now = now
        self._lock = threading.Lock()
        self._metrics: dict[str, _Metric] = {}
        self._known = 0
        self._known_since = now()
        # the current period: the series that had a call, and the shortcut for the calls already redacted
        self._current: dict[Any, Point] = {}
        self._seen: dict[Any, Point | None] = {}

    def record(
        self, name: object, value: object, labels: object = None, type: object = None, unit: object = None
    ) -> None:
        """Adds up one ``fita.metric`` call. What cannot be used is left out, with a warning."""
        if not isinstance(name, str) or not name.strip():
            return
        number = _number(value)
        if number is None:
            self._warn("metric:value", f'metric "{name[:60]}" came without a number, and was not sent.')
            return
        raw: Mapping[Any, Any] = labels if isinstance(labels, Mapping) else {}
        shortcut = _shortcut(name, raw)
        warnings: list[tuple[str, str]] = []
        with self._lock:
            self._add(name, number, raw, shortcut, type, unit, warnings)
        for topic, message in warnings:
            self._warn(topic, message)

    def _add(
        self,
        name: str,
        value: float,
        raw: Mapping[Any, Any],
        shortcut: Any,
        type: object,
        unit: object,
        warnings: list[tuple[str, str]],
    ) -> None:
        point = self._seen.get(shortcut) if shortcut is not None else None
        if point is None:
            if shortcut is not None and shortcut in self._seen:
                return
            point = self._find(name, raw, type, warnings)
            if shortcut is not None and len(self._seen) < MAX_SEEN:
                self._seen[shortcut] = point
            if point is None:
                return
        metric = point.metric
        if type is not None and type != metric.type and type in TYPES:
            warnings.append(
                (
                    f"metric:type:{point.name}",
                    f'metric "{point.name}" is a {metric.type}, and a call asked for {type}: using {metric.type}.',
                )
            )
        if not metric.unit and isinstance(unit, str):
            metric.unit = unit[:63]
        if metric.type == "gauge":
            point.value = value
        elif value < 0:
            warnings.append(
                (
                    f"metric:negative:{point.name}",
                    f'metric "{point.name}" ({metric.type}) does not accept negative values: the call was not sent.',
                )
            )
            return
        elif metric.type == "counter":
            point.value += value
        else:
            if point.count == 0:
                point.bounds = BOUNDS.get(metric.unit) or BOUNDS["default"]
                point.counts = [0] * (len(point.bounds) + 1)
            # the upper bound belongs to the bucket
            point.counts[bisect_left(point.bounds, value)] += 1
            point.count += 1
            point.value += value
        self._current[point.key] = point

    def drain(self) -> list[Point]:
        """The points of the period, one per series, and the period starts over."""
        # with a timeout: on SIGTERM, the app's thread may have stopped in the middle of a call, holding the lock
        if not self._lock.acquire(timeout=0.5):
            return []
        try:
            # a sum that overflowed is not a point: in JSON, it would bring down the whole request
            points = [p for p in self._current.values() if math.isfinite(p.value)]
            self._current = {}
            self._seen = {}
            if self._now() - self._known_since >= self._limits.forget_hours * 3600:
                self._known_since = self._now()
                self._known = 0
                for metric in self._metrics.values():
                    metric.series.clear()
        finally:
            self._lock.release()
        for point in points:
            point.unit = point.metric.unit
        return points

    def _find(
        self, raw_name: str, raw: Mapping[Any, Any], type: object, warnings: list[tuple[str, str]]
    ) -> Point | None:
        """The series of a call, already redacted and within the limits, or nothing."""
        limits = self._limits
        name = redact_text(raw_name.strip(), self._policy)[: limits.name_length]
        metric = self._metrics.get(name)
        if metric is None:
            if len(self._metrics) >= limits.names:
                warnings.append(
                    (
                        "metric:names",
                        f'more than {limits.names} metric names in this process: "{name[:60]}" was not sent. What '
                        "changes on every call cannot go in the name.",
                    )
                )
                return None
            metric = self._metrics[name] = _Metric(type if isinstance(type, str) and type in TYPES else "gauge")
        labels = self._labels(raw)
        key = (name, *labels.items())
        if labels and key not in metric.series:
            if len(metric.series) >= limits.series_per_metric or self._known >= limits.series:
                fate = "new ones are not sent" if metric.type == "gauge" else "new ones add up in a single series"
                warnings.append(
                    (
                        f"metric:series:{name}",
                        f'metric "{name}" went over the limit of label combinations in this process: {fate}. Remove '
                        "the label that changes on every request.",
                    )
                )
                if metric.type == "gauge":
                    return None
                labels = dict(OVERFLOW)
                key = (name, *labels.items())
            else:
                metric.series.add(key)
                self._known += 1
        return self._current.get(key) or Point(metric, name, labels, key)

    def _labels(self, raw: Mapping[Any, Any]) -> dict[str, str]:
        if not raw:
            return {}
        limits = self._limits
        # lists and objects are not labels, not even redacted; and numbers become text before redaction: a CPF
        # given as a number disappears just like one given as text
        clean = redact({k: _label(v) for k, v in raw.items() if isinstance(v, _SCALARS)}, self._policy)
        if not isinstance(clean, dict):
            return {}
        pairs = sorted(
            (name[: limits.label_name_length], str(value)[: limits.label_value_length])
            for name, value in clean.items()
            if name != ""
        )
        return dict(pairs[: limits.labels])


def _attributes(labels: dict[str, str]) -> list[dict[str, Any]]:
    return [{"key": key, "value": {"stringValue": value}} for key, value in labels.items()]


def _data_point(point: Point, start: str, end: str) -> dict[str, Any]:
    out: dict[str, Any] = {"attributes": _attributes(point.labels), "timeUnixNano": end}
    if point.type == "gauge":
        return {**out, "asDouble": point.value}
    out["startTimeUnixNano"] = start
    if point.type == "counter":
        return {**out, "asDouble": point.value}
    return {
        **out,
        "count": point.count,
        "sum": point.value,
        "bucketCounts": point.counts,
        "explicitBounds": point.bounds,
    }


def otlp_metrics(points: list[Point], start_ns: int, end_ns: int) -> list[dict[str, Any]]:
    """The points as OTLP in JSON (the ``metrics`` of a ``scopeMetrics``), grouped by name, with sums as
    deltas (``aggregationTemporality: 1``)."""
    by_name: dict[str, list[Point]] = {}
    for point in points:
        by_name.setdefault(point.name, []).append(point)
    start, end = str(start_ns), str(end_ns)
    out: list[dict[str, Any]] = []
    for name, group in by_name.items():
        first = group[0]
        entry: dict[str, Any] = {"name": name}
        if first.unit:
            entry["unit"] = first.unit
        data: dict[str, Any] = {"dataPoints": [_data_point(point, start, end) for point in group]}
        if first.type == "gauge":
            entry["gauge"] = data
        elif first.type == "counter":
            entry["sum"] = {"aggregationTemporality": 1, "isMonotonic": True, **data}
        else:
            entry["histogram"] = {"aggregationTemporality": 1, **data}
        out.append(entry)
    return out


def payload(points: list[Point], start_ns: int, end_ns: int, resource: dict[str, str], sdk: dict[str, str]) -> bytes:
    """One queue item: a ``resourceMetrics`` in JSON."""
    return dumps(
        {
            "resource": {"attributes": _attributes(resource)},
            "scopeMetrics": [{"scope": sdk, "metrics": otlp_metrics(points, start_ns, end_ns)}],
        }
    ).encode("utf-8")
