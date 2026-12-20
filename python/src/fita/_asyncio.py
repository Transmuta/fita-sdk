"""The errors of ``asyncio`` tasks: what reaches the loop's exception handler.

A task that fails with nobody awaiting it (``asyncio.create_task`` without ``await``), a loop callback
that raises: ``asyncio`` hands it to the loop's exception handler, which by default only writes to
stderr. The SDK sends the error and lets the handler carry on as before: the app's, if it set one, or the
default. Nothing is swallowed, and the order does not change.

On the standard library's loops, the SDK wraps ``call_exception_handler`` on the base class, which covers
every loop, including the ones ``asyncio.run`` creates after ``fita.init``. On a third-party loop
(``uvloop``), the ASGI integrations chain the handler on the running loop, on the first request
(``on_loop``).
"""

from __future__ import annotations

import asyncio
import asyncio.base_events
import sys
import weakref
from collections.abc import Callable
from typing import Any

Capture = Callable[[BaseException], object]

_capture: Capture | None = None
_original: Any = None
_seen: weakref.WeakSet[Any] = weakref.WeakSet()


def _report(context: Any) -> None:
    capture = _capture
    if capture is None:
        return
    try:
        error = context.get("exception") if isinstance(context, dict) else None
        if isinstance(error, BaseException) and not isinstance(
            error, (asyncio.CancelledError, KeyboardInterrupt, SystemExit, GeneratorExit)
        ):
            capture(error)
    except Exception:
        pass


def install(capture: Capture, base_events: Any = None) -> Callable[[], None]:
    """Turns on sending for the standard library's loops. Returns the function that turns it off.
    ``base_events`` is the ``asyncio.base_events`` module that has just loaded: in the middle of the app's
    ``import asyncio``, it is not an attribute of the package yet."""
    global _capture, _original
    _capture = capture
    module = base_events if base_events is not None else sys.modules["asyncio.base_events"]
    base = module.BaseEventLoop
    if _original is None:
        original = base.call_exception_handler

        def call_exception_handler(self: Any, context: Any) -> None:
            _report(context)
            return original(self, context)  # type: ignore[no-any-return]

        call_exception_handler.__wrapped__ = original  # type: ignore[attr-defined]
        call_exception_handler.__doc__ = original.__doc__
        base.call_exception_handler = call_exception_handler
        _original = (original, call_exception_handler)

    def uninstall() -> None:
        global _capture, _original
        if _capture is capture:
            _capture = None
        if _original is not None and base.call_exception_handler is _original[1]:
            base.call_exception_handler = _original[0]
            _original = None

    return uninstall


def on_loop() -> None:
    """On the running loop, if it is not from the standard library (``uvloop``): chains the exception
    handler, once per loop. The app's handler is still called afterwards."""
    if _capture is None:
        return
    try:
        loop = asyncio.get_running_loop()
    except RuntimeError:
        return
    try:
        if isinstance(loop, asyncio.base_events.BaseEventLoop) or loop in _seen:
            return
        _seen.add(loop)
    except TypeError:
        return
    previous = loop.get_exception_handler()

    def handler(loop: Any, context: Any) -> None:
        _report(context)
        if previous is not None:
            previous(loop, context)
        else:
            loop.default_exception_handler(context)

    loop.set_exception_handler(handler)
