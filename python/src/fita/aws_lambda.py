"""Fita in AWS Lambda: a wrapper for the handler.

::

    import fita
    from fita.aws_lambda import wrap_handler

    fita.init()

    @wrap_handler
    def handler(event, context):
        ...

Lambda freezes the process as soon as the handler returns, and what was in the queue would wait for the next
invocation, or be lost. Here each invocation is a request of its own (its user, fields and breadcrumbs), the error
that escapes it goes to Fita and on to Lambda, and what is in the queue is sent before the answer, for up to 2 s.
"""

from __future__ import annotations

import functools
from collections.abc import Callable
from typing import Any, TypeVar

from ._current import current_client
from ._process import EXIT_WAIT

__all__ = ["wrap_handler"]

F = TypeVar("F", bound=Callable[..., Any])


def wrap_handler(handler: F) -> F:
    """The handler with Fita around each invocation."""

    @functools.wraps(handler)
    def wrapped(event: Any, context: Any, *args: Any, **kwargs: Any) -> Any:
        client = current_client()
        token = client._enter_request(None)
        error: BaseException | None = None
        try:
            return handler(event, context, *args, **kwargs)
        except BaseException as e:
            error = e
            if isinstance(e, Exception):
                name = getattr(context, "function_name", None)
                client._capture_unhandled(e, "aws-lambda", transaction=name if isinstance(name, str) else None)
            raise
        finally:
            client._exit_request(token, error)
            client.flush(EXIT_WAIT)

    return wrapped  # type: ignore[return-value]
