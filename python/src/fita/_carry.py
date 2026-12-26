"""The user, the fields and the breadcrumbs in the threads the app starts. ``asyncio`` copies the context to each
task by itself; a ``threading.Thread`` and a ``ThreadPoolExecutor`` start from an empty one, so an email sent in a
thread would log without the user of the request that asked for it.

A thread started inside a request keeps what was around it for as long as it lives, as in OpenTelemetry and in
Sentry. In a pool it is per task, because the pool's threads serve everybody.
"""

from __future__ import annotations

import concurrent.futures
import functools
import threading
from collections.abc import Callable
from typing import Any

# Takes what is around now. What comes back runs a function with it around, on another thread.
Take = Callable[[], "Callable[[Callable[[], Any]], Any] | None"]

_local = threading.local()


def _taken(take: Take) -> Callable[[Callable[[], Any]], Any] | None:
    try:
        return take()
    except Exception:
        return None


def install(take: Take) -> Callable[[], None]:
    """Turns it on. Returns the function that turns it off."""
    thread: Any = threading.Thread
    pool: Any = concurrent.futures.ThreadPoolExecutor
    start, submit = thread.start, pool.submit

    @functools.wraps(start)
    def carrying_start(self: Any) -> None:
        around = None if getattr(_local, "pool", False) else _taken(take)
        if around is not None:
            run = self.run

            def carried() -> None:
                # from here on the thread is as the app made it
                self.__dict__.pop("run", None)
                around(run)

            self.run = carried
        start(self)

    @functools.wraps(submit)
    def carrying_submit(self: Any, fn: Any, /, *args: Any, **kwargs: Any) -> Any:
        around = _taken(take)
        # the pool may start a thread now, and that one is nobody's
        before, _local.pool = getattr(_local, "pool", False), True
        try:
            if around is None:
                return submit(self, fn, *args, **kwargs)
            return submit(self, lambda: around(lambda: fn(*args, **kwargs)))
        finally:
            _local.pool = before

    thread.start, pool.submit = carrying_start, carrying_submit

    def undo() -> None:
        # if another library wrapped ours, the function stays, and does nothing: `take` has nothing to give
        if thread.start is carrying_start:
            thread.start = start
        if pool.submit is carrying_submit:
            pool.submit = submit

    return undo
