"""The flag rules in memory, and the decision for each user.

A thread fetches the rules every ``flags_interval`` (with the ``etag``, unchanged rules come back empty),
and the app decides right away with the last ones that arrived (``fita._flags``). With Fita down, the ones
kept still apply. Only the API can answer a cohort rule: its answer is good for 60 s, and until it arrives
the flag decides without the cohort. Rules in a shape this version does not know are refused
(``contract/flag_rules.json``), and the last ones it understood stay.
"""

from __future__ import annotations

import json
import random
import threading
import time
from collections.abc import Callable, Mapping
from typing import Any, NamedTuple
from urllib.parse import quote

from . import _bridge
from ._config import Config
from ._errors import dumps
from ._flags import cites_cohort, evaluate, is_flag_rules
from ._guard import Guard
from ._keys import Secret
from ._lanes import bearer, on_refused
from ._person import flag_context
from ._scope import Scope
from ._threads import start_daemon
from ._transport import MAX_BACKOFF, http_get, http_post_json
from ._uwsgi import in_master

# an exposure goes out once per flag, user and variant within this period
EXPOSURE_TTL = 24 * 60 * 60.0
MAX_EXPOSURES = 50_000
COHORT_TTL = 60.0
MAX_COHORT_ANSWERS = 10_000
MAX_COHORT_PENDING = 100
# how long to wait after the key is rejected: asking again will not change the answer
REFUSED_WAIT = 5 * 60.0

SCHEMA_WARNING = (
    "flags: Fita sent the rules in a newer shape than this SDK knows (schema). The flags keep the last rules this SDK "
    "understood, or the app's fallback; update the SDK."
)
BROWSER_WARNING = (
    "this Fita doesn't say which flags the browser may see: get_browser_flags() gives none, so no flag meant for "
    "the server shows in the page."
)


