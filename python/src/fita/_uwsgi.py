"""uWSGI, which loads the app in the master and copies it into each worker with a ``fork`` of its own, in C.

A thread running in the master at that moment leaves the worker without the interpreter's lock or with a module's
lock taken, and the worker never answers a request. So in the master the SDK starts no thread, and each worker starts
its own as it is born. The ``uwsgi`` module only exists inside uWSGI.
"""

from __future__ import annotations

import sys
from collections.abc import Callable
from typing import Any

from ._hooks import when_imported

NO_THREADS = (
    "uWSGI runs without threads, and the SDK sends in the background: nothing would go to Fita. Turn on "
    "`enable-threads` in uWSGI."
)


def _module() -> Any:
    found = sys.modules.get("uwsgi")
    return found if callable(getattr(found, "worker_id", None)) else None


def in_master() -> bool:
    """The app is being loaded in the master, before the workers exist. (With ``lazy-apps``, each worker loads it.)"""
    uwsgi = _module()
    if uwsgi is None:
        return False
    try:
        mule = getattr(uwsgi, "mule_id", None)
        return uwsgi.worker_id() == 0 and not (mule() if callable(mule) else 0)
    except Exception:
        return False


def without_threads() -> bool:
    """uWSGI does not let Python's threads run, unless it is told to."""
    options = getattr(_module(), "opt", None)
    if not isinstance(options, dict):
        return False
    names = {name.decode("latin-1") if isinstance(name, bytes) else name for name in options}
    return not names & {"enable-threads", "threads"}


def first_worker() -> bool:
    """The first worker, in its first life: what the master had queued goes out through it, and only once."""
    uwsgi = _module()
    if uwsgi is None:
        return False
    try:
        return bool(uwsgi.worker_id() == 1 and uwsgi.workers()[0]["respawn_count"] <= 1)
    except Exception:
        return False


def on_worker(start: Callable[[], None]) -> None:
    """Calls ``start`` in each worker as it is born, after what the app had put there."""
    uwsgi = _module()
    if uwsgi is None:
        return
    previous = getattr(uwsgi, "post_fork_hook", None)

    def born() -> None:
        try:
            if callable(previous):
                previous()
        finally:
            start()

    uwsgi.post_fork_hook = born
    # uWSGI's own decorators, when the app imports them after this, put their hook in place of this one
    when_imported("uwsgidecorators", lambda module: module.postfork_chain.append(start))
