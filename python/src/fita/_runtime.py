"""The process metrics, with OpenTelemetry's names: CPU, memory, threads and GC collections. Only what the
standard library already measures, read once per send.

The machine's (``system.*``) are left out: inside a container, the process sees the host's CPU and memory,
and every app would send the whole machine's numbers as if they were its own. Sending those is the job of the
collector, which runs on the machine.
"""

from __future__ import annotations

import gc
import os
import threading
import time
from collections.abc import Callable

# where the process is a function that freezes between calls, and each instance has its own machine name
_SERVERLESS = ("AWS_LAMBDA_FUNCTION_NAME", "VERCEL", "K_SERVICE", "FUNCTIONS_WORKER_RUNTIME", "NETLIFY")

# (name, value, labels, type, unit)
Record = Callable[[str, float, "dict[str, str] | None", str, str], None]


def serverless() -> bool:
    """Is the process a serverless function (Lambda, Vercel…)?"""
    return any(os.environ.get(name, "").strip() for name in _SERVERLESS)


def _read(path: str) -> str:
    with open(path, encoding="ascii") as file:
        return file.read()


def _affinity() -> int:
    try:
        return len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        return os.cpu_count() or 1


def cores() -> int:
    """How many cores the process can use: the ones the system allows, and the container's CPU limit."""
    available = _affinity()
    try:
        quota, period = _read("/sys/fs/cgroup/cpu.max").split()
        if quota != "max":
            available = min(available, max(1, int(quota) // int(period)))
    except (OSError, ValueError, ZeroDivisionError):
        pass
    return max(1, available)


def memory() -> int | None:
    """Resident memory, in bytes. The standard library only provides it on Linux: ``resource`` gives the peak,
    which never goes down."""
    try:
        return int(_read("/proc/self/statm").split()[1]) * os.sysconf("SC_PAGE_SIZE")
    except (OSError, ValueError, IndexError, AttributeError):
        return None


def _collections() -> list[int]:
    return [int(generation.get("collections", 0)) for generation in gc.get_stats()]


class Runtime:
    """Starts measuring when created: what had already added up (CPU, collections) does not count."""

    def __init__(self) -> None:
        self._cpu = time.process_time()
        self._at = time.monotonic()
        self._collections = _collections()

    def read(self, record: Record) -> None:
        """One reading: gauges are the current value; CPU and collections are counted since the last one."""
        now, cpu = time.monotonic(), time.process_time()
        elapsed = now - self._at
        if elapsed > 0:
            share = (cpu - self._cpu) / elapsed / cores()
            record("process.cpu.utilization", min(1.0, max(0.0, share)), None, "gauge", "1")
        self._cpu, self._at = cpu, now
        rss = memory()
        if rss is not None:
            record("process.memory.usage", rss, None, "gauge", "By")
        record("process.thread.count", threading.active_count(), None, "gauge", "{thread}")
        before, self._collections = self._collections, _collections()
        for generation, (old, new) in enumerate(zip(before, self._collections, strict=False)):
            if new > old:
                record("cpython.gc.collections", new - old, {"generation": str(generation)}, "counter", "{collection}")
