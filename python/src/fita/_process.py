"""The app's process: the error nobody handled, the end and ``SIGTERM``.

The process ends as it would without the SDK: the same text on stderr, the same exit code, the same signal.
The SDK only waits for its data to be sent, up to ``EXIT_WAIT`` seconds in total. Each function here hooks one
thing and returns the function that unhooks it.
"""

from __future__ import annotations

import atexit
import signal
import sys
import threading
from collections.abc import Callable
from typing import Any

from ._threads import start_daemon

# how long the end of the process (or of a Celery or RQ task) waits for Fita, in seconds
EXIT_WAIT = 2.0

Undo = Callable[[], None]


def hook_uncaught(capture: Callable[[BaseException | None, str], object], flush: Callable[[], object]) -> Undo:
    """The unhandled error of the process and of its threads. ``capture`` gets the error and where it came
    from; ``flush`` waits for the one that will end the process to be sent."""
    previous = sys.excepthook
    previous_thread = threading.excepthook

    def excepthook(kind: type[BaseException], value: BaseException, tb: Any) -> None:
        # Sends it, writes what Python would write and waits for the send; Python itself exits with 1 after
        # this, just as it would without the SDK.
        if not (isinstance(kind, type) and issubclass(kind, KeyboardInterrupt)):
            capture(value, "excepthook")
        try:
            previous(kind, value, tb)
        except Exception:
            pass
        flush()

    def thread_excepthook(args: Any) -> None:
        if args.exc_type is not None and not issubclass(args.exc_type, SystemExit):
            capture(args.exc_value, "threading")
        previous_thread(args)

    sys.excepthook = excepthook
    threading.excepthook = thread_excepthook

    def undo() -> None:
        # if another library put its own on top, ours stays: removing ours would remove theirs
        if sys.excepthook is excepthook:
            sys.excepthook = previous
        if threading.excepthook is thread_excepthook:
            threading.excepthook = previous_thread

    return undo


def hook_exit(flush: Callable[[], object]) -> Undo:
    """The normal end of the process (``atexit``)."""
    atexit.register(flush)
    return lambda: atexit.unregister(flush)


def hook_child_exit(flush: Callable[[], object], util: Any) -> Undo:
    """The end of a ``multiprocessing`` child (``Process``, ``Pool``, ``ProcessPoolExecutor``), which leaves without
    going through ``atexit``. The child forgets the finalizers of the parent, so each one registers its own."""

    class Child:
        pass

    child = Child()

    def register(_: object) -> None:
        # negative: after the child's own finalizers, which may still log
        util.Finalize(None, flush, exitpriority=-100)

    # `multiprocessing` holds only a weak reference to it: letting go is what undoes
    kept = [child]
    util.register_after_fork(child, register)
    return kept.clear


def hook_sigterm(flush: Callable[[], object]) -> Undo:
    """``SIGTERM``, only when the app has no handler: then the signal is ours, we wait for the send and raise
    it again, so the process ends as it would without the SDK. With an app handler, the app decides."""

    def nothing() -> None:
        pass

    if threading.current_thread() is not threading.main_thread() or not hasattr(signal, "SIGTERM"):
        return nothing

    def on_sigterm(signum: int, frame: Any) -> None:
        try:
            signal.signal(signal.SIGTERM, signal.SIG_DFL)
            # on another thread: the signal may have stopped this one in the middle of an SDK call, and a call
            # from inside another one does nothing (``Guard.run``)
            start_daemon(flush, "fita-sigterm").join(EXIT_WAIT + 0.5)
        except Exception:
            pass
        signal.raise_signal(signal.SIGTERM)

    try:
        if signal.getsignal(signal.SIGTERM) is not signal.SIG_DFL:
            return nothing
        signal.signal(signal.SIGTERM, on_sigterm)
    except Exception:
        return nothing

    def undo() -> None:
        if signal.getsignal(signal.SIGTERM) is on_sigterm:
            signal.signal(signal.SIGTERM, signal.SIG_DFL)

    return undo
