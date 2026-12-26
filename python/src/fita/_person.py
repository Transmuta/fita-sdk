"""Who the user is, as the app says it (``identify``, ``with_user``), and the two things made of it
(``contract/person.json``): what decides a flag (``flag_context``) and what ``identify`` sends to be kept in
Analytics (``kept_traits``). The properties only decide flags; the ones the app names in ``keep_properties`` are
also kept, because a free field can hold what nobody meant to store."""

from __future__ import annotations

import math
import re
from collections.abc import Callable, Mapping, Sequence
from typing import Any, Literal

from ._text import safe_str

Property = str | int | float | bool
Device = Literal["mobile", "tablet", "desktop", "app", "bot", "other"]

# what an app that is not signed in writes by accident (`str(user_id)`)
_NOBODY = frozenset(("", "None", "undefined", "null", "NaN", "nan", "[object Object]"))

# what Python writes for an object that has no text of its own
_WITHOUT_TEXT = re.compile(r"<.* at 0x[0-9a-fA-F]+>")

# past this, a User-Agent is junk or an attack
_MAX_AGENT = 512
_BOT = re.compile(
    r"bot|crawl|spider|slurp|headless|curl/|wget/|python-requests|go-http-client|httpclient|java/|lighthouse|pingdom"
    r"|uptime|facebookexternalhit",
    re.IGNORECASE,
)
_DESKTOP = ("Windows", "CrOS", "Macintosh", "Mac OS X", "Linux", "X11")


def person_id(id: object) -> str:
    """The user's id as text, or ``""`` for nobody: ``with_user(user_id)`` without a sign-in must not put every
    visitor in one user called "None". An object without a text of its own (``<User object at 0x…>``, a coroutine
    nobody awaited) is not an id either."""
    if not isinstance(id, (str, int)) and _WITHOUT_TEXT.match(safe_str(id)):
        return ""
    text = safe_str(id)
    return "" if text.strip() in _NOBODY else text


def _is_property(value: object) -> bool:
    return isinstance(value, (str, bool, int)) or (isinstance(value, float) and math.isfinite(value))


def read_traits(**given: object) -> dict[str, Any]:
    """The traits the app gave: the texts, and the properties that are a text, a number or a boolean."""
    traits: dict[str, Any] = {name: value for name, value in given.items() if isinstance(value, str) and value}
    properties = given.get("properties")
    if isinstance(properties, Mapping):
        known = {name: value for name, value in properties.items() if isinstance(name, str) and _is_property(value)}
        if known:
            traits["properties"] = known
    return traits


def merge_traits(user: dict[str, Any], known: Mapping[str, Any]) -> None:
    """Adds what ``identify`` said to who the user already was: the new properties join the ones of
    ``with_user``."""
    properties = {**user.get("properties", {}), **known.get("properties", {})}
    user.update(known)
    if properties:
        user["properties"] = properties


def flag_context(user: Mapping[str, Any] | None, device: str | None) -> dict[str, Any]:
    """What a flag is decided with. ``device`` is the request's, for when the app did not say one."""
    known = user or {}
    context = {name: known[name] for name in ("id", "email", "company", "properties") if known.get(name)}
    where = known.get("device") or device
    return {**context, "device": where} if where else context


def kept_traits(traits: Mapping[str, Any], keep: Sequence[str]) -> dict[str, Any]:
    """The ``traits`` of the ``identify`` event: the properties, only those the app chose to keep."""
    out = {name: traits[name] for name in ("email", "company") if name in traits}
    properties = {name: value for name, value in traits.get("properties", {}).items() if name in keep}
    return {**out, "properties": properties} if properties else out


def keep_names(option: object, warn: Callable[[str], None]) -> list[str]:
    """The ``keep_properties`` option: a list of names."""
    if option is None:
        return []
    if not isinstance(option, (list, tuple, set, frozenset)):
        warn("keep_properties must be a list of property names: none is kept.")
        return []
    return [name.strip() for name in option if isinstance(name, str) and name.strip()]


def device_of(user_agent: object) -> str | None:
    """The device in a ``User-Agent``, as Fita reads it (``contract/devices.json``). The order matters: an iPad says
    "Mac OS X", and Android says "Linux"."""
    if not isinstance(user_agent, str) or not user_agent:
        return None
    agent = user_agent[:_MAX_AGENT]
    mobile = "Mobile" in agent
    if _BOT.search(agent):
        return "bot"
    if "iPad" in agent:
        return "tablet"
    if "iPhone" in agent or "iPod" in agent:
        return "mobile"
    if "Android" in agent:
        return "mobile" if mobile else "tablet"
    if any(word in agent for word in _DESKTOP):
        return "desktop"
    return "mobile" if mobile else "other"
