"""Fita in Celery: automatic, with no code.

``fita.init`` (in the Celery app's module, or through ``fita-run celery -A app worker``) connects to Celery's
signals when the app imports it:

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

from . import _hooks
from ._process import EXIT_WAIT

if TYPE_CHECKING:
    from ._client import Client

__all__: list[str] = []


def _connect(client: Client, signals: Any) -> Callable[[], None]:
    """Connects to Celery's signals: called by ``fita.init`` when the app imports Celery."""

    def failed(sender: Any = None, task_id: Any = None, exception: Any = None, **kwargs: Any) -> None:
        try:
            if not isinstance(exception, BaseException):
                return
            name = getattr(sender, "name", None)
            name = name if isinstance(name, str) else None
            fields = {"task": name, "task_id": str(task_id) if task_id is not None else None}
            client._capture_unhandled(
                exception,
                "celery",
                fields={k: v for k, v in fields.items() if v},
                tags={"celery.task": name} if name else None,
                transaction=name,
            )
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
        (signals.task_failure, failed),
        (signals.after_setup_logger, logging_ready),
        (signals.worker_process_shutdown, ending),
        (signals.worker_shutdown, ending),
    )
