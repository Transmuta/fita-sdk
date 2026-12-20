"""The configuration of ``fita.init``: reads the options and the environment, which wins over the code, and
warns about what is not valid. A simple mistake (a number out of range, an unknown name) becomes the
default; without a good key or a safe address, the SDK does not turn on."""

from __future__ import annotations

import os
import socket
from collections.abc import Callable, Mapping
from dataclasses import dataclass
from typing import Any, NamedTuple

from ._keys import Key, parse_key, region_host, safe_host
from ._metrics import metrics_mode
from ._redact import Policy, make_policy
from ._service import discover_service

# (topic, message)
Warn = Callable[[str, str], None]

LEVELS = {"debug": 0, "info": 1, "warn": 2, "error": 3}
REGIONS = ("br", "us", "de")
MAX_BUFFER = 10 * 1024 * 1024
FLAGS_INTERVAL = 30.0

# Where each hosting provider and each CI tells which commit is live.
_RELEASE_VARS = (
    "RENDER_GIT_COMMIT",
    "RAILWAY_GIT_COMMIT_SHA",
    "HEROKU_SLUG_COMMIT",
    "SOURCE_VERSION",
    "VERCEL_GIT_COMMIT_SHA",
    "GITHUB_SHA",
    "CI_COMMIT_SHA",
    "K_REVISION",
)


class Batch(NamedTuple):
    """When a batch goes out: every ``interval`` seconds, or on reaching ``max_items`` or ``max_bytes``. The
    default is also the limit for items and bytes."""

    interval: float = 1.0
    max_items: int = 500
    max_bytes: int = 1024 * 1024


BATCH = Batch()


@dataclass
class Config:
    """What holds until ``close``, already validated."""

    key: Key
    host: str
    service: str
    env: str
    release: str | None
    min_level: int
    dry_run: bool
    sample_rate: float | None
    capture_user: bool
    capture_uncaught: bool
    before_send: Callable[[dict[str, Any]], Any] | None
    policy: Policy
    flags_interval: float
    server_name: str
    batch: Batch
    max_buffer: int
    metrics: str


def load(options: Mapping[str, Any], warn: Warn) -> Config | None:
    """The configuration built from the ``fita.init`` options, or ``None`` when the SDK does not turn on."""
    if options["enabled"] is False or (_env("FITA_ENABLED") or "").lower() == "false":
        return None
    key = _key(options["key"], warn)
    if key is None:
        return None
    _check_region(_env("FITA_REGION") or options["region"], key, warn)
    host = _host(options["host"], key, warn)
    if host is None:
        return None
    env = _env("FITA_ENV") or options["env"] or "production"
    level = _env("FITA_LOG_LEVEL") or options["log_level"] or ("info" if env == "production" else "debug")
    before_send = options["before_send"]
    interval = options["flags_interval"]
    buffer = options["buffer_bytes"]
    return Config(
        key=key,
        host=host,
        service=_env("FITA_SERVICE")
        or options["service"]
        or _env("OTEL_SERVICE_NAME")
        or discover_service()
        or "python",
        env=env,
        release=_env("FITA_RELEASE") or options["release"] or next((v for v in map(_env, _RELEASE_VARS) if v), None),
        min_level=LEVELS.get(str(level).lower(), LEVELS["info"]),
        dry_run=env == "development",
        sample_rate=_sample_rate(options["sample_rate"], warn),
        capture_user=options["capture_user"] is not False,
        capture_uncaught=options["capture_uncaught"] is not False,
        before_send=before_send if callable(before_send) else None,
        policy=_policy(options["redact"], warn),
        flags_interval=float(interval) if isinstance(interval, (int, float)) and interval > 0 else FLAGS_INTERVAL,
        server_name=_server_name(),
        batch=_batch(options["batch"], warn),
        max_buffer=int(buffer) if isinstance(buffer, int) and buffer > 0 else MAX_BUFFER,
        metrics=metrics_mode(
            options["metrics"],
            _env("FITA_METRICS"),
            key.kind == "public",
            lambda message: warn("init:metrics", message),
        ),
    )


def _env(name: str) -> str | None:
    return os.environ.get(name, "").strip() or None


