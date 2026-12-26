"""Fita in RQ.

The simplest way is Fita's worker, which is RQ's with the error of each job going to Fita::

    rq worker -w fita.rq.Worker          # or fita.rq.SimpleWorker, the one that does not fork

If you have your own worker, the exception handler does the same::

    rq worker --exception-handler fita.rq.exception_handler
    # or Worker(queues, exception_handlers=[fita.rq.exception_handler])

A job that failed becomes an error only once, with the function name (``transaction`` and the ``rq.job`` tag),
the id and the queue. RQ runs each job in a child process that ends with ``os._exit``, without going through
``atexit``: that is why what the job gathered goes out at the end of each job (up to 2 s), and its logs are
not lost. With Fita's worker, each job also has its own user, fields and breadcrumbs, and with traces on it
becomes a span, in the trace of the request that queued it (which goes in ``job.meta``). The handler returns
``None``, and RQ's other handlers (the one that moves the job to the failed queue) carry on as usual.

``fita.init`` has to run in the worker: in the module with the tasks, or with ``fita-run rq worker ...``. This
module only imports RQ when the app asks for the ``Worker``; the package does not depend on it.
"""

from __future__ import annotations

from collections.abc import Callable
from typing import TYPE_CHECKING, Any

from . import _bridge
from ._current import current_client
from ._process import EXIT_WAIT

if TYPE_CHECKING:
    from ._client import Client

# where the job keeps the trace of whoever queued it, in ``job.meta``
_TRACE = "fita_trace"

# both workers come from the __getattr__ at the bottom
__all__ = ["SimpleWorker", "Worker", "exception_handler"]  # noqa: F822


def _job_name(job: Any) -> str | None:
    try:
        name = job.func_name
    except Exception:
        return None
    return name if isinstance(name, str) and name else None


def _connect(client: Client, module: Any) -> Callable[[], None]:
    """Every job the app creates takes the trace it was created in: called by ``fita.init`` when the app imports
    RQ, which has no signals."""
    job = module.Job
    original = job.__dict__["create"]

    def create(cls: Any, *args: Any, **kwargs: Any) -> Any:
        created = original.__func__(cls, *args, **kwargs)
        carrier = _bridge.traced(lambda t: t.inject("rq"))
        if carrier and client._enabled:
            try:
                created.meta = {**(created.meta or {}), _TRACE: carrier}
            except Exception:
                pass
        return created

    create.__doc__ = original.__func__.__doc__
    wrapper = classmethod(create)
    job.create = wrapper

    def undo() -> None:
        if job.__dict__.get("create") is wrapper:
            job.create = original

    return undo


def exception_handler(job: Any, exc_type: Any, exc_value: Any, traceback: Any) -> None:
    """RQ's exception handler: sends the job's error and lets the other handlers carry on."""
    try:
        client = current_client()
        if isinstance(exc_value, BaseException):
            name = _job_name(job)
            fields = {"job": name, "job_id": getattr(job, "id", None), "queue": getattr(job, "origin", None)}
            sent = client._capture_unhandled(
                exc_value,
                "rq",
                fields={k: str(v) for k, v in fields.items() if v},
                tags={"rq.job": name} if name else None,
                transaction=name,
            )
            if sent is None:
                # the error stays home (`capture_uncaught=False`), and the span still says it failed
                _bridge.traced(lambda t: t.on_error(exc_value))
        client.flush(EXIT_WAIT)
    except Exception:
        pass
    return None


def _carrier(job: Any) -> Any:
    try:
        return job.meta.get(_TRACE)
    except Exception:
        return None


class _Fita:
    """What Fita adds to the RQ worker: the exception handler, what surrounds each job, and the send at its end."""

    def __init__(self, *args: Any, **kwargs: Any) -> None:
        super().__init__(*args, **kwargs)
        self.push_exc_handler(exception_handler)  # type: ignore[attr-defined]

    def perform_job(self, job: Any, *args: Any, **kwargs: Any) -> Any:
        opened = None
        try:
            opened = _open(current_client(), job)
        except Exception:
            pass
        try:
            return super().perform_job(job, *args, **kwargs)  # type: ignore[misc]
        finally:
            try:
                client = current_client()
                if opened is not None:
                    _close(client, *opened)
                client.flush(EXIT_WAIT)
            except Exception:
                pass


def _open(client: Any, job: Any) -> tuple[Any, Any, Any]:
    """What surrounds a job: its own user, fields and breadcrumbs, and its span."""
    token = client._enter_request(None)
    attributes = {
        "messaging.message.id": str(getattr(job, "id", "")),
        "messaging.destination.name": str(getattr(job, "origin", "")),
    }
    span = _bridge.traced(lambda t: t.start_job(_job_name(job) or "job", "rq", attributes, _carrier(job)))
    return token, span, _bridge.traced(lambda t: t.enter_span(span)) if span is not None else None


def _close(client: Any, token: Any, span: Any, active: Any) -> None:
    if span is not None:
        _bridge.traced(lambda t: t.leave_span(active))
        _bridge.traced(lambda t: t.end_span(span, None))
    client._exit_request(token)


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
