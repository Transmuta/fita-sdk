"""The Fita SDK in Python (https://fita.sh/docs/sdk): logs, errors, metrics, analytics, flags and the
user of the request, on contract 1.

The rules that hold for everything here:

- **it never takes the app down.** Every public call swallows its own error, and an internal error becomes
  a warning on stderr, at most once per minute for each topic. With Fita down, the app carries on as
  usual, and flags answer the ``fallback`` or the last rules kept;
- **nothing leaves without going through redaction** (``redact``), which runs after ``before_send``: not
  even the app's code can send a password by accident;
- **the key only travels over HTTPS**, and in the header, never in the URL.
"""

from __future__ import annotations

import logging as _logging
import os
import platform
import sys
import time
import weakref
from collections.abc import Callable, Mapping, Sequence
from dataclasses import replace
from typing import Any

from . import _bridge, _carry, _hooks, _lanes, _process, _uwsgi
from ._block import Block
from ._burst import Burst, burst_message
from ._config import LEVELS, Config, load
from ._details import error_details
from ._errors import check_in, dumps, envelope, event_id, exception_values, mark_sent, sent_id
from ._fields import hide_in_message, merge_fields
from ._flag_rules import FlagRules
from ._guard import Guard
from ._html import to_html_json
from ._ignore import is_ignored
from ._jobs import SLUG_HINT, HeartbeatBlock, SpanBlock, heartbeat_body
from ._logging import LoggingHook, is_line, level_of, read_record
from ._meter import Meter
from ._metrics import INTERVAL, Aggregator
from ._person import kept_traits, merge_traits, person_id, read_traits
from ._process import EXIT_WAIT
from ._redact import message_text, redact, redact_item
from ._scope import MAX_ID, Context, FieldsBlock, Scope, Scopes, Tokens, UserBlock, left, read_agent
from ._sink import Sink
from ._steps import Steps
from ._text import iso_utc
from ._trail import Trail
from ._transport import SDK, Lane

_clients: weakref.WeakSet[Client] = weakref.WeakSet()


def _after_fork() -> None:
    for client in list(_clients):
        client._after_fork()


if hasattr(os, "register_at_fork"):
    os.register_at_fork(after_in_child=_after_fork)
_uwsgi.on_worker(_after_fork)


Fields = Mapping[str, Any]


