"""The configuration of ``fita.init``: reads the options and the environment, which wins over the code, and
warns about what is not valid. A simple mistake (a number out of range, an unknown name) becomes the
default; without a good key or a safe address, the SDK does not turn on."""

from __future__ import annotations

import os
import socket
from collections.abc import Callable, Mapping
from dataclasses import dataclass
from typing import Any, NamedTuple

from ._burst import BurstLimits, burst_limits
from ._ignore import Matcher, ignore_matchers
from ._keys import Key, parse_key, region_host, safe_host
from ._metrics import metrics_mode
from ._person import keep_names
from ._redact import Policy, make_policy
from ._routine import ignored_paths, read_path_list, read_switch
from ._service import discover_service
from ._targets import Target, read_targets

# (topic, message)
Warn = Callable[[str, str], None]

LEVELS = {"debug": 0, "info": 1, "warn": 2, "error": 3}
REGIONS = ("br", "us", "de")
MAX_BUFFER = 10 * 1024 * 1024
FLAGS_INTERVAL = 30.0
MIN_FLAGS_INTERVAL, MAX_FLAGS_INTERVAL = 1.0, 3600.0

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
    burst: BurstLimits
    ignore_errors: list[Matcher]
    breadcrumbs: bool
    full_paths: bool
    keep_properties: list[str]
    ignored_paths: list[str]
    ignore_static: bool
    targets: list[Target]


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
    release = _env("FITA_RELEASE") or options["release"] or next((v for v in map(_env, _RELEASE_VARS) if v), None)
    if not release and env != "development":
        warn(
            "init:release",
            "no release: set FITA_RELEASE to this deploy's commit (or `release` in fita.init), so Fita can tell which "
            "deploy an error started in. In Kubernetes, which reports no commit, put it in the image at build time or "
            "in the pod's env from a label: https://fita.sh/docs/sdk#release",
        )
    before_send = options["before_send"]
    if before_send is not None and not callable(before_send):
        warn("init:before_send", "before_send must be a function: everything is sent as it is.")
    crumbs = options["breadcrumbs"]
    static = read_switch(_env("FITA_IGNORE_STATIC_ASSETS"))
    return Config(
        key=key,
        host=host,
        service=_env("FITA_SERVICE")
        or options["service"]
        or _env("OTEL_SERVICE_NAME")
        or discover_service()
        or "python",
        env=env,
        release=release,
        min_level=_level(options["log_level"], "info" if env == "production" else "debug", warn),
        dry_run=env == "development",
        sample_rate=_sample_rate(options["sample_rate"], warn),
        capture_user=options["capture_user"] is not False,
        capture_uncaught=options["capture_uncaught"] is not False,
        before_send=before_send if callable(before_send) else None,
        policy=_policy(options["redact"], warn),
        flags_interval=_within(
            "flags_interval",
            options["flags_interval"],
            (MIN_FLAGS_INTERVAL, MAX_FLAGS_INTERVAL),
            FLAGS_INTERVAL,
            warn,
        ),
        server_name=_server_name(),
        batch=_batch(options["batch"], warn),
        max_buffer=_buffer(options["buffer_bytes"], warn),
        metrics=metrics_mode(
            options["metrics"],
            _env("FITA_METRICS"),
            key.kind == "public",
            lambda message: warn("init:metrics", message),
        ),
        burst=burst_limits(options["burst"], lambda message: warn("init:burst", message)),
        ignore_errors=ignore_matchers(options["ignore_errors"], lambda message: warn("init:ignore_errors", message)),
        breadcrumbs=crumbs is not False,
        full_paths=isinstance(crumbs, Mapping) and crumbs.get("full_paths") is True,
        keep_properties=keep_names(options["keep_properties"], lambda message: warn("init:keep_properties", message)),
        ignored_paths=_ignored_paths(options["ignore_paths"], options["trace_routine"], warn),
        ignore_static=static if static is not None else options["ignore_static_assets"] is not False,
        targets=read_targets(
            _env("FITA_TRACE_PROPAGATION_TARGETS") or options["trace_propagation_targets"],
            lambda message: warn("init:targets", message),
        ),
    )


