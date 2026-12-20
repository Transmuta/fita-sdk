"""What applies inside a request or a ``with fita.with_user(id):``: the user and the flags."""

from __future__ import annotations

from collections.abc import Callable
from contextvars import ContextVar, Token
from dataclasses import dataclass, field
from typing import Literal

from . import _bridge
from ._text import safe_str

MAX_ID = 256


@dataclass
class Scope:
    """The user (``user``, empty while it is not known yet) and the flags looked up. ``resolve`` finds the
    framework's user (the ``request.user`` the app has already loaded), the first time it is needed."""

    user: dict[str, str]
    flags: dict[str, str] = field(default_factory=dict)
    resolve: Callable[[], str | None] | None = None

    def person(self) -> str | None:
        """The user's id: the one from ``with_user``, or the one the framework has already loaded (with no
        extra query). Once found, it stays in the scope and goes to the trace's span."""
        known = self.user.get("id")
        if known:
            return known
        if self.resolve is None:
            return None
        try:
            found = self.resolve()
        except Exception:
            found = None
        if found is None or found == "":
            return None
        uid = safe_str(found)[:MAX_ID]
        self.user["id"] = uid
        self.resolve = None
        _bridge.traced(lambda t: t.on_user(uid))
        return uid


class UserScope:
    """``with fita.with_user(id):`` (and ``async with``): what runs inside belongs to the user ``id``. With an
    empty ``id``, nothing changes."""

    __slots__ = ("_current", "_token", "_user")

    def __init__(self, current: ContextVar[Scope | None], user: str) -> None:
        self._current = current
        self._user = user
        self._token: Token[Scope | None] | None = None

    def __enter__(self) -> None:
        if not self._user:
            return
        try:
            self._token = self._current.set(Scope(user={"id": self._user}))
            _bridge.traced(lambda t: t.on_user(self._user))
        except Exception:
            self._token = None

    def __exit__(self, *exc: object) -> Literal[False]:
        if self._token is not None:
            try:
                self._current.reset(self._token)
            except Exception:
                # the block ended in another context (a generator resumed by another task)
                pass
            self._token = None
        return False

    async def __aenter__(self) -> None:
        self.__enter__()

    async def __aexit__(self, *exc: object) -> Literal[False]:
        return self.__exit__(*exc)
