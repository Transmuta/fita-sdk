"""How the cost of a search is measured (``contract/driver_text.json``, ``cost_growth``): by how the time grows with the
text, so that a slow machine passes and a quadratic rule does not."""

from __future__ import annotations

import math
import time
from collections.abc import Callable
from typing import Any


def build(pieces: list[Any]) -> str:
    return "".join(text * times for text, times in pieces)


def _time_of(run: Callable[[], object], tries: int) -> float:
    """The milliseconds of one run, as the best of ``tries``, each with enough runs for the clock to see."""
    best = math.inf
    for _ in range(tries):
        runs, took = 0, 0.0
        started = time.perf_counter()
        while took < 1:
            run()
            runs += 1
            took = (time.perf_counter() - started) * 1000
        best = min(best, took / runs)
    return best


def growth_of(run: Callable[[str], object], pieces: list[Any], growth: dict[str, Any]) -> float:
    """How many times longer the whole text takes than one with a ``part`` of its repetitions."""
    whole = build(pieces)
    small = build([[text, max(1, times // growth["part"])] for text, times in pieces])
    ratio = math.inf
    for _ in range(growth["tries"]):
        few = _time_of(lambda: run(small), growth["tries"])
        every = _time_of(lambda: run(whole), growth["tries"])
        if every >= growth["max_ms"]:
            raise AssertionError(f"{every:.0f} ms: the search hangs")
        ratio = min(ratio, every / few)
        if ratio <= growth["max_ratio"]:
            break
    return ratio
