"""What applies inside a request, a job or a ``with fita.with_user(id):``.

There are two things, because they open and close apart: the ``Scope`` (the user and the flags looked up) and the
``Context`` (the fields of ``with_fields``, the breadcrumbs, the device and the route). A ``with_user`` in the
middle of a request changes the user and keeps the request's trail.
"""

from __future__ import annotations

from collections.abc import Callable, Mapping
from contextvars import ContextVar, Token
from dataclasses import dataclass, field, replace
from typing import Any, NamedTuple

from . import _bridge
from ._block import Block
from ._person import device_of, person_id
from ._trail import Trail

MAX_ID = 256

# where an error that left a scope keeps it, on the error itself
_LEFT = "__fita_scope__"


@dataclass
class Scope:
    """The user (``user``, empty while it is not known yet) and the flags looked up. ``resolve`` finds the
    framework's user (the ``request.user`` the app has already loaded), the first time it is needed."""

    user: dict[str, Any]
    flags: dict[str, str] = field(default_factory=dict)
    resolve: Callable[[], str | None] | None = None

    def person(self) -> str | None:
        """The user's id: the one from ``with_user``, or the one the framework has already loaded (with no
        extra query). Once found, it stays in the scope and goes to the trace's span."""
        known = self.user.get("id")
        if known:
            return str(known)
        if self.resolve is None:
            return None
        try:
            found = self.resolve()
        except Exception:
            found = None
        uid = person_id(found)[:MAX_ID]
        if not uid:
            return None
        self.user["id"] = uid
        self.resolve = None
        _bridge.traced(lambda t: t.on_user(uid))
        return uid


@dataclass
class Context:
    """What surrounds the code besides the user. ``route`` finds the framework's route (``/orders/{id}``), which is
    only known once its router has run."""

    fields: dict[str, Any] = field(default_factory=dict)
    trail: Trail = field(default_factory=Trail)
    device: str | None = None
    method: str | None = None
    route: Callable[[], str | None] | None = None

    def path(self) -> str | None:
        """The request's route, never its address."""
        try:
            return self.route() if self.route is not None else None
        except Exception:
            return None


class Left(NamedTuple):
    """What was around an error when it left a scope."""

    scope: Scope | None
    context: Context | None
    span: tuple[str, str] | None


class Scopes:
    """The current scope and context of one client. Being ``contextvars``, each task and each request has its own."""

    def __init__(self) -> None:
        self._scope: ContextVar[Scope | None] = ContextVar(f"fita_scope_{id(self)}", default=None)
        self._context: ContextVar[Context | None] = ContextVar(f"fita_context_{id(self)}", default=None)

    @property
    def scope(self) -> Scope | None:
        return self._scope.get()

    @property
    def context(self) -> Context | None:
        return self._context.get()

    def enter(self, scope: Scope | None, context: Context | None) -> Tokens:
        """Makes both the current ones. Returns what ``leave`` needs."""
        return self._scope.set(scope), self._context.set(context)

    def leave(self, tokens: Tokens) -> None:
        reset: tuple[Callable[[], None], ...] = (
            lambda: self._scope.reset(tokens[0]),
            lambda: self._context.reset(tokens[1]),
        )
        for undo in reset:
            try:
                undo()
            except ValueError:
                # it ended in another context (a request finished by another task): it ends with that one
                pass

    def remember(self, error: BaseException | None) -> None:
        """Keeps on an error that leaves a scope what was around it: the framework's error handler runs outside, and
        it is the one that sends the 500. The first one counts, the closest to where it happened."""
        if error is None or left(error) is not None:
            return
        try:
            setattr(error, _LEFT, Left(self.scope, self.context, _bridge.traced(lambda t: t.current())))
        except Exception:
            # an error that does not accept attributes goes without the user
            pass


Tokens = tuple[Token[Scope | None], Token[Context | None]]


def left(error: object) -> Left | None:
    """What ``remember`` kept on the error."""
    try:
        found = error.__dict__.get(_LEFT) if isinstance(error, BaseException) else None
    except Exception:
        return None
    return found if isinstance(found, Left) else None


def read_agent(agent: object) -> str | None:
    """The device in the request's ``User-Agent``."""
    if isinstance(agent, bytes):
        agent = agent.decode("latin-1")
    return device_of(agent)


class _Around(Block):
    """A block that changes the scope or the context."""

    def __init__(self, scopes: Scopes) -> None:
        super().__init__()
        self._scopes = scopes
        self._now: tuple[Scope | None, Context | None] | None = None

    def _activate(self) -> Tokens | None:
        return self._scopes.enter(*self._now) if self._now is not None else None

    def _deactivate(self, token: Any) -> None:
        if token is not None:
            self._scopes.leave(token)

    def _close(self, error: BaseException | None) -> None:
        self._scopes.remember(error)


class UserBlock(_Around):
    """``fita.with_user(id)``: what runs inside belongs to the user. With nobody, nothing changes."""

    def __init__(self, scopes: Scopes, user: dict[str, Any]) -> None:
        super().__init__(scopes)
        self._user = user

    def _again(self) -> UserBlock:
        return UserBlock(self._scopes, self._user)

    def _open(self) -> None:
        if self._user.get("id"):
            # a user outside any request (a job, a script) gets a context too, for the breadcrumbs
            self._now = (Scope(user=dict(self._user)), self._scopes.context or Context())

    def _activate(self) -> Tokens | None:
        tokens = super()._activate()
        if tokens is not None:
            _bridge.traced(lambda t: t.on_user(self._user["id"]))
        return tokens


class FieldsBlock(_Around):
    """``fita.with_fields(...)``: the fields go in every log and error inside. The trail is the request's."""

    def __init__(self, scopes: Scopes, fields: Mapping[str, Any]) -> None:
        super().__init__(scopes)
        self._fields = fields

    def _again(self) -> FieldsBlock:
        return FieldsBlock(self._scopes, self._fields)

    def _open(self) -> None:
        around = self._scopes.context or Context()
        self._now = (self._scopes.scope, replace(around, fields={**around.fields, **self._fields}))