class _Cohort(NamedTuple):
    """What the API said about a cohort flag. ``known``: it has already answered for this user."""

    decision: dict[str, str] | None
    known: bool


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
        if not self._config.dry_run and not in_master():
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
        if in_master():
            # no thread is fetching them
            self._fetch()
            return self._loaded.is_set()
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
                rules = read_rules(body)
                if rules is None:
                    # without the etag: a 304 would keep these rules out forever
                    self._guard.warn("flags:schema", SCHEMA_WARNING)
                    self._backoff = 0.0
                    return self._next()
                self._rules = rules
                self._etag = etag
            elif status != 304:
                raise RuntimeError(f"http {status}")
        except Exception:
            self._backoff = min(MAX_BACKOFF, self._backoff * 2 if self._backoff else 1.0)
            return self._backoff
        self._backoff = 0.0
        self._loaded.set()
        return self._next()

    def _next(self) -> float:
        # a little randomness, so the processes of a service do not all ask at once
        return self._config.flags_interval * (0.9 + random.random() * 0.2)

    # ----- the decision -----

    def decide(self, name: str, scope: Scope | None, device: str | None = None) -> dict[str, Any] | None:
        """The flag's ``{"variant", "value", "kind"}`` for the user in the scope, or ``None`` without the
        rule. The variant stays in the scope, for its logs and errors, and goes to the trace."""
        flag = self._rules.get(name)
        if flag is None:
            return None
        context = _context(scope, device)
        decision, final = self._decision(flag, context)
        variant = decision["variant"]
        if scope is not None:
            scope.flags[name] = variant
        _bridge.traced(lambda t: t.on_flag(name, variant))
        person = context.get("id")
        # an answer that is about to change does not count: the experiment would keep the user in the wrong variant
        if person and final and self._first_exposure(name, person, variant):
            self._expose(name, variant, person)
        return {**decision, "kind": flag.get("kind")}

    def decide_all(self, scope: Scope | None, device: str | None, browser: bool) -> dict[str, dict[str, str]]:
        """Every flag for the user in the scope, or only the ones the browser may see. It is not an exposure:
        nobody saw anything yet."""
        flags = list(self._rules.values())
        if browser and flags and all(flag.get("client_side") is None for flag in flags):
            self._guard.warn("browser_flags", BROWSER_WARNING)
            return {}
        context = _context(scope, device)
        return {
            flag["key"]: {"variant": decision["variant"], "value": decision["value"]}
            for flag in flags
            if not browser or flag.get("client_side") is True
            for decision, _ in (self._decision(flag, context),)
        }

    def _decision(self, flag: dict[str, Any], context: dict[str, Any]) -> tuple[dict[str, str], bool]:
        """What the flag answers, and whether it is the final answer: a cohort's is only so once the API said it."""
        cohort = self._cohort_answer(flag["key"], context) if cites_cohort(flag) else _Cohort(None, True)
        return cohort.decision or evaluate(flag, context), cohort.known

    def _first_exposure(self, name: str, person: str, variant: str) -> bool:
        key = f"{name}\x00{person}\x00{variant}"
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

    def _cohort_answer(self, key: str, context: dict[str, Any]) -> _Cohort:
        """The API's answer for the user, if it has arrived. An expired one still applies until a new one comes."""
        if not context.get("id"):
            return _Cohort(None, True)
        # by the whole context: another email or property may change the answer
        who = dumps(context)
        cached = self._cohort_answers.get(who)
        if cached is None or cached[0] <= time.monotonic() - COHORT_TTL:
            self._ask_cohort(who, context)
        return _Cohort(_answer(cached[1].get(key)), True) if cached is not None else _Cohort(None, False)

    def _ask_cohort(self, who: str, context: dict[str, Any]) -> None:
        """Asks the API in a thread, one question per user at a time."""
        if self._closed:
            return
        with self._lock:
            if who in self._cohort_pending or len(self._cohort_pending) >= MAX_COHORT_PENDING:
                return
            self._cohort_pending.add(who)
        c = self._config
        body = dumps({"env": c.env, "context": context}).encode("utf-8")
        headers: dict[str, str | Secret] = {**bearer(c), "content-type": "application/json"}

        def ask() -> None:
            try:
                status, raw = _bridge.quiet(http_post_json, f"{c.host}/v1/flags", headers, body)
                if 200 <= status < 300:
                    if len(self._cohort_answers) > MAX_COHORT_ANSWERS:
                        self._cohort_answers.clear()
                    self._cohort_answers[who] = (time.monotonic(), _answers_in(raw))
            except Exception:
                # without the answer, the next lookup asks again
                pass
            finally:
                done()

        def done() -> None:
            with self._lock:
                self._cohort_pending.discard(who)

        try:
            start_daemon(ask, "fita-cohort")
        except RuntimeError:
            done()


def _answers_in(body: bytes) -> dict[str, Any]:
    """The ``flags`` of the API's answer for a user, or empty if it does not have the expected shape."""
    parsed = json.loads(body.decode("utf-8"))
    flags = parsed.get("flags") if isinstance(parsed, dict) else None
    return flags if isinstance(flags, dict) else {}


def read_rules(body: bytes) -> dict[str, dict[str, Any]] | None:
    """The rules in an API response, by key, or ``None`` when it is not in the shape this version knows. A flag
    without the shape of a rule is skipped, and the others apply."""
    parsed = json.loads(body.decode("utf-8"))
    schema = parsed.get("schema", 1) if isinstance(parsed, dict) else None
    if schema != 1 or isinstance(schema, bool):
        return None
    flags = parsed.get("flags")
    return {f["key"]: f for f in flags if is_flag_rules(f)} if isinstance(flags, list) else {}


def _context(scope: Scope | None, device: str | None) -> dict[str, Any]:
    """The user as the rules read it. Whoever is not signed in still has the request's device."""
    if scope is not None:
        # the user the framework has already loaded
        scope.person()
    return flag_context(scope.user if scope is not None else None, device)


def _answer(value: object) -> dict[str, str] | None:
    if isinstance(value, Mapping) and isinstance(value.get("variant"), str):
        return {"variant": value["variant"], "value": value["value"] if isinstance(value.get("value"), str) else ""}
    return None
