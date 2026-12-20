"""What keeps the SDK from ever taking the app down: every public call runs through here.

An error inside the SDK is swallowed and becomes a warning on stderr, at most one per minute for each
topic. The warning does not go through ``logging``, so it never comes back to Fita as a log.
"""

from __future__ import annotations

import sys
import threading
import time
from collections.abc import Callable
from typing import Any, TypeVar

from ._threads import finalizing

T = TypeVar("T")

PREFIX = "[fita]"
WARN_EVERY = 60.0


class Guard:
    """A client's warnings and the protection around its calls. ``stderr`` is for the tests: without it, the
    ``sys.stderr`` at the time of the warning is used."""

    def __init__(self, stderr: Any = None) -> None:
        self._stderr = stderr
        self._local = threading.local()
        self._warned: dict[str, float] = {}
        self._lock = _new_lock()

    def write(self, message: str) -> None:
        """One line on stderr, with the SDK's prefix."""
        try:
            out = self._stderr if self._stderr is not None else sys.stderr
            out.write(f"{PREFIX} {message}\n")
        except Exception:
            pass

    def warn(self, topic: str, message: str) -> None:
        """A warning, at most one per minute for each topic (``topic``)."""
        now = time.monotonic()
        with self._lock:
            last = self._warned.get(topic)
            if last is not None and last > now - WARN_EVERY:
                return
            self._warned[topic] = now
        self.write(message)

    def run(self, name: str, fallback: T, fn: Callable[..., T], *args: Any) -> T:
        """The result of ``fn(*args)``, or the ``fallback`` if it raises. A call to the SDK from inside
        another one (the ``__str__`` of an app object that logs) does nothing: it would loop forever."""
        if getattr(self._local, "inside", False) or finalizing():
            return fallback
        self._local.inside = True
        try:
            return fn(*args)
        except Exception as error:
            self.warn(f"internal:{name}", f"internal error in {name}, the app carries on: {error}")
            return fallback
        finally:
            self._local.inside = False

    def after_fork(self) -> None:
        """In the child of a ``fork``: the lock may have come along held by a thread that stayed in the parent."""
        self._lock = _new_lock()


def _new_lock() -> threading.RLock:
    # reentrant: measuring a request may end during a GC run, in the middle of a warning, and the __del__ of
    # an app object may call the SDK from inside it
    return threading.RLock()