def _env(name: str) -> str | None:
    return os.environ.get(name, "").strip() or None


def _level(option: object, standard: str, warn: Warn) -> int:
    given = _env("FITA_LOG_LEVEL") or option
    if given is None or given == "":
        return LEVELS[standard]
    found = LEVELS.get(str(given).strip().lower())
    if found is None:
        warn(
            "init:log_level",
            f"the log_level {given!r} does not exist ({', '.join(LEVELS)}): using {standard}.",
        )
        return LEVELS[standard]
    return found


def _within(name: str, value: object, limits: tuple[float, float], default: float, warn: Warn) -> float:
    """A number between the limits: outside, it becomes the limit, and what is not a number, the default. Each wrong
    value has a warning of its own."""
    if value is None:
        return default
    low, high = limits
    if isinstance(value, bool) or not isinstance(value, (int, float)) or value != value:
        warn(f"init:{name}", f"{name} must be a number: using {default:g}.")
        return default
    inside = min(high, max(low, value))
    if inside != value:
        warn(f"init:{name}", f"{name} goes from {low:g} to {high:g}, and {value:g} is outside: using {inside:g}.")
    return float(inside)


def _buffer(option: object, warn: Warn) -> int:
    if option is None or (isinstance(option, int) and not isinstance(option, bool) and option > 0):
        return option or MAX_BUFFER
    warn("init:buffer_bytes", f"buffer_bytes must be a whole number above 0: using {MAX_BUFFER}.")
    return MAX_BUFFER


def _ignored_paths(option: object, trace_routine: object, warn: Warn) -> list[str]:
    """The paths that become neither a trace nor a metric: the health checks and the scrape of the metrics, plus the
    app's (``FITA_IGNORE_PATHS`` and ``ignore_paths``)."""
    own: list[object] = []
    if isinstance(option, (list, tuple, set, frozenset)) and all(isinstance(item, str) for item in option):
        own = list(option)
    elif option is not None:
        warn("init:ignore_paths", "ignore_paths must be a list of paths: only the default ones are left out.")
    keep = read_switch(_env("FITA_TRACE_ROUTINE"))
    return ignored_paths(
        [*own, *read_path_list(_env("FITA_IGNORE_PATHS"))], keep if keep is not None else trace_routine is True
    )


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
    if not _is_redact(option):
        warn(
            "init:redact",
            'redact must be a list of field names or {"fields": [...], "allow": [...], "patterns": bool}: what is not '
            "one of these was left out.",
        )
    policy = make_policy(option)
    if policy.released:
        warn(
            "init:allow",
            f"redact.allow lets {', '.join(policy.released)} through: the value goes to Fita in the clear.",
        )
    return policy


def _is_redact(option: object) -> bool:
    if option is None or isinstance(option, (list, tuple)):
        return True
    return (
        isinstance(option, Mapping)
        and all(isinstance(option.get(name, []), (list, tuple)) for name in ("fields", "allow"))
        and isinstance(option.get("patterns", True), bool)
        and set(option) <= {"fields", "allow", "patterns"}
    )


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
    unknown = [str(k) for k in option if k not in Batch._fields]
    if unknown:
        warn("init:batch", f"unknown name in batch, ignored: {', '.join(sorted(unknown))}.")

    def number(name: str, low: float, high: float, default: float) -> float:
        return _within(f"batch.{name}", option.get(name), (low, high), default, warn)

    return Batch(
        interval=number("interval", 0.1, 60.0, BATCH.interval),
        max_items=int(number("max_items", 1, BATCH.max_items, BATCH.max_items)),
        max_bytes=int(number("max_bytes", 1024, BATCH.max_bytes, BATCH.max_bytes)),
    )
