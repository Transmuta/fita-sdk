"""The SDK's threads: daemon (they do not keep the process alive) and deaf to the process's signals.

A process signal (``SIGTERM``, ``SIGINT``…) goes to any thread that does not block it. If it lands on one of
the SDK's threads, Python only runs the handler when the main thread wakes up, and a ``time.sleep`` or an
``accept`` in the app would keep sleeping. That is why the thread is created with asynchronous signals
blocked (it inherits the mask of whoever creates it), and the signal reaches the app's thread, as it would
without the SDK.
"""

from __future__ import annotations

import signal
import sys
import threading
from collections.abc import Callable

from ._uwsgi import in_master

# The signals a thread raises itself when it crashes: blocking one of them would kill the process.
_SYNCHRONOUS = {
    getattr(signal, name)
    for name in ("SIGSEGV", "SIGBUS", "SIGFPE", "SIGILL", "SIGABRT", "SIGTRAP", "SIGSYS")
    if hasattr(signal, name)
}


def _blocked() -> set[int]:
    try:
        return {s for s in signal.valid_signals() if s not in _SYNCHRONOUS}
    except Exception:
        return set()


_BLOCKED = _blocked() if hasattr(signal, "pthread_sigmask") else set()


def finalizing() -> bool:
    """The interpreter is shutting down: the other threads have already stopped, perhaps holding a lock, and no
    new one can start. What arrives here (the ``__del__`` of an app object that logs) can no longer be sent,
    and waiting for a lock or a thread would hang the process forever."""
    return sys.is_finalizing()


def start_daemon(target: Callable[[], object], name: str) -> threading.Thread:
    """Creates and starts a daemon thread without the process's signals. Raises the ``RuntimeError`` of
    interpreter shutdown, so the caller can decide, and one in the master of uWSGI (``_uwsgi``)."""
    if finalizing():
        # on 3.10 and 3.11, start() would wait forever for the thread to report that it started
        raise RuntimeError("the interpreter is shutting down")
    if in_master():
        raise RuntimeError("the workers of uWSGI start their own threads")
    thread = threading.Thread(target=target, name=name, daemon=True)
    previous = None
    if _BLOCKED:
        try:
            previous = signal.pthread_sigmask(signal.SIG_BLOCK, _BLOCKED)
        except (OSError, ValueError):
            previous = None
    try:
        thread.start()
    finally:
        if previous is not None:
            signal.pthread_sigmask(signal.SIG_SETMASK, previous)
    return thread
