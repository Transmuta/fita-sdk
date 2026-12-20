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
from collections.abc import Callable, Mapping
from contextvars import ContextVar, Token
from typing import Any

from . import _bridge, _hooks, _lanes, _process
from ._config import LEVELS, Config, load
from ._errors import dumps, envelope, event_id, exception_values, mark_sent, sent_id
from ._fields import hide_in_message, merge_fields
from ._flag_rules import FlagRules
from ._guard import Guard
from ._logging import LoggingHook, level_of, read_record
from ._meter import Meter
from ._metrics import INTERVAL, Aggregator
from ._process import EXIT_WAIT
from ._redact import message_text, redact, redact_item
from ._scope import Scope, UserScope
from ._sink import Sink
from ._text import iso_utc
from ._transport import SDK, Lane

_clients: weakref.WeakSet[Client] = weakref.WeakSet()


def _after_fork() -> None:
    for client in list(_clients):
        client._after_fork()


if hasattr(os, "register_at_fork"):
    os.register_at_fork(after_in_child=_after_fork)


class Client:
    """A Fita client. The package exports the functions of a single one (``fita.init``, ``fita.info``…);
    the tests create their own.

    The client puts the parts together: each one is created in ``init``, takes care of one subject and ends
    in ``close``. The queues are ``_lanes``, the flags ``_flags``, the metrics ``_meter``, and whatever was
    hooked into the app's process leaves in ``_cleanups`` the function that unhooks it."""

    def __init__(self, *, stderr: Any = None, metrics_interval: float = INTERVAL) -> None:
        self._guard = Guard(stderr)
        self._scope: ContextVar[Scope | None] = ContextVar(f"fita_scope_{id(self)}", default=None)
        self._metrics_interval = metrics_interval
        self._config: Config | None = None
        self._closed = False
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
        **unknown: Any,
    ) -> None:
        """Turns the SDK on. The environment variables (``FITA_KEY``, ``FITA_HOST``, ``FITA_REGION``,
        ``FITA_SERVICE``, ``FITA_ENV``, ``FITA_RELEASE``, ``FITA_LOG_LEVEL``, ``FITA_SAMPLE_RATE``,
        ``FITA_METRICS``, ``FITA_ENABLED``) win over the code."""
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
            },
            unknown,
        )

    def _init(self, options: dict[str, Any], unknown: dict[str, Any]) -> None:
        warn = self._guard.warn
        if self._config is not None or self._closed:
            warn("init:twice", "fita.init was called again; the first configuration stays.")
            return
        if unknown:
            warn("init:unknown", f"unknown option in fita.init, ignored: {', '.join(sorted(unknown))}")
        c = load(options, warn)
        if c is None:
            return
        self._lanes = _lanes.build(c, warn)
        self._config = c
        self._hook_tracing(c)
        if options["logging"] is not False:
            self._logging_hook = LoggingHook(self._from_logging)
            self._logging_hook.install()
            self._cleanups.append(self._logging_hook.uninstall)
        self._hook_process(c.capture_uncaught, options["flush_on_exit"] is not False)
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
                _process.hook_sigterm(lambda: self._guard.run("sigterm", None, self._exit_flush)),
            )

    def _hook_libraries(self, capture_uncaught: bool) -> None:
        """The signals of the app's libraries (the 500 in Django and Flask, the Flask request, the Celery
        task, the asyncio task), hooked when the app imports them. Nothing here imports a library the app
        did not import. With ``capture_uncaught=False``, the unhandled error is not sent, wherever it
        comes from."""
        from . import celery, django, flask

        def wire(name: str, connect: Callable[[Any], Callable[[], None]]) -> None:
            self._cleanups.append(_hooks.when_imported(name, lambda module: self._cleanups.append(connect(module))))

        def connect_asyncio(module: Any) -> Callable[[], None]:
            from . import _asyncio

            return _asyncio.install(lambda error: self._capture_unhandled(error, "asyncio"), module)

        wire("django.core.signals", lambda module: django._connect(self, module))
        wire("flask.signals", lambda module: flask._connect(self, module))
        wire("celery.signals", lambda module: celery._connect(self, module))
        if capture_uncaught:
            wire("asyncio.base_events", connect_asyncio)

    def _after_fork(self) -> None:
        """In the child of a ``fork``, only the thread that forked comes along: each part restarts its own."""
        self._guard.after_fork()
        for lane in self._lanes.values():
            lane.after_fork()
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
        scope = self._scope.get()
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
        c = self._config
        if c is None or LEVELS[level] < c.min_level:
            return
        data: dict[str, Any] = {}
        text = message_text(message, c.policy)
        if isinstance(fields, Mapping):
            data = {k if isinstance(k, str) else str(k): v for k, v in fields.items()}
            text = hide_in_message(text, fields, c.policy)
        data.update(self._base(c), dt=iso_utc(when), level=level, message=text)
        if origin:
            data["logger"] = origin
        self._enqueue("logs", "log", data, LEVELS[level], _json)

    def _from_logging(self, record: _logging.LogRecord) -> None:
        self._guard.run("logging", None, self._log_record, record)

    def _log_record(self, record: _logging.LogRecord) -> None:
        c = self._config
        level = level_of(record.levelno)
        if c is None or LEVELS[level] < c.min_level:
            return
        message, fields = read_record(record, c.policy)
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
        c = self._config
        if c is None:
            return None
        already = sent_id(error)
        if already is not None:
            return already
        ident = event_id()
        mark_sent(error, ident)
        # what is neither an exception nor text becomes JSON, and its fields are redacted first
        structure = isinstance(error, (Mapping, list, tuple, set, frozenset))
        values = exception_values(redact(error, c.policy) if structure else error)
        if values:
            values[-1]["mechanism"] = {"type": mechanism, "handled": handled}
        scope = self._scope.get()
        event: dict[str, Any] = {
            "event_id": ident,
            "timestamp": time.time(),
            "platform": "python",
            "level": "error",
            "environment": c.env,
            "server_name": c.server_name,
            "exception": {"values": values},
            "tags": {"service": c.service, **(tags or {}), **_flag_fields(scope)},
            "extra": dict(fields) if isinstance(fields, Mapping) else {},
            "contexts": {
                "runtime": {"name": platform.python_implementation(), "version": platform.python_version()},
                "os": {"name": sys.platform},
            },
            "sdk": SDK,
        }
        if c.release:
            event["release"] = c.release
        if transaction:
            event["transaction"] = transaction
        span = _bridge.traced(lambda t: t.current())
        if span:
            event["contexts"]["trace"] = {"trace_id": span[0], "span_id": span[1]}
        _bridge.traced(lambda t: t.on_error(error))
        person = scope.person() if scope is not None else None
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

    def _enter_request(self, resolve: Callable[[], str | None] | None) -> Token[Scope | None] | None:
        """Opens the scope of a request: its flags, and the user the framework has already loaded (if
        ``capture_user`` is on). Returns what ``_exit_request`` needs."""
        c = self._config
        if c is None or self._closed:
            return None
        return self._scope.set(Scope(user={}, resolve=resolve if c.capture_user else None))

    def _exit_request(self, token: Token[Scope | None] | None) -> None:
        if token is None:
            return
        try:
            scope = self._scope.get()
            if scope is not None:
                # a user who only showed up at the end (the request's own login) still goes to the trace
                scope.person()
            self._scope.reset(token)
        except Exception:
            # the request ended in another context: its scope ends with it
            pass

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

    def debug(self, message: str, fields: Mapping[str, Any] | None = None, /, **extra: Any) -> None:
        """A ``debug`` log, with fields (the dictionary, or keyword arguments)."""
        self._guard.run("debug", None, self._log, "debug", message, merge_fields(fields, extra))

    def info(self, message: str, fields: Mapping[str, Any] | None = None, /, **extra: Any) -> None:
        """An ``info`` log, with fields (the dictionary, or keyword arguments)."""
        self._guard.run("info", None, self._log, "info", message, merge_fields(fields, extra))

    def warn(self, message: str, fields: Mapping[str, Any] | None = None, /, **extra: Any) -> None:
        """A ``warn`` log, with fields (the dictionary, or keyword arguments)."""
        self._guard.run("warn", None, self._log, "warn", message, merge_fields(fields, extra))

    def error(self, message: str, fields: Mapping[str, Any] | None = None, /, **extra: Any) -> None:
        """An ``error`` log, with fields (the dictionary, or keyword arguments)."""
        self._guard.run("error", None, self._log, "error", message, merge_fields(fields, extra))

    def capture_error(
        self, error: object = None, fields: Mapping[str, Any] | None = None, /, **extra: Any
    ) -> str | None:
        """Sends an error. Without one, sends the error being handled (inside an ``except``). Returns the
        event id (the same one Fita shows), or ``None``."""
        if error is None:
            error = sys.exc_info()[1]
            if error is None:
                return None
        return self._guard.run("capture_error", None, self._capture, error, merge_fields(fields, extra), True)

    def identify(
        self, id: str | int, *, email: str | None = None, name: str | None = None, company: str | None = None
    ) -> None:
        """Says who the user is. Inside ``with_user`` for the same user, the email and the company also
        apply to flags."""
        self._guard.run("identify", None, self._identify, id, {"email": email, "name": name, "company": company})

    def _identify(self, id: object, traits: dict[str, Any]) -> None:
        person = str(id) if id is not None else ""
        if not person:
            return
        scope = self._scope.get()
        if scope is not None and scope.person() == person:
            scope.user.update({k: v for k, v in traits.items() if isinstance(v, str) and v})
        sent = {k: traits[k] for k in ("email", "company") if traits.get(k) is not None}
        self._send_event({"type": "identify", "traits": sent, **_visitor(person)})

    def track(self, event: str, properties: Mapping[str, Any] | None = None, /, **extra: Any) -> None:
        """A custom event. The ``revenue`` property, in Brazilian reais, becomes revenue."""
        self._guard.run("track", None, self._track, event, merge_fields(properties, extra))

    def _track(self, event: object, properties: dict[str, Any]) -> None:
        if not isinstance(event, str) or not event:
            return
        scope = self._scope.get()
        person = scope.person() if scope is not None else None
        who = _visitor(person) if person else {"visitor_id": "server", "session_id": "server"}
        self._send_event({"type": "event", "name": event[:200], "properties": properties, **who})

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
        meter = self._meter
        if meter is not None and not self._closed:
            all_labels = merge_fields(labels, extra) if extra else labels
            self._guard.run("metric", None, meter.aggregator.record, name, value, all_labels, type, unit)

    def flag(self, name: str, fallback: bool) -> bool:
        """On/off. Answers right away, with the rules in memory; without them, the ``fallback``."""
        decision = self._guard.run("flag", None, self._decide, name)
        return decision["variant"] == "on" if decision else fallback

    def variant(self, name: str, fallback: str) -> str:
        """The variant (``variants``) or the configuration value (``config``). Without the rules, the
        ``fallback``."""
        decision = self._guard.run("variant", None, self._decide, name)
        if not decision:
            return fallback
        found: str = decision["value" if decision["kind"] == "config" else "variant"]
        return found

    def _decide(self, name: str) -> dict[str, Any] | None:
        return self._flags.decide(name, self._scope.get()) if self._flags is not None else None

    def with_user(self, id: str | int) -> UserScope:
        """``with fita.with_user(id):``: the flags, logs, errors and events inside it carry the user
        ``id``."""
        try:
            user = "" if id is None else str(id)
        except Exception:
            user = ""
        return UserScope(self._scope, user)

    def ready(self, timeout: float = 1.0) -> bool:
        """Waits up to ``timeout`` seconds for the flag rules. Never raises: ``True`` if they
        arrived."""
        try:
            return self._flags is not None and self._flags.wait(timeout)
        except Exception:
            return False


def _seconds(timeout: object) -> float:
    return float(timeout) if isinstance(timeout, (int, float)) else 2.0


def _json(data: dict[str, Any]) -> bytes:
    return dumps(data).encode("utf-8")


def _flag_fields(scope: Scope | None) -> dict[str, str]:
    return {f"flag.{name}": variant for name, variant in scope.flags.items()} if scope is not None else {}


def _visitor(person: str) -> dict[str, str]:
    """The user in server-side analytics: the device is the user, and the visit is the server."""
    return {"person_id": person[:128], "visitor_id": person[:64], "session_id": "server"}
