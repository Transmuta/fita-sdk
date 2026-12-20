"""Evaluating a flag for a user, exactly as Fita does.

The cases in ``contract/flags.json`` are computed by the API, and every SDK that decides on the server has
to reach the same answer. When you change any line here, run the contract.

Bucketing is fixed: the user's bucket is the first 4 bytes of the SHA-256 of ``"<flag>:<id>"``, modulo
10,000, and the bucket for the split is the one of ``"<flag>:split:<id>"``. Two things to watch when porting:

- the order of the variants in the split is by UTF-8 bytes (Erlang's order), not by characters;
- rounding is Elixir's: halves go away from zero.
"""

from __future__ import annotations

import hashlib
import math
import re
from collections.abc import Mapping
from typing import Any

_SURROGATE = re.compile("[\ud800-\udfff]")


def _utf8(value: str) -> bytes:
    """The text as UTF-8, the way JS would do it: one half of a surrogate pair on its own becomes U+FFFD."""
    try:
        return value.encode("utf-8")
    except UnicodeEncodeError:
        return _SURROGATE.sub("�", value).encode("utf-8")


def _is_number(value: object) -> bool:
    return isinstance(value, (int, float)) and not isinstance(value, bool)


def _js_number(value: float) -> str:
    """JS's ``String(n)``, which is what the API's ``text/1`` does with a number: 30.0 becomes "30"."""
    if value == 0:
        return "0"
    if value.is_integer() and abs(value) < 1e21:
        return str(int(value))
    text = repr(value)
    sign = "-" if text.startswith("-") else ""
    text = text.lstrip("-")
    mantissa, _, exponent = text.partition("e")
    whole, _, fraction = mantissa.partition(".")
    digits = (whole + fraction).lstrip("0")
    point = len(digits) + (int(exponent) if exponent else 0) - len(fraction)
    digits = digits.rstrip("0") or "0"
    k, n = len(digits), point
    if k <= n <= 21:
        out = digits + "0" * (n - k)
    elif 0 < n <= 21:
        out = f"{digits[:n]}.{digits[n:]}"
    elif -6 < n <= 0:
        out = "0." + "0" * (-n) + digits
    else:
        e = n - 1
        out = digits[0] + (f".{digits[1:]}" if k > 1 else "") + f"e{'+' if e >= 0 else '-'}{abs(e)}"
    return sign + out


def text(value: object) -> str:
    """A value as text, like the API's ``text/1``: numbers and booleans become text; anything else,
    empty."""
    if isinstance(value, str):
        return value
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, int):
        return str(value)
    if isinstance(value, float) and math.isfinite(value):
        return _js_number(value)
    return ""


def bucket(key: str, id: str) -> int:
    """The bucket of ``id`` in the flag ``key``, from 0 to 9999."""
    digest = hashlib.sha256(_utf8(f"{key}:{id}")).digest()
    return int.from_bytes(digest[:4], "big") % 10_000


def _round(n: float) -> int:
    """Elixir's ``round/1``: halves go away from zero."""
    a = abs(n)
    f = math.floor(a)
    r = f + 1 if a - f >= 0.5 else f
    return int(-r if n < 0 else r)


def _inside(key: str, id: str, percent: object) -> bool:
    # at 100 and above, everyone is in (with or without an id), as Fita decides
    if _is_number(percent) and percent >= 100:  # type: ignore[operator]
        return True
    if id == "":
        return False
    if not _is_number(percent) or not math.isfinite(percent):  # type: ignore[arg-type]
        return False
    return bucket(key, id) < _round(percent * 100)  # type: ignore[operator]


def _split(key: str, id: str, shares: object) -> str | None:
    point = 0 if id == "" else bucket(f"{key}:split", id)
    items = shares.items() if isinstance(shares, Mapping) else []
    entries = sorted(
        ((str(name), pct) for name, pct in items if _is_number(pct) and pct > 0),
        key=lambda entry: _utf8(entry[0]),
    )
    upto = 0
    for variant, pct in entries:
        upto += _round(pct * 100)
        if point < upto:
            return variant
    return None


def _matches(who: object, context: Mapping[str, Any]) -> bool:
    if not isinstance(who, Mapping):
        return False
    kind = who.get("kind")
    if kind == "everyone":
        return True
    if kind == "people":
        if "value" not in who:
            return False
        wanted = [item.strip() for item in text(who["value"]).split(",")]
        wanted = [item for item in wanted if item != ""]
        email = text(context.get("email"))
        return text(context.get("id")) in wanted or (email != "" and email in wanted)
    if kind == "company":
        if "value" not in who:
            return False
        company = text(who["value"])
        return company != "" and text(context.get("company")) == company
    if kind == "property":
        if not ("prop" in who and "op" in who and "value" in who):
            return False
        properties = context.get("properties")
        actual = text(properties.get(text(who["prop"]))) if isinstance(properties, Mapping) else ""
        if who["op"] == "!=":
            return actual != text(who["value"])
        return actual == text(who["value"])
    if kind == "device":
        return "value" in who and text(context.get("device")) == text(who["value"])
    if kind == "cohort":
        if "value" not in who:
            return False
        cohorts = context.get("cohorts")
        listed = cohorts if isinstance(cohorts, list) else [] if cohorts is None else [cohorts]
        wanted_cohort = text(who["value"])
        return any(isinstance(c, str) and c == wanted_cohort for c in listed)
    return False


def _decide(flag: Mapping[str, Any], context: Mapping[str, Any]) -> str | None:
    id = text(context.get("id"))
    key = text(flag.get("key"))
    rules = flag.get("rules")
    for rule in rules if isinstance(rules, list) else []:
        if not isinstance(rule, Mapping):
            continue
        who = rule.get("who")
        if _matches({} if who is None else who, context) and _inside(key, id, rule.get("percent")):
            shares = rule.get("split")
            variant = _split(key, id, {} if shares is None else shares)
            if variant is not None:
                return variant
    return None


def evaluate(flag: Mapping[str, Any], context: Mapping[str, Any]) -> dict[str, str]:
    """The variant and the value the user gets: ``{"variant": ..., "value": ...}``."""
    fallback = flag.get("fallback")
    if flag.get("on") is True:
        variant = _decide(flag, context)
        if variant is None:
            rest = flag.get("rest")
            variant = rest if rest is not None else fallback
    else:
        variant = fallback
    variants = flag.get("variants")
    variants = [v for v in variants if isinstance(v, Mapping)] if isinstance(variants, list) else []
    if not any(v.get("key") == variant for v in variants):
        variant = fallback
    found = next((v for v in variants if v.get("key") == variant and v.get("value") is not None), None)
    value = found.get("value") if found is not None else None
    return {"variant": variant, "value": value if value is not None else ""}  # type: ignore[dict-item]


def cites_cohort(flag: Mapping[str, Any]) -> bool:
    """Do this flag's rules need the cohort (which only the API knows)?"""
    rules = flag.get("rules")
    return (
        flag.get("on") is True
        and isinstance(rules, list)
        and any(
            isinstance(rule, Mapping) and isinstance(rule.get("who"), Mapping) and rule["who"].get("kind") == "cohort"
            for rule in rules
        )
    )


def is_flag_rules(value: object) -> bool:
    """Does the flag have the shape ``GET /v1/flags/rules`` delivers?"""
    return (
        isinstance(value, Mapping)
        and isinstance(value.get("key"), str)
        and isinstance(value.get("fallback"), str)
        and isinstance(value.get("on"), bool)
        and isinstance(value.get("variants"), list)
        and isinstance(value.get("rules"), list)
    )