def _key(option: object, warn: Warn) -> Key | None:
    key = parse_key(_env("FITA_KEY") or option)
    if isinstance(key, str):
        warn("init:key", f"{key}: the SDK stays off. Set FITA_KEY to the project's secret key.")
        return None
    if key.kind == "public":
        warn(
            "init:public",
            "on the server, use the secret key (fita_…_sec_…): the public key can only send events and read "
            "flags, so logs and errors will be rejected.",
        )
    return key


def _check_region(region: object, key: Key, warn: Warn) -> None:
    """The region comes from the key (data does not move between regions): the option is only a check."""
    if region is None or region == "":
        return
    name = str(region).strip().lower()
    if name not in REGIONS:
        warn("init:region", f"region {name!r} does not exist (br, us or de); using the key's, {key.region}.")
    elif name != key.region:
        warn(
            "init:region",
            f"the key belongs to region {key.region}, not {name}: using the key's (data stays in its region).",
        )


def _host(option: Any, key: Key, warn: Warn) -> str | None:
    raw = _env("FITA_HOST") or option
    host = safe_host(raw) if raw else region_host(key.region)
    if not host:
        warn(
            "init:host",
            "the host must use HTTPS (HTTP only for localhost): the key cannot cross the network "
            "unencrypted. The SDK stays off.",
        )
        return None
    return host


def _policy(option: object, warn: Warn) -> Policy:
    policy = make_policy(option)
    if policy.refused:
        warn(
            "init:allow",
            f"redact.allow cannot release {', '.join(policy.refused)}: passwords, tokens, keys, "
            "authorization and cookies never leave the app.",
        )
    return policy


def _server_name() -> str:
    try:
        return socket.gethostname()
    except Exception:
        return ""


def _sample_rate(option: object, warn: Warn) -> float | None:
    """The fraction of requests that become traces: ``FITA_SAMPLE_RATE`` wins over the code. ``None`` when
    neither of them says (then the one from ``fita.tracing.start`` applies, or 1)."""
    from_env = _env("FITA_SAMPLE_RATE")
    value: Any = from_env if from_env is not None else option
    if value is None:
        return None
    try:
        if isinstance(value, bool):
            raise ValueError
        rate = float(value)
        if rate != rate or rate in (float("inf"), float("-inf")):
            raise ValueError
    except (TypeError, ValueError):
        warn("init:sample_rate", f"sample_rate {value!r} is not a number between 0 and 1; using 1.")
        return 1.0
    inside = min(1.0, max(0.0, rate))
    if rate != inside:
        warn("init:sample_rate", f"sample_rate {rate} is outside 0 to 1; using {inside}.")
    return inside


def _batch(option: object, warn: Warn) -> Batch:
    """The batch: ``{"interval": s, "max_items": n, "max_bytes": n}``. The maximum number of items and
    bytes cannot exceed the default, and the interval stays between 0.1 s and 60 s: anything outside
    becomes the limit, with a warning."""
    if option is None:
        return BATCH
    if not isinstance(option, Mapping):
        warn("init:batch", "batch must be a dictionary (interval, max_items, max_bytes); using the default.")
        return BATCH
    notes: list[str] = []
    unknown = [str(k) for k in option if k not in Batch._fields]
    if unknown:
        notes.append(f"ignored: {', '.join(sorted(unknown))}")

    def number(name: str, low: float, high: float, default: float) -> float:
        value = option.get(name)
        if value is None:
            return default
        if isinstance(value, bool) or not isinstance(value, (int, float)) or value != value:
            notes.append(f"{name} is not a number, using {default:g}")
            return default
        if value < low or value > high:
            bound = low if value < low else high
            notes.append(f"{name} {value:g} is outside {low:g} to {high:g}, using {bound:g}")
            return bound
        return float(value)

    batch = Batch(
        interval=number("interval", 0.1, 60.0, BATCH.interval),
        max_items=int(number("max_items", 1, BATCH.max_items, BATCH.max_items)),
        max_bytes=int(number("max_bytes", 1024, BATCH.max_bytes, BATCH.max_bytes)),
    )
    if notes:
        warn("init:batch", f"batch: {'; '.join(notes)}.")
    return batch
