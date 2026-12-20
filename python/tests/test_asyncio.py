"""The errors of ``asyncio`` tasks: they go to Fita, and the loop's exception handler (the app's, or the
default one) is still called."""

from __future__ import annotations

import asyncio
import contextlib
import gc
import io
import unittest
from typing import Any
from unittest import mock

from fita import _requests

from .support import Integration


class Asyncio(Integration):
    def test_the_task_nobody_awaited_goes_and_the_app_handler_still_runs(self) -> None:
        seen: list[Any] = []

        async def fail() -> None:
            raise LookupError("forgotten task")

        async def main() -> None:
            loop = asyncio.get_running_loop()
            loop.set_exception_handler(lambda loop, context: seen.append(context.get("exception")))
            task = asyncio.create_task(fail())
            await asyncio.sleep(0.01)
            del task
            gc.collect()

        asyncio.run(main())
        gc.collect()
        [event] = self.errors(1)
        self.assertEqual(event["exception"]["values"][-1]["value"], "forgotten task")
        self.assertEqual(event["exception"]["values"][-1]["mechanism"], {"type": "asyncio", "handled": False})
        self.assertEqual([type(e).__name__ for e in seen], ["LookupError"])

    def test_without_an_app_handler_the_default_one_still_writes(self) -> None:
        def callback() -> None:
            raise ValueError("loop callback")

        async def main() -> None:
            asyncio.get_running_loop().call_soon(callback)
            await asyncio.sleep(0.01)

        stderr = io.StringIO()
        with contextlib.redirect_stderr(stderr):
            asyncio.run(main())
        [event] = self.errors(1)
        self.assertEqual(event["exception"]["values"][-1]["value"], "loop callback")

    def test_cancelled_is_not_an_error_and_close_unhooks(self) -> None:
        async def main() -> None:
            task = asyncio.create_task(asyncio.sleep(10))
            await asyncio.sleep(0)
            task.cancel()
            with contextlib.suppress(asyncio.CancelledError):
                await task

        asyncio.run(main())
        self.assertEqual(self.errors(), [])
        self.client.close(0.5)
        self.assertFalse(hasattr(asyncio.base_events.BaseEventLoop.call_exception_handler, "__wrapped__"))


class OutsideLoop:
    """A loop that is not from the standard library, like ``uvloop``: only what the SDK uses of it."""

    def __init__(self, handler: Any = None) -> None:
        self.handler = handler
        self.default: list[Any] = []

    def get_exception_handler(self) -> Any:
        return self.handler

    def set_exception_handler(self, handler: Any) -> None:
        self.handler = handler

    def default_exception_handler(self, context: Any) -> None:
        self.default.append(context)


class AnotherLoop(Integration):
    def on(self, loop: Any) -> None:
        """A request served by this loop."""
        with mock.patch.object(asyncio, "get_running_loop", return_value=loop):
            _requests.watch_loop()

    def test_the_error_goes_once_and_the_app_handler_still_runs(self) -> None:
        seen: list[Any] = []
        loop = OutsideLoop(lambda loop, context: seen.append(context))
        # every request goes through here, and there is only one handler
        self.on(loop)
        self.on(loop)
        context = {"exception": LookupError("forgotten task")}
        loop.handler(loop, context)
        [event] = self.errors(1)
        self.assertEqual(event["exception"]["values"][-1]["mechanism"]["type"], "asyncio")
        self.assertEqual(seen, [context])

    def test_without_an_app_handler_the_default_one_runs(self) -> None:
        loop = OutsideLoop()
        self.on(loop)
        for context in ({"message": "no error"}, {"exception": asyncio.CancelledError()}, None):
            loop.handler(loop, context)
        self.assertEqual(len(loop.default), 3)
        self.assertEqual(self.errors(), [])

    def test_outside_a_loop_or_with_one_that_breaks_the_request_goes_on(self) -> None:
        _requests.watch_loop()

        class Broken(OutsideLoop):
            def get_exception_handler(self) -> Any:
                raise RuntimeError("another version")

        self.on(Broken())

        class NotWeak:
            __slots__ = ()

        self.on(NotWeak())

    def test_after_close_the_loop_is_left_alone(self) -> None:
        kept = OutsideLoop()
        self.on(kept)
        self.client.close(0.5)
        kept.handler(kept, {"exception": LookupError("late")})
        self.assertEqual(len(kept.default), 1)
        self.assertEqual(self.ingest.at("/api/1/envelope/"), [])
        loop = OutsideLoop()
        self.on(loop)
        self.assertIsNone(loop.handler)


if __name__ == "__main__":
    unittest.main()
