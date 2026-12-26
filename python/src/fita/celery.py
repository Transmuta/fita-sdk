"""Fita in Celery: automatic, with no code.

``fita.init`` (in the Celery app's module, or through ``fita-run celery -A app worker``) connects to Celery's
signals when the app imports it:

- ``task_prerun`` and ``task_postrun``: each task has its own user, fields and breadcrumbs, and with traces on it
  becomes a span, in the trace of the request that queued it (``before_task_publish`` puts it in the message);
- ``task_failure``: a task that failed becomes an error only once, with its name (``transaction`` and the
  ``celery.task`` tag) and id. ``Retry`` is not a failure, and is not sent;
- ``after_setup_logger``: the worker replaces the ``logging`` handlers at startup, and Fita's comes back
  after that, so the logs of the tasks keep going out;
- ``worker_process_shutdown`` and ``worker_shutdown``: what is left goes out before the process ends
  (up to 2 s).

The signals only observe: the task's result, the retry and what Celery logs stay as they were. This module
only imports Celery when the app already uses it; the package does not depend on it.
"""

from __future__ import annotations

from collections.abc import Callable
from typing import TYPE_CHECKING, Any

from . import _bridge, _hooks
from ._process import EXIT_WAIT

if TYPE_CHECKING:
    from ._client import Client

__all__: list[str] = []


class _Running:
    """What a task opened, from ``task_prerun`` to ``task_postrun``."""

    __slots__ = ("active", "span", "token")

    def __init__(self, token: Any, span: Any, active: Any) -> None:
        self.token = token
        self.span = span
        self.active = active


def _queued(headers: Any = None, **kwargs: Any) -> None:
    """A task goes to the queue: its message takes the trace of whoever queued it."""
    if isinstance(headers, dict):
        for name, value in (_bridge.traced(lambda t: t.inject("celery")) or {}).items():
            headers.setdefault(name, value)


def _name(task: Any) -> str | None:
    name = getattr(task, "name", None)
    return name if isinstance(name, str) else None


def _connect(client: Client, signals: Any) -> Callable[[], None]:
    """Connects to Celery's signals: called by ``fita.init`` when the app imports Celery."""

    running: dict[str, _Running] = {}

    def starting(task_id: Any = None, task: Any = None, **kwargs: Any) -> None:
        try:
            if not client._enabled:
                return
            # a task that runs right there (`task_always_eager`) stays inside the request
            token = client._enter_request(None) if client._scopes.context is None else None
            request = getattr(task, "request", None)
            carrier = {
                name: value
                for name in ("traceparent", "tracestate", "baggage")
                if isinstance(value := getattr(request, name, None), str)
            }
            attributes = {"messaging.message.id": str(task_id)}
            span = _bridge.traced(lambda t: t.start_job(_name(task) or "task", "celery", attributes, carrier))
            active = _bridge.traced(lambda t: t.enter_span(span)) if span is not None else None
            running[str(task_id)] = _Running(token, span, active)
        except Exception:
            pass

    def ended(task_id: Any = None, **kwargs: Any) -> None:
        try:
            task = running.pop(str(task_id), None)
            if task is None:
                return
            if task.span is not None:
                _bridge.traced(lambda t: t.leave_span(task.active))
                _bridge.traced(lambda t: t.end_span(task.span, None))
            client._exit_request(task.token)
        except Exception:
            pass

    def failed(sender: Any = None, task_id: Any = None, exception: Any = None, **kwargs: Any) -> None:
        try:
            if not isinstance(exception, BaseException):
                return
            name = _name(sender)
            fields = {"task": name, "task_id": str(task_id) if task_id is not None else None}
            sent = client._capture_unhandled(
                exception,
                "celery",
                fields={k: v for k, v in fields.items() if v},
                tags={"celery.task": name} if name else None,
                transaction=name,
            )
            if sent is None:
                # the error stays home (`capture_uncaught=False`), and the span still says it failed
                _bridge.traced(lambda t: t.on_error(exception))
        except Exception:
            pass

    def logging_ready(**kwargs: Any) -> None:
        try:
            if client._logging_hook is not None:
                client._logging_hook.ensure()
        except Exception:
            pass

    def ending(**kwargs: Any) -> None:
        try:
            client.flush(EXIT_WAIT)
        except Exception:
            pass

    return _hooks.connect_signals(
        (signals.before_task_publish, _queued),
        (signals.task_prerun, starting),
        (signals.task_postrun, ended),
        (signals.task_failure, failed),
        (signals.after_setup_logger, logging_ready),
        (signals.worker_process_shutdown, ending),
        (signals.worker_shutdown, ending),
    )
