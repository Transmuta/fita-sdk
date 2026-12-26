"""What opens before some of the app's code and closes after it: a user, fields, a span, a heartbeat.

The same object works as a block (``with`` and ``async with``) and as a decorator. As a decorator, each call opens
a block of its own, which lasts until the function really ends: a coroutine is followed until it is awaited to the
end, a task or future until it is done, and a generator is only inside the block while its own code runs, never
while whoever consumes it does.
"""

from __future__ import annotations

import functools
import inspect
from collections.abc import AsyncGenerator, Awaitable, Callable, Generator
from typing import Any, Literal, TypeVar

F = TypeVar("F", bound=Callable[..., Any])


class Block:
    """One thing that opens and closes. The subclasses fill in ``_open``, ``_activate``, ``_deactivate`` and
    ``_close``; an error of theirs never reaches the app."""

    def __init__(self) -> None:
        # one per `with` in progress: the same object may be used again, even inside itself
        self._entered: list[tuple[Block, Any]] = []

    # ----- what each kind of block does -----

    def _again(self) -> Block:
        """A new block, equal to this one before it opened."""
        raise NotImplementedError

    def _open(self) -> None:
        """Runs once, before everything."""

    def _activate(self) -> Any:
        """Makes the block the current one. Returns what ``_deactivate`` needs."""

    def _deactivate(self, token: Any) -> None:
        """Leaves what was current before."""

    def _close(self, error: BaseException | None) -> None:
        """Runs once, at the end, still inside the block. ``error`` is what left it."""

    # ----- the block -----

    def _start(self) -> Any:
        _quietly(self._open)
        return _quietly(self._activate)

    def _finish(self, token: Any, error: BaseException | None) -> None:
        _quietly(self._close, error)
        _quietly(self._deactivate, token)

    def __enter__(self) -> None:
        block = self._again()
        self._entered.append((block, block._start()))

    def __exit__(self, kind: object, error: BaseException | None, tb: object) -> Literal[False]:
        if self._entered:
            block, token = self._entered.pop()
            block._finish(token, error)
        return False

    async def __aenter__(self) -> None:
        self.__enter__()

    async def __aexit__(self, kind: object, error: BaseException | None, tb: object) -> Literal[False]:
        return self.__exit__(kind, error, tb)

    # ----- the decorator -----

    def __call__(self, fn: F) -> F:
        """The function with each call inside a block of its own."""
        run: Any
        if inspect.iscoroutinefunction(fn):

            async def run(*args: Any, **kwargs: Any) -> Any:
                return await self._again()._await(fn(*args, **kwargs))

        elif inspect.isasyncgenfunction(fn):
            run = self._async_generator(fn)

        elif inspect.isgeneratorfunction(fn):

            def run(*args: Any, **kwargs: Any) -> Any:
                return (yield from self._again()._drive(fn(*args, **kwargs)))

        else:

            def run(*args: Any, **kwargs: Any) -> Any:
                return self._again()._call(fn, args, kwargs)

        functools.update_wrapper(run, fn)
        return run  # type: ignore[no-any-return]

    def _call(self, fn: Callable[..., Any], args: Any, kwargs: Any) -> Any:
        token = self._start()
        try:
            result = fn(*args, **kwargs)
        except BaseException as error:
            self._finish(token, error)
            raise
        if inspect.iscoroutine(result):
            _quietly(self._deactivate, token)
            return self._await(result, opened=True)
        if _is_future(result):
            _quietly(self._deactivate, token)
            result.add_done_callback(lambda done: _quietly(self._close, _error_of(done)))
            return result
        self._finish(token, None)
        return result

    async def _await(self, work: Awaitable[Any], opened: bool = False) -> Any:
        token = _quietly(self._activate) if opened else self._start()
        try:
            result = await work
        except BaseException as error:
            self._finish(token, error)
            raise
        self._finish(token, None)
        return result

    def _drive(self, source: Generator[Any, Any, Any]) -> Generator[Any, Any, Any]:
        _quietly(self._open)
        step: Callable[..., Any] = source.send
        value: Any = None
        while True:
            token = _quietly(self._activate)
            try:
                item = step(value)
            except StopIteration as stop:
                self._finish(token, None)
                return stop.value
            except BaseException as error:
                self._finish(token, None if isinstance(error, GeneratorExit) else error)
                raise
            _quietly(self._deactivate, token)
            try:
                step, value = source.send, (yield item)
            except BaseException as error:
                # what the consumer throws in (or its giving up) is the generator's to handle
                step, value = source.throw, error

    def _async_generator(self, fn: Callable[..., Any]) -> Callable[..., AsyncGenerator[Any, Any]]:
        async def run(*args: Any, **kwargs: Any) -> AsyncGenerator[Any, Any]:
            block = self._again()
            source = fn(*args, **kwargs)
            _quietly(block._open)
            step: Callable[..., Any] = source.asend
            value: Any = None
            while True:
                token = _quietly(block._activate)
                try:
                    item = await step(value)
                except StopAsyncIteration:
                    block._finish(token, None)
                    return
                except BaseException as error:
                    block._finish(token, None if isinstance(error, GeneratorExit) else error)
                    raise
                _quietly(block._deactivate, token)
                try:
                    step, value = source.asend, (yield item)
                except BaseException as error:
                    step, value = source.athrow, error

        return run


def _quietly(fn: Callable[..., Any], *args: Any) -> Any:
    try:
        return fn(*args)
    except Exception:
        return None


def _is_future(value: object) -> bool:
    """A task or a future, of ``asyncio`` or of a pool of threads."""
    return callable(getattr(type(value), "add_done_callback", None)) and hasattr(value, "_exception")


def _error_of(done: Any) -> BaseException | None:
    """How a future ended. ``exception()`` would count as the app having seen the error, and Python would no longer
    warn about one nobody handled."""
    if done.cancelled():
        import asyncio

        return asyncio.CancelledError()
    error = done._exception
    return error if isinstance(error, BaseException) else None
