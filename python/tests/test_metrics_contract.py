"""The metrics contract (``contract/metrics.json``), case by case, on the aggregator that ``fita.metric`` and
the automatic metrics use."""

from __future__ import annotations

import json
import unittest
from typing import Any

from fita._metrics import BOUNDS, INTERVAL, LIMITS, Aggregator, Limits, Point, metrics_mode, request_labels
from fita._redact import make_policy

from .test_contract import cases, read

METRICS = read("metrics.json")


def _shape(self: unittest.TestCase, point: Point) -> dict[str, Any]:
    """The point in the contract's format, leaving out the empty buckets."""
    base = {"name": point.name, "type": point.type, "unit": point.unit, "labels": point.labels}
    if point.type != "histogram":
        return {**base, "value": point.value}
    self.assertEqual(list(point.bounds), METRICS["bounds"].get(point.unit, METRICS["bounds"]["default"]))
    self.assertEqual(len(point.counts), len(point.bounds) + 1)
    return {
        **base,
        "count": point.count,
        "sum": point.value,
        "buckets": {str(i): n for i, n in enumerate(point.counts) if n},
    }


def _ordered(points: list[dict[str, Any]]) -> list[dict[str, Any]]:
    return sorted(points, key=lambda p: json.dumps([p["name"], sorted(p["labels"].items())]))


class MetricsContract(unittest.TestCase):
    """The aggregator: the limits, the buckets, what is on and what goes out on each send."""

    def test_the_interval_the_limits_and_the_bounds(self) -> None:
        self.assertEqual(INTERVAL, METRICS["interval_seconds"])
        self.assertEqual(LIMITS._asdict(), METRICS["limits"])
        self.assertEqual({unit: list(b) for unit, b in BOUNDS.items()}, METRICS["bounds"])


def _check_aggregate(self: unittest.TestCase, c: dict[str, Any]) -> None:
    metrics = Aggregator(
        make_policy(), lambda topic, message: None, Limits(**{**METRICS["limits"], **c.get("limits", {})})
    )
    sent = []
    for call in c["calls"]:
        if "send" in call:
            sent.append([_shape(self, p) for p in metrics.drain()])
        else:
            metrics.record(call["name"], call["value"], call.get("labels"), call.get("type"), call.get("unit"))
    if len(sent) < len(c["expected"]):
        sent.append([_shape(self, p) for p in metrics.drain()])
    self.assertEqual([_ordered(s) for s in sent], [_ordered(e) for e in c["expected"]])


cases(
    MetricsContract,
    "mode",
    METRICS["mode"],
    lambda c: json.dumps(c, ensure_ascii=False),
    lambda self, c: self.assertEqual(
        metrics_mode(c.get("option"), c.get("env"), c.get("public_key", False), lambda message: None), c["expected"]
    ),
)
cases(MetricsContract, "aggregate", METRICS["aggregate"], lambda c: c["name"], _check_aggregate)
cases(
    MetricsContract,
    "request",
    METRICS["requests"],
    lambda c: c["name"],
    lambda self, c: self.assertEqual(
        request_labels(c["request"].get("method"), c["request"].get("route"), c["request"].get("status")), c["expected"]
    ),
)


if __name__ == "__main__":
    unittest.main()
