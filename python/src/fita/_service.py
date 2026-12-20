"""The service name, when the app does not say it: the project name in ``pyproject.toml``.

The order (https://fita.sh/docs/sdk, "Configuration"): ``service`` in the code or ``FITA_SERVICE``,
OpenTelemetry's ``OTEL_SERVICE_NAME``, the name of the app's package and only then ``python``. The app's
package is the ``[project] name`` (or ``[tool.poetry] name``) in the ``pyproject.toml`` of the folder the app
runs in, up to two folders above it, or the main script's folder. It only reads the file and never runs
anything from it; if anything looks odd, the next one in line decides the name.
"""

from __future__ import annotations

import os
import re
import sys

_MAX_BYTES = 512 * 1024
_NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,127}", re.ASCII)
_TABLE = re.compile(r"^\s*\[([^\[\]]+)\]\s*(?:#.*)?$")
_KEY = re.compile(r"""^\s*name\s*=\s*(["'])([^"']*)\1\s*(?:#.*)?$""")


def _from_toml(text: str) -> str | None:
    try:
        import tomllib  # Python 3.11 or later
    except ImportError:
        return _from_text(text)
    try:
        data = tomllib.loads(text)
    except Exception:
        return None
    for path in (("project", "name"), ("tool", "poetry", "name")):
        value: object = data
        for part in path:
            value = value.get(part) if isinstance(value, dict) else None
        if isinstance(value, str):
            return value
    return None


def _from_text(text: str) -> str | None:
    """Python 3.10 has no ``tomllib``: reads the ``name =`` of the ``[project]`` table (or
    ``[tool.poetry]``), line by line."""
    table = ""
    found: dict[str, str] = {}
    for line in text.splitlines():
        m = _TABLE.match(line)
        if m:
            table = m.group(1).strip()
            continue
        if table in ("project", "tool.poetry") and table not in found:
            k = _KEY.match(line)
            if k:
                found[table] = k.group(2)
    return found.get("project") or found.get("tool.poetry")


def _read(directory: str) -> str | None:
    path = os.path.join(directory, "pyproject.toml")
    try:
        if not os.path.isfile(path) or os.path.getsize(path) > _MAX_BYTES:
            return None
        with open(path, encoding="utf-8") as f:
            name = _from_toml(f.read())
    except Exception:
        return None
    return name if isinstance(name, str) and _NAME.fullmatch(name) else None


def _candidates() -> list[str]:
    out: list[str] = []
    try:
        here = os.getcwd()
        out.extend([here, os.path.dirname(here), os.path.dirname(os.path.dirname(here))])
    except Exception:
        pass
    main = getattr(sys.modules.get("__main__"), "__file__", None)
    if isinstance(main, str):
        out.append(os.path.dirname(os.path.abspath(main)))
    seen: list[str] = []
    for d in out:
        if d and d not in seen:
            seen.append(d)
    return seen


def discover_service() -> str | None:
    """The name of the app's project, or ``None``."""
    for directory in _candidates():
        name = _read(directory)
        if name:
            return name
    return None
