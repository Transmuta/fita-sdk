"""Fita in RQ.

The simplest way is Fita's worker, which is RQ's with the error of each job going to Fita::

    rq worker -w fita.rq.Worker          # or fita.rq.SimpleWorker, the one that does not fork

If you have your own worker, the exception handler does the same::

    rq worker --exception-handler fita.rq.exception_handler
    # or Worker(queues, exception_handlers=[fita.rq.exception_handler])

A job that failed becomes an error only once, with the function name (``transaction`` and the ``rq.job`` tag),
the id and the queue. RQ runs each job in a child process that ends with ``os._exit``, without going through
``atexit``: that is why what the job gathered goes out at the end of each job (up to 2 s), and its logs are not
lost. The handler returns ``None``, and RQ's other handlers (the one that moves the job to the failed queue)
carry on as usual.

``fita.init`` has to run in the worker: in the module with the tasks, or with ``fita-run rq worker ...``. This
module only imports RQ when the app asks for the ``Worker``; the package does not depend on it.
"""

from __future__ import annotations

from typing import Any

from ._current import current_client
from ._process import EXIT_WAIT

# both workers come from the __getattr__ at the bottom
__all__ = ["SimpleWorker", "Worker", "exception_handler"]  # noqa: F822


def _job_name(job: Any) -> str | None:
    try:
        name = job.func_name
    except Exception:
        return None
    return name if isinstance(name, str) and name else None


def exception_handler(job: Any, exc_type: Any, exc_value: Any, traceback: Any) -> None:
    """RQ's exception handler: sends the job's error and lets the other handlers carry on."""
    try:
        client = current_client()
        if isinstance(exc_value, BaseException):
            name = _job_name(job)
            fields = {"job": name, "job_id": getattr(job, "id", None), "queue": getattr(job, "origin", None)}
            client._capture_unhandled(
                exc_value,
                "rq",
                fields={k: str(v) for k, v in fields.items() if v},
                tags={"rq.job": name} if name else None,
                transaction=name,
            )
        client.flush(EXIT_WAIT)
    except Exception:
        pass
    return None


class _Fita:
    """What Fita adds to the RQ worker: the exception handler and the send at the end of the job."""

    def __init__(self, *args: Any, **kwargs: Any) -> None:
        super().__init__(*args, **kwargs)
        self.push_exc_handler(exception_handler)  # type: ignore[attr-defined]

    def perform_job(self, *args: Any, **kwargs: Any) -> Any:
        try:
            return super().perform_job(*args, **kwargs)  # type: ignore[misc]
        finally:
            try:
                current_client().flush(EXIT_WAIT)
            except Exception:
                pass


def _make(name: str) -> type:
    """The RQ worker called ``name`` (``Worker`` or ``SimpleWorker``), with Fita."""
    import rq

    base = getattr(rq, name)
    return type(name, (_Fita, base), {"__module__": __name__, "__doc__": f"``rq.{name}`` with Fita."})


def __getattr__(name: str) -> Any:
    # the workers only exist once somebody asks for them: that is when RQ (which the app has) is imported
    if name in ("Worker", "SimpleWorker"):
        worker = _make(name)
        globals()[name] = worker
        return worker
    raise AttributeError(f"module {__name__!r} has no attribute {name!r}")
