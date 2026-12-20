"""The flag rules in memory, and the decision for each user.

A thread fetches the rules every ``flags_interval`` (with the ``etag``, unchanged rules come back empty),
and the app decides right away with the last ones that arrived (``fita._flags``). With Fita down, the ones
kept still apply. Only the API can answer a cohort rule: its answer is good for 60 s, and until it arrives
the flag decides without the cohort.
"""

from __future__ import annotations

import json
import random
import threading
import time
from collections.abc import Callable, Mapping
from typing import Any
from urllib.parse import quote

from . import _bridge
from ._config import Config
from ._errors import dumps
from ._flags import cites_cohort, evaluate, is_flag_rules
from ._guard import Guard
from ._keys import Secret
from ._lanes import bearer, on_refused
from ._scope import Scope
from ._threads import start_daemon
from ._transport import MAX_BACKOFF, http_get, http_post_json

# an exposure goes out once per flag and user within this period
EXPOSURE_TTL = 24 * 60 * 60.0
MAX_EXPOSURES = 50_000
COHORT_TTL = 60.0
MAX_COHORT_ANSWERS = 10_000
MAX_COHORT_PENDING = 100
# how long to wait after the key is rejected: asking again will not change the answer
REFUSED_WAIT = 5 * 60.0

# (flag, variant, user)
Expose = Callable[[str, str, str], None]