class Client:
    """A Fita client. The package exports the functions of a single one (``fita.init``, ``fita.info``…);
    the tests create their own.

    The client puts the parts together: each one is created in ``init``, takes care of one subject and ends
    in ``close``. The queues are ``_lanes``, the flags ``_flags``, the metrics ``_meter``, and whatever was
    hooked into the app's process leaves in ``_cleanups`` the function that unhooks it."""

    def __init__(
        self, *, stderr: Any = None, metrics_interval: float = INTERVAL, flags_interval: float | None = None
    ) -> None:
        self._guard = Guard(stderr)
        self._scopes = Scopes()
        self._metrics_interval = metrics_interval
        # for the tests: `fita.init` does not go below 1 s
        self._flags_interval = flags_interval
        self._burst: Burst | None = None
        # `init` ran, even if it left the SDK off: from then on, silence is what the app chose or was warned about
        self._asked = False
        self._config: Config | None = None
        self._closed = False
        self._pid = os.getpid()
        self._lanes: dict[str, Lane] = {}
        self._flags: FlagRules | None = None
        self._meter: Meter | None = None
        self._logging_hook: LoggingHook | None = None
        self._cleanups: list[Callable[[], None]] = []
        # how long the end of the process can still wait for Fita
        self._exit_left = EXIT_WAIT
        _clients.add(self)

    # ----- turning on and off -----

    def init(
        self,
        *,
        key: str | None = None,
        service: str | None = None,
        env: str | None = None,
        release: str | None = None,
        region: str | None = None,
        host: str | None = None,
        log_level: str | None = None,
        sample_rate: float | None = None,
        batch: Mapping[str, Any] | None = None,
        logging: bool = True,
        capture_uncaught: bool = True,
        capture_user: bool = True,
        flush_on_exit: bool = True,
        redact: Any = None,
        before_send: Callable[[dict[str, Any]], Any] | None = None,
        enabled: bool | None = None,
        metrics: str | bool | None = None,
        buffer_bytes: int | None = None,
        flags_interval: float | None = None,
        burst: Mapping[str, float] | bool | None = None,
        ignore_errors: Sequence[Any] | None = None,
        breadcrumbs: Mapping[str, bool] | bool = True,
        keep_properties: Sequence[str] | None = None,
        ignore_paths: Sequence[str] | None = None,
        trace_routine: bool = False,
        ignore_static_assets: bool = True,
        trace_propagation_targets: Sequence[Any] | None = None,
        **unknown: Any,
    ) -> None:
        """Turns the SDK on. The environment variables (``FITA_KEY``, ``FITA_HOST``, ``FITA_REGION``,
        ``FITA_SERVICE``, ``FITA_ENV``, ``FITA_RELEASE``, ``FITA_LOG_LEVEL``, ``FITA_SAMPLE_RATE``,
        ``FITA_METRICS``, ``FITA_IGNORE_PATHS``, ``FITA_TRACE_ROUTINE``, ``FITA_IGNORE_STATIC_ASSETS``,
        ``FITA_TRACE_PROPAGATION_TARGETS``, ``FITA_ENABLED``) win over the code."""
        self._guard.run(
            "init",
            None,
            self._init,
            {
                "key": key,
                "service": service,
                "env": env,
                "release": release,
                "region": region,
                "host": host,
                "log_level": log_level,
                "sample_rate": sample_rate,
                "batch": batch,
                "logging": logging,
                "capture_uncaught": capture_uncaught,
                "capture_user": capture_user,
                "flush_on_exit": flush_on_exit,
                "redact": redact,
                "before_send": before_send,
                "enabled": enabled,
                "metrics": metrics,
                "buffer_bytes": buffer_bytes,
                "flags_interval": flags_interval,
                "burst": burst,
                "ignore_errors": ignore_errors,
                "breadcrumbs": breadcrumbs,
                "keep_properties": keep_properties,
                "ignore_paths": ignore_paths,
                "trace_routine": trace_routine,
                "ignore_static_assets": ignore_static_assets,
                "trace_propagation_targets": trace_propagation_targets,
            },
            unknown,
        )

    def _init(self, options: dict[str, Any], unknown: dict[str, Any]) -> None:
        warn = self._guard.warn
        if self._config is not None or self._closed:
            warn("init:twice", "fita.init was called again; the first configuration stays.")
            return
        self._asked = True
        if unknown:
            warn("init:unknown", f"unknown option in fita.init, ignored: {', '.join(sorted(unknown))}")
        c = load(options, warn)
        if c is None:
            return
        if self._flags_interval is not None:
            c = replace(c, flags_interval=self._flags_interval)
        self._burst = Burst(c.burst)
        self._lanes = _lanes.build(c, warn)
        self._config = c
        self._hook_tracing(c)
        if options["logging"] is not False:
            self._logging_hook = LoggingHook(self._from_logging)
            self._logging_hook.install()
            self._cleanups.append(self._logging_hook.uninstall)
        self._pid = os.getpid()
        if _uwsgi.without_threads():
            self._guard.warn("init:uwsgi", _uwsgi.NO_THREADS)
        self._hook_process(c.capture_uncaught, options["flush_on_exit"] is not False)
        self._cleanups.append(_carry.install(self._around))
        if c.breadcrumbs:
            self._cleanups.append(Steps(self._trail, c.full_paths).install())
        self._hook_libraries(c.capture_uncaught)
        if c.metrics != "off":
            self._meter = Meter(c, self._lanes["metrics"], self._guard, self._metrics_interval)
            self._meter.start()
        self._flags = FlagRules(c, self._guard, self._expose)
        self._flags.start()

    def _hook_tracing(self, c: Config) -> None:
        sink = _bridge.sink = Sink(c, self._lanes["traces"], self._guard)

        def undo() -> None:
            if _bridge.sink is sink:
                _bridge.sink = None

        self._cleanups.append(undo)

    def _hook_process(self, capture_uncaught: bool, flush_on_exit: bool) -> None:
        if capture_uncaught:
            undo = _process.hook_uncaught(
                lambda error, origin: self._guard.run("uncaught", None, self._capture, error, None, False, origin),
                lambda: self._guard.run("uncaught", None, self._exit_flush),
            )
            self._cleanups.append(undo)
        if flush_on_exit:
            self._cleanups.append(_process.hook_exit(self._at_exit))
            self._cleanups.append(
                _hooks.when_imported(
                    "multiprocessing.util",
                    lambda module: self._cleanups.append(_process.hook_child_exit(self._at_exit, module)),
                )
            )
            self._cleanups.append(
                _process.hook_sigterm(lambda: self._guard.run("sigterm", None, self._exit_flush)),
            )

    def _hook_libraries(self, capture_uncaught: bool) -> None:
        """The signals of the app's libraries (the 500 in Django and Flask, the Flask request, the Celery
        task, the asyncio task), hooked when the app imports them. Nothing here imports a library the app
        did not import. With ``capture_uncaught=False``, the unhandled error is not sent, wherever it
        comes from."""
        from . import celery, django, flask, rq

        def wire(name: str, connect: Callable[[Any], Callable[[], None]]) -> None:
            self._cleanups.append(_hooks.when_imported(name, lambda module: self._cleanups.append(connect(module))))

        def connect_asyncio(module: Any) -> Callable[[], None]:
            from . import _asyncio

            return _asyncio.install(lambda error: self._capture_unhandled(error, "asyncio"), module)

        wire("django.core.signals", lambda module: django._connect(self, module))
        wire("flask.signals", lambda module: flask._connect(self, module))
        wire("celery.signals", lambda module: celery._connect(self, module))
        wire("rq.job", lambda module: rq._connect(self, module))
        if capture_uncaught:
            wire("asyncio.base_events", connect_asyncio)

    def _after_fork(self) -> None:
        """In the child of a ``fork``, only the thread that forked comes along: each part restarts its own."""
        pid = os.getpid()
        # uWSGI may say it twice, the first time before the worker knows it is one
        if self._pid == pid or _uwsgi.in_master():
            return
        self._pid = pid
        self._guard.after_fork()
        if self._burst is not None:
            self._burst.after_fork()
        for lane in self._lanes.values():
            lane.after_fork(keep=_uwsgi.first_worker())
        if self._meter is not None:
            self._meter.after_fork()
        if self._flags is not None:
            self._flags.after_fork()

    def flush(self, timeout: float = 2.0) -> bool:
        """Sends what is in the queue and waits up to ``timeout`` seconds. ``True`` if everything was sent."""
        return self._guard.run("flush", False, self._flush_all, _seconds(timeout))

    def close(self, timeout: float = 2.0) -> bool:
        """``flush`` and turn off: after it, the calls do nothing."""
        if self._closed:
            return True
        done = self._guard.run("flush", False, self._flush_all, _seconds(timeout), True)
        self._closed = True
        for part in (*self._lanes.values(), self._flags, self._meter):
            if part is not None:
                part.close()
        for cleanup in reversed(self._cleanups):
            try:
                cleanup()
            except Exception:
                pass
        self._cleanups = []
        self._config = None
        return done

    def _flush_all(self, timeout: float, last: bool = False) -> bool:
        """Sends what is in the queues. ``last``: the process (or the SDK) is ending."""
        deadline = time.monotonic() + max(0.0, timeout)
        if self._burst is not None:
            self._say_dropped(self._burst.drain())
        try:
            if self._meter is not None:
                if last:
                    self._meter.send_last()
                else:
                    self._meter.send(False)
        except Exception as error:
            self._guard.warn("internal:metrics", f"internal error in metrics, the app carries on: {error}")
        # the spans that were waiting for `fita.init` enter the queue first
        _bridge.traced(lambda t: t.flush())
        # they all start sending together, and they share one deadline
        started = [(lane, lane.request_flush()) for lane in self._lanes.values()]
        done = [lane.wait(threaded, deadline) for lane, threaded in started]
        return all(done)

    def _exit_flush(self, last: bool = True) -> bool:
        """The send at the end of the process: the end of the ASGI server, the unhandled error, ``SIGTERM``
        and ``atexit`` share the same 2 s, so the process never waits longer than that for Fita."""
        started = time.monotonic()
        try:
            return self._flush_all(self._exit_left, last)
        finally:
            self._exit_left = max(0.0, self._exit_left - (time.monotonic() - started))

    def _at_exit(self) -> None:
        if self._enabled:
            self._guard.run("exit", None, self._exit_flush)

    # ----- the way to the queue -----

    def _enqueue(
        self, lane: str, kind: str, data: dict[str, Any], priority: int, to_bytes: Callable[[dict[str, Any]], bytes]
    ) -> None:
        """``before_send``, redaction and the queue, in this order: not even the app can put a password back."""
        c = self._config
        if c is None or self._closed:
            return
        current: Any = {"type": kind, "data": data}
        if c.before_send is not None:
            try:
                current = c.before_send(current)
            except Exception as error:
                self._guard.warn("before_send", f"before_send raised, and the item was sent without it: {error}")
        if not isinstance(current, Mapping) or not isinstance(current.get("data"), Mapping):
            # before_send returned None (or something else): the item is not sent
            return
        clean = redact_item(kind, current["data"], c.policy)
        if c.dry_run:
            self._guard.write(f"(development, not sent) {kind} {dumps(clean)}")
            return
        self._lanes[lane].push(to_bytes(clean), priority)

    def _base(self, c: Config) -> dict[str, Any]:
        """What every log carries: who is sending, the user, the flags and the trace."""
        data: dict[str, Any] = {"service": c.service, "env": c.env}
        if c.release:
            data["release"] = c.release
        scope = self._scopes.scope
        if scope is not None:
            person = scope.person()
            if person:
                data["user_id"] = person
            data.update(_flag_fields(scope))
        span = _bridge.traced(lambda t: t.current())
        if span:
            data["trace_id"], data["span_id"] = span
        return data

    def _log(
        self,
        level: str,
        message: object,
        fields: Mapping[str, Any] | None,
        origin: str | None = None,
        when: float | None = None,
    ) -> None:
        self._early(origin or f"fita.{level}")
        c = self._config
        if c is None or LEVELS[level] < c.min_level:
            return
        around = self._scopes.context
        data = {**(around.fields if around is not None else {}), **_named(fields)}
        text = hide_in_message(message_text(message, c.policy), data, c.policy)
        if around is not None and c.breadcrumbs:
            around.trail.log(level, text, origin)
        if self._burst is not None:
            keep, dropped = self._burst.admit(time.monotonic(), LEVELS[level] >= LEVELS["warn"])
            self._say_dropped(dropped)
            if not keep:
                return
        data.update(self._base(c), dt=iso_utc(when), level=level, message=text)
        if origin:
            data["logger"] = origin
        self._enqueue("logs", "log", data, LEVELS[level], _json)

    def _say_dropped(self, count: int) -> None:
        """The SDK's own log with what the burst cap dropped, which does not count against it."""
        c = self._config
        if not count or c is None:
            return
        said = burst_message(count)
        self._guard.warn("burst", f"{said} (burst option). The ones over it don't reach Fita.")
        data = {"service": c.service, "env": c.env, **({"release": c.release} if c.release else {})}
        data.update(dt=iso_utc(), level="warn", message=said)
        self._enqueue("logs", "log", {**data, "fita.dropped": count}, LEVELS["warn"], _json)

    def _from_logging(self, record: _logging.LogRecord) -> None:
        self._guard.run("logging", None, self._log_record, record)

    def _log_record(self, record: _logging.LogRecord) -> None:
        c = self._config
        if c is None:
            return
        # a line in JSON says its own level
        if LEVELS[level_of(record.levelno)] < c.min_level and not is_line(record):
            return
        message, fields, level = read_record(record, c.policy)
        self._log(level, message, fields, origin=record.name, when=record.created)

    def _capture(
        self,
        error: object,
        fields: Mapping[str, Any] | None,
        handled: bool,
        mechanism: str = "generic",
        tags: Mapping[str, str] | None = None,
        transaction: str | None = None,
    ) -> str | None:
        self._early("fita.capture_error")
        c = self._config
        if c is None:
            return None
        already = sent_id(error)
        if already is not None:
            return already
        # what is neither an exception nor text becomes JSON, and its fields are redacted first
        structure = isinstance(error, (Mapping, list, tuple, set, frozenset))
        values = exception_values(redact(error, c.policy) if structure else error)
        last = values[-1]
        if is_ignored(c.ignore_errors, error, last["type"], last["value"]):
            return None
        ident = event_id()
        mark_sent(error, ident)
        last["mechanism"] = {"type": mechanism, "handled": handled}
        # the framework's error handler runs outside `with_user`: there, what was attached to the error is used. The
        # context is the one the error left, the closest to where it happened
        kept = left(error)
        scope = self._scopes.scope
        person = scope.person() if scope is not None else None
        if kept is not None and kept.scope is not None and not person:
            scope, person = kept.scope, kept.scope.person()
        context = (kept.context if kept is not None else None) or self._scopes.context
        details = {f"error.{name}": value for name, value in error_details(error).items()}
        event: dict[str, Any] = {
            "event_id": ident,
            "timestamp": time.time(),
            "platform": "python",
            "level": "error",
            "environment": c.env,
            "server_name": c.server_name,
            "exception": {"values": values},
            "tags": {"service": c.service, **(tags or {}), **_flag_fields(scope)},
            "extra": {**(context.fields if context is not None else {}), **details, **_named(fields)},
            "contexts": {
                "runtime": {"name": platform.python_implementation(), "version": platform.python_version()},
                "os": {"name": sys.platform},
            },
            "sdk": SDK,
        }
        if c.release:
            event["release"] = c.release
        crumbs = context.trail.values(c.policy) if context is not None and c.breadcrumbs else []
        if crumbs:
            event["breadcrumbs"] = {"values": crumbs}
        if transaction:
            event["transaction"] = transaction
            if context is not None and context.method:
                # the route, never the address
                event["request"] = {"method": context.method[:16], "url": transaction}
        span = _bridge.traced(lambda t: t.current()) or (kept.span if kept is not None else None)
        if span:
            event["contexts"]["trace"] = {"trace_id": span[0], "span_id": span[1]}
        _bridge.traced(lambda t: t.on_error(error))
        if scope is not None and person:
            email = scope.user.get("email")
            event["user"] = {"id": person, "email": email} if email else {"id": person}
        self._enqueue("errors", "error", event, 3, lambda d: envelope({**d, "event_id": ident}, SDK))
        return ident

    def _send_event(self, data: dict[str, Any], priority: int = 2) -> None:
        c = self._config
        if c is not None:
            self._enqueue("events", "event", {**data, "env": c.env, "dt": iso_utc()}, priority, _json)

    def _expose(self, flag: str, variant: str, person: str) -> None:
        self._send_event({"type": "exposure", "flag": flag, "variant": variant, **_visitor(person)}, 1)

    # ----- what the integrations use (fita.django, fita.flask, fita.starlette…) -----

    @property
    def _enabled(self) -> bool:
        return self._config is not None and not self._closed

    def _capture_unhandled(
        self,
        error: object,
        mechanism: str,
        fields: Mapping[str, Any] | None = None,
        tags: Mapping[str, str] | None = None,
        transaction: str | None = None,
    ) -> str | None:
        """The error the framework caught and the app did not handle: sent only once, as unhandled."""
        c = self._config
        if c is None or not c.capture_uncaught:
            return None
        return self._guard.run("unhandled", None, self._capture, error, fields, False, mechanism, tags, transaction)

    def _enter_request(
        self,
        resolve: Callable[[], str | None] | None,
        *,
        agent: object = None,
        method: object = None,
        route: Callable[[], str | None] | None = None,
    ) -> Tokens | None:
        """Opens what surrounds a request or a job: its flags, its breadcrumbs, and the user the framework has
        already loaded (if ``capture_user`` is on). Returns what ``_exit_request`` needs."""
        c = self._config
        if c is None or self._closed:
            return None
        context = Context(device=read_agent(agent), method=method if isinstance(method, str) else None, route=route)
        return self._scopes.enter(Scope(user={}, resolve=resolve if c.capture_user else None), context)

    def _exit_request(self, token: Tokens | None, error: BaseException | None = None) -> None:
        """Closes it. ``error`` is what left the request, for whoever catches it outside."""
        if token is None:
            return
        scope = self._scopes.scope
        if scope is not None:
            # a user who only showed up at the end (the request's own login) still goes to the trace
            scope.person()
        self._scopes.remember(error)
        self._scopes.leave(token)

    def _trail(self) -> Trail | None:
        context = self._scopes.context
        return context.trail if context is not None else None

    def _around(self) -> Callable[[Callable[[], Any]], Any] | None:
        """What is around the code now, to run a function on another thread with the same around it."""
        scope, context = self._scopes.scope, self._scopes.context
        span = _bridge.traced(lambda t: t.around())
        if self._config is None or (scope is None and context is None and span is None):
            return None

        def run(fn: Callable[[], Any]) -> Any:
            token = self._scopes.enter(scope, context)
            active = _bridge.traced(lambda t: t.enter_around(span)) if span is not None else None
            try:
                return fn()
            except BaseException as error:
                self._scopes.remember(error)
                raise
            finally:
                if active is not None:
                    _bridge.traced(lambda t: t.leave_span(active))
                self._scopes.leave(token)

        return run

    @property
    def _request_metrics(self) -> Aggregator | None:
        """Where the integrations add up the duration of requests, or ``None`` if they are not measured."""
        return self._meter.requests if self._meter is not None else None

    def _measured(self, aggregator: Aggregator, seconds: float, labels: dict[str, str]) -> None:
        if self._meter is not None:
            self._meter.measured(aggregator, seconds, labels)

    def _server_ending(self) -> None:
        """The ASGI server is ending (the end of ``lifespan``). With several processes, uvicorn re-raises
        ``SIGTERM`` without going through ``atexit``, and this is the last chance to send. The process
        numbers wait for the end of the process: an app may start and stop ``lifespan`` more than once."""
        self._guard.run("lifespan", None, self._exit_flush, False)

    # ----- the app's calls -----

    def _early(self, what: str) -> None:
        """Warns once that a call came before ``init``, and what it gave Fita is lost."""
        if self._asked or self._closed:
            return
        self._asked = True
        if os.environ.get("FITA_ENABLED", "").strip().lower() != "false":
            self._guard.warn(
                "early",
                f"{what} was used before fita.init: until it runs, nothing is sent and flags answer the fallback. "
                "Call fita.init first, when the app starts.",
            )

    def debug(self, message: str, fields: Fields | BaseException | None = None, /, **extra: Any) -> None:
        """A ``debug`` log, with fields (the dictionary, or keyword arguments)."""
        self._guard.run("debug", None, self._log, "debug", message, merge_fields(fields, extra))

    def info(self, message: str, fields: Fields | BaseException | None = None, /, **extra: Any) -> None:
        """An ``info`` log, with fields (the dictionary, or keyword arguments)."""
        self._guard.run("info", None, self._log, "info", message, merge_fields(fields, extra))

    def warn(self, message: str, fields: Fields | BaseException | None = None, /, **extra: Any) -> None:
        """A ``warn`` log, with fields (the dictionary, or keyword arguments)."""
        self._guard.run("warn", None, self._log, "warn", message, merge_fields(fields, extra))

    def error(self, message: str, fields: Fields | BaseException | None = None, /, **extra: Any) -> None:
        """An ``error`` log, with fields (the dictionary, or keyword arguments). An exception in place of the
        fields goes as the ``error`` field, with its stack and its cause."""
        self._guard.run("error", None, self._log, "error", message, merge_fields(fields, extra))

    def capture_error(
        self, error: object = None, fields: Mapping[str, Any] | None = None, /, **extra: Any
    ) -> str | None:
        """Sends an error. Without one, sends the error being handled (inside an ``except``). Returns the
        event id (the same one Fita shows), or ``None`` when it does not go."""
        if error is None:
            error = sys.exc_info()[1]
        return self._guard.run("capture_error", None, self._capture, error, merge_fields(fields, extra), True)

    def identify(
        self,
        id: str | int,
        *,
        email: str | None = None,
        name: str | None = None,
        company: str | None = None,
        properties: Mapping[str, str | int | float | bool] | None = None,
        device: str | None = None,
    ) -> None:
        """Says who the user is. Inside ``with_user`` for the same user, what is said here also applies to flags.
        Of the ``properties``, only the ones named in ``keep_properties`` are kept in Fita."""
        traits = {"email": email, "name": name, "company": company, "properties": properties, "device": device}
        self._guard.run("identify", None, self._identify, id, traits)

    def _identify(self, id: object, given: dict[str, Any]) -> None:
        self._early("fita.identify")
        c = self._config
        if c is None:
            return
        person = person_id(id)[:MAX_ID]
        if not person:
            self._guard.warn("identify", "identify needs the user's id: nothing was sent.")
            return
        traits = read_traits(**given)
        scope = self._scopes.scope
        if scope is not None and scope.person() == person:
            merge_traits(scope.user, traits)
        self._send_event(
            {"type": "identify", "traits": kept_traits(traits, c.keep_properties), **_visitor(person)},
        )

    def track(self, event: str, properties: Mapping[str, Any] | None = None, /, **extra: Any) -> None:
        """A custom event. The ``revenue`` property, in Brazilian reais, becomes revenue."""
        self._guard.run("track", None, self._track, event, merge_fields(properties, extra))

    def _track(self, event: object, properties: dict[str, Any]) -> None:
        self._early("fita.track")
        if not isinstance(event, str) or not event:
            return
        scope, context = self._scopes.scope, self._scopes.context
        person = scope.person() if scope is not None else None
        data: dict[str, Any] = {"type": "event", "name": event[:200], "properties": properties}
        data.update(_visitor(person) if person else {"visitor_id": "server", "session_id": "server"})
        path = context.path() if context is not None else None
        if path:
            data["path"] = path
        self._send_event(data)

    def metric(
        self,
        name: str,
        value: float,
        labels: Mapping[str, Any] | None = None,
        /,
        *,
        type: str | None = None,
        unit: str | None = None,
        **extra: Any,
    ) -> None:
        """A number from the app: the size of the queue, the orders placed, how long a charge took. It is
        added up in the process and goes out every minute, one point per combination of labels (the
        dictionary, or keyword arguments): calling it on every request is cheap, but something that changes
        every time (the order id) cannot be a label.

        ``type``: ``gauge`` (the default), the last value of the minute; ``counter``, the sum of the calls;
        ``histogram``, how the values spread out, for the p95. ``unit``, as in OpenTelemetry: ``s``,
        ``ms``, ``By`` (bytes), ``1`` (from 0 to 1)."""
        self._early("fita.metric")
        meter = self._meter
        if meter is not None and not self._closed:
            all_labels = merge_fields(labels, extra) if extra else labels
            self._guard.run("metric", None, meter.aggregator.record, name, value, all_labels, type, unit)

    def flag(self, name: str, fallback: bool) -> bool:
        """On/off. Answers right away, with the rules in memory; without them, the ``fallback``."""
        self._early("fita.flag")
        decision = self._guard.run("flag", None, self._decide, name)
        return decision["variant"] == "on" if decision else fallback

    def variant(self, name: str, fallback: str) -> str:
        """The variant (``variants``) or the configuration value (``config``). Without the rules, the
        ``fallback``."""
        self._early("fita.variant")
        decision = self._guard.run("variant", None, self._decide, name)
        if not decision:
            return fallback
        found: str = decision["value" if decision["kind"] == "config" else "variant"]
        return found

    def _decide(self, name: str) -> dict[str, Any] | None:
        return self._flags.decide(name, self._scopes.scope, self._device()) if self._flags is not None else None

    def _device(self) -> str | None:
        context = self._scopes.context
        return context.device if context is not None else None

    def _decide_all(self, browser: bool) -> dict[str, dict[str, str]]:
        if self._flags is None:
            return {}
        return self._flags.decide_all(self._scopes.scope, self._device(), browser)

    def get_all_flags(self) -> dict[str, dict[str, str]]:
        """Every flag for the current user: ``{"checkout": {"variant": "on", "value": ""}}``. It includes the
        flags meant only for the server: for the page, use ``get_browser_flags``."""
        self._early("fita.get_all_flags")
        return self._guard.run("get_all_flags", {}, self._decide_all, False)

    def get_browser_flags(self) -> dict[str, dict[str, str]]:
        """The flags the browser may see, for the current user, so the page is born with them. Write them with
        ``fita.to_html_json``."""
        self._early("fita.get_browser_flags")
        return self._guard.run("get_browser_flags", {}, self._decide_all, True)

    def with_user(
        self,
        id: str | int | None,
        *,
        email: str | None = None,
        name: str | None = None,
        company: str | None = None,
        properties: Mapping[str, str | int | float | bool] | None = None,
        device: str | None = None,
    ) -> Block:
        """``with fita.with_user(id):`` (or ``async with``, or as a decorator): the flags, logs, errors and
        events inside it carry the user ``id``. The email, the company, the properties and the device decide the
        flags; the properties go nowhere. With nobody (``None``, ``""``), nothing changes."""
        given = {"email": email, "name": name, "company": company, "properties": properties, "device": device}
        user = self._guard.run("with_user", {"id": ""}, lambda: {**read_traits(**given), "id": person_id(id)[:MAX_ID]})
        return UserBlock(self._scopes, user)

    def with_fields(self, fields: Mapping[str, Any] | None = None, /, **extra: Any) -> Block:
        """``with fita.with_fields(order=81):`` (or ``async with``, or as a decorator): every log and every error
        inside it carries the fields. One inside another adds up, and the inner one wins."""
        return FieldsBlock(self._scopes, self._fields_of("with_fields", fields, extra))

    def span(self, name: str, attributes: Mapping[str, Any] | None = None, /, **extra: Any) -> Block:
        """``with fita.span("charge card"):`` (or ``async with``, or as a decorator): a span around the app's own
        code, with these attributes. An error that leaves it marks the span. Without traces, the code just runs."""
        return SpanBlock(self._scopes, name, self._fields_of("span", attributes, extra))

    def _fields_of(self, name: str, fields: object, extra: dict[str, Any]) -> dict[str, Any]:
        return self._guard.run(name, {}, lambda: _named(merge_fields(fields, extra)))

    def heartbeat(self, slug: str, status: str = "ok", *, duration: float | None = None) -> None:
        """Says that a job ran (``"ok"``) or failed (``"error"``), for the heartbeat with this ``slug`` in Fita.
        ``duration`` in seconds."""
        self._guard.run("heartbeat", None, self._beat, slug, status, duration)

    def _beat(self, slug: object, status: str, duration: float | None = None) -> None:
        self._early("fita.heartbeat")
        c = self._config
        if c is None or self._closed:
            return
        body = heartbeat_body(c, slug, "error" if status == "error" else "ok", duration)
        if body is None:
            self._guard.warn("heartbeat", SLUG_HINT)
        elif c.dry_run:
            self._guard.write(f"(development, not sent) check-in {body['monitor_slug']} {body['status']}")
        else:
            self._lanes["errors"].push(check_in(body, SDK), 3)

    def with_heartbeat(self, slug: str) -> Block:
        """``with fita.with_heartbeat("backup"):`` (or ``async with``, or as a decorator): at the end, says whether
        the job ran or failed, and how long it took. The error goes on to whoever called."""
        return HeartbeatBlock(
            lambda s, status, took: self._guard.run("heartbeat", None, self._beat, s, status, took), slug
        )

    @staticmethod
    def to_html_json(value: object) -> str:
        """The value as JSON to write inside a ``<script>`` of the page (``fita._html``)."""
        return to_html_json(value)

    def ready(self, timeout: float = 1.0) -> bool:
        """Waits up to ``timeout`` seconds for the flag rules. Never raises: ``True`` if they
        arrived."""
        try:
            return self._flags is not None and self._flags.wait(timeout)
        except Exception:
            return False


def _seconds(timeout: object) -> float:
    return float(timeout) if isinstance(timeout, (int, float)) else 2.0


def _named(fields: object) -> dict[str, Any]:
    """The fields with their names as text."""
    if not isinstance(fields, Mapping):
        return {}
    return {k if isinstance(k, str) else str(k): v for k, v in fields.items()}


def _json(data: dict[str, Any]) -> bytes:
    return dumps(data).encode("utf-8")


def _flag_fields(scope: Scope | None) -> dict[str, str]:
    return {f"flag.{name}": variant for name, variant in scope.flags.items()} if scope is not None else {}


def _visitor(person: str) -> dict[str, str]:
    """The user in server-side analytics: the device is the user, and the visit is the server."""
    return {"person_id": person[:128], "visitor_id": person[:64], "session_id": "server"}