class FlagRules:
    """A client's flags, between ``fita.init`` and ``close``. After ``close``, the last rules keep
    answering, without asking Fita anything."""

    def __init__(self, config: Config, guard: Guard, expose: Expose) -> None:
        self._config = config
        self._guard = guard
        self._expose = expose
        self._closed = False
        self._rules: dict[str, dict[str, Any]] = {}
        self._loaded = threading.Event()
        self._etag: str | None = None
        self._backoff = 0.0
        self._exposures: dict[str, float] = {}
        self._cohort_answers: dict[str, tuple[float, dict[str, Any]]] = {}
        self._reset()

    def _reset(self) -> None:
        # reentrant: the GC can run in the middle of any computation here, and the __del__ of an app object
        # may look up a flag
        self._lock = threading.RLock()
        self._cohort_pending: set[str] = set()
        self._stop = threading.Event()

    def start(self) -> None:
        """Starts fetching the rules. In ``development``, nothing is asked of Fita."""
        if not self._config.dry_run:
            start_daemon(self._poll, "fita-flags")

    def after_fork(self) -> None:
        """In the child of a ``fork``: the rules came along, the thread and the lock did not."""
        self._reset()
        if self._closed:
            return
        try:
            self.start()
        except Exception:
            pass

    def close(self) -> None:
        """Stops asking. What is already in memory keeps answering."""
        self._closed = True
        self._stop.set()

    def wait(self, timeout: float) -> bool:
        """Waits up to ``timeout`` seconds for the rules. ``True`` if they arrived."""
        if self._loaded.is_set():
            return True
        if self._closed or self._config.dry_run:
            return False
        return self._loaded.wait(max(0.0, float(timeout)))

    # ----- fetching the rules -----

    def _poll(self) -> None:
        stop = self._stop
        delay = 0.0
        while not stop.wait(delay):
            delay = self._guard.run("flags", 30.0, self._fetch)

    def _fetch(self) -> float:
        """Fetches the rules, and says how many seconds to wait until the next fetch."""
        c = self._config
        headers = bearer(c)
        if self._etag:
            headers["if-none-match"] = self._etag
        try:
            url = f"{c.host}/v1/flags/rules?env={quote(c.env, safe='')}"
            status, etag, body = _bridge.quiet(http_get, url, headers)
            if status in (401, 403):
                on_refused("flags", self._guard.warn)(status, "flags")
                return REFUSED_WAIT
            if 200 <= status < 300:
                self._rules = {f["key"]: f for f in _flags_in(body, list) if is_flag_rules(f)}
                self._etag = etag
            elif status != 304:
                raise RuntimeError(f"http {status}")
        except Exception:
            self._backoff = min(MAX_BACKOFF, self._backoff * 2 if self._backoff else 1.0)
            return self._backoff
        self._backoff = 0.0
        self._loaded.set()
        # a little randomness, so the processes of a service do not all ask at once
        return c.flags_interval * (0.9 + random.random() * 0.2)

    # ----- the decision -----

    def decide(self, name: str, scope: Scope | None) -> dict[str, Any] | None:
        """The flag's ``{"variant", "value", "kind"}`` for the user in the scope, or ``None`` without the
        rule. The variant stays in the scope, for its logs and errors, and goes to the trace."""
        flag = self._rules.get(name)
        if flag is None:
            return None
        context = _context(scope)
        decision = self._cohort_answer(flag["key"], context) if cites_cohort(flag) else None
        if not decision:
            decision = evaluate(flag, context)
        variant = decision["variant"]
        if scope is not None:
            scope.flags[name] = variant
        _bridge.traced(lambda t: t.on_flag(name, variant))
        person = context.get("id")
        if person and self._first_exposure(name, person):
            self._expose(name, variant, person)
        return {**decision, "kind": flag.get("kind")}

    def _first_exposure(self, name: str, person: str) -> bool:
        key = f"{name}\x00{person}"
        now = time.monotonic()
        with self._lock:
            last = self._exposures.get(key)
            if last is not None and last >= now - EXPOSURE_TTL:
                return False
            if len(self._exposures) > MAX_EXPOSURES:
                self._exposures.clear()
            self._exposures[key] = now
            return True

    # ----- the cohort, which only the API knows -----

    def _cohort_answer(self, key: str, context: dict[str, str]) -> dict[str, str] | None:
        """The API's answer for the user, if it has arrived. An expired one still applies until a new one comes."""
        person = context.get("id")
        if not person:
            return None
        cached = self._cohort_answers.get(person)
        if cached is None or cached[0] <= time.monotonic() - COHORT_TTL:
            self._ask_cohort(person, context)
        return _answer(cached[1].get(key)) if cached is not None else None

    def _ask_cohort(self, person: str, context: dict[str, str]) -> None:
        """Asks the API in a thread, one question per user at a time."""
        if self._closed:
            return
        with self._lock:
            if person in self._cohort_pending or len(self._cohort_pending) >= MAX_COHORT_PENDING:
                return
            self._cohort_pending.add(person)
        c = self._config
        body = dumps({"env": c.env, "context": context}).encode("utf-8")
        headers: dict[str, str | Secret] = {**bearer(c), "content-type": "application/json"}

        def ask() -> None:
            try:
                status, raw = _bridge.quiet(http_post_json, f"{c.host}/v1/flags", headers, body)
                if 200 <= status < 300:
                    if len(self._cohort_answers) > MAX_COHORT_ANSWERS:
                        self._cohort_answers.clear()
                    self._cohort_answers[person] = (time.monotonic(), _flags_in(raw, dict))
            except Exception:
                # without the answer, the next lookup asks again
                pass
            finally:
                done()

        def done() -> None:
            with self._lock:
                self._cohort_pending.discard(person)

        try:
            start_daemon(ask, "fita-cohort")
        except RuntimeError:
            done()


def _flags_in(body: bytes, shape: type) -> Any:
    """The ``flags`` of an API response, or empty if it does not have the expected shape (``shape``)."""
    parsed = json.loads(body.decode("utf-8"))
    flags = parsed.get("flags") if isinstance(parsed, dict) else None
    return flags if isinstance(flags, shape) else shape()


def _context(scope: Scope | None) -> dict[str, str]:
    """The user as the rules read it: the id, plus the email and the company from ``identify``."""
    person = scope.person() if scope is not None else None
    if scope is None or not person:
        return {}
    traits = {k: v for k in ("email", "company") if (v := scope.user.get(k))}
    return {"id": person, **traits}


def _answer(value: object) -> dict[str, str] | None:
    if isinstance(value, Mapping) and isinstance(value.get("variant"), str):
        return {"variant": value["variant"], "value": value["value"] if isinstance(value.get("value"), str) else ""}
    return None
