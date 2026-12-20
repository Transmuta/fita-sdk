"""Turning an integration on when the app imports its library, without importing anything first.

``fita.init`` usually runs before the app's ``import django`` (or ``flask``, ``celery``). Instead of
importing the library to see whether it exists (which would make an app that does not use it load code for
nothing), the SDK waits for the app to import the module that matters (``django.core.signals``,
``flask.signals``, ``celery.signals``) and connects to its signals right after it loads. If the module was
already loaded at ``init``, it connects right away.

The module is loaded by Python's normal mechanism: the finder here only asks the other finders (in the same
order) where it is, and wraps the loader to run the hook after ``exec_module``. Anything out of the ordinary
(a loader without ``exec_module``, a module without a file) and the finder steps aside: the import goes on
as it would without the SDK. The hook never lets an error reach the app's import.
"""

from __future__ import annotations

import sys
import threading
from collections.abc import Callable
from typing import Any

Hook = Callable[[Any], None]


class _Loader:
    """The real loader, with the hook after ``exec_module``."""

    def __init__(self, loader: Any, run: Callable[[Any], None]) -> None:
        self._loader = loader
        self._run = run

    def create_module(self, spec: Any) -> Any:
        return self._loader.create_module(spec)

    def exec_module(self, module: Any) -> None:
        try:
            self._loader.exec_module(module)
        finally:
            # the module points back to the real loader, as if the SDK did not exist
            try:
                if getattr(module, "__loader__", None) is self:
                    module.__loader__ = self._loader
                spec = getattr(module, "__spec__", None)
                if spec is not None and spec.loader is self:
                    spec.loader = self._loader
            except Exception:
                pass
        self._run(module)

    def __getattr__(self, name: str) -> Any:
        return getattr(self._loader, name)


class _Finder:
    """The finder that only watches: it comes first in ``sys.meta_path`` and returns what the others would
    return, with the loader wrapped for the modules being waited for."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._hooks: dict[str, list[Hook]] = {}
        self._local = threading.local()

    def add(self, name: str, hook: Hook) -> None:
        """Waits for the module ``name``."""
        with self._lock:
            self._hooks.setdefault(name, []).append(hook)

    def remove(self, name: str, hook: Hook) -> bool:
        """Removes the hook; ``True`` if none is left."""
        with self._lock:
            hooks = self._hooks.get(name, [])
            if hook in hooks:
                hooks.remove(hook)
            if not hooks:
                self._hooks.pop(name, None)
            return not self._hooks

    def find_spec(self, fullname: str, path: Any = None, target: Any = None) -> Any:
        """Only the modules being waited for: asks the other finders, and wraps the loader that comes back."""
        if fullname not in self._hooks or getattr(self._local, "busy", False):
            return None
        self._local.busy = True
        try:
            spec = None
            found_self = False
            for finder in list(sys.meta_path):
                if finder is self:
                    found_self = True
                    continue
                if not found_self:
                    continue
                find = getattr(finder, "find_spec", None)
                if find is None:
                    continue
                spec = find(fullname, path, target)
                if spec is not None:
                    break
            if spec is None or spec.loader is None or not hasattr(spec.loader, "exec_module"):
                return spec
            spec.loader = _Loader(spec.loader, lambda module: self._fire(fullname, module))
            return spec
        except Exception:
            return None
        finally:
            self._local.busy = False

    def _fire(self, name: str, module: Any) -> None:
        with self._lock:
            hooks = list(self._hooks.get(name, []))
        for hook in hooks:
            try:
                hook(module)
            except Exception:
                pass

    def invalidate_caches(self) -> None:
        pass


_finder = _Finder()
_installed = False
_install_lock = threading.Lock()


def when_imported(name: str, hook: Hook) -> Callable[[], None]:
    """Runs ``hook(module)`` when the app imports ``name`` (or now, if it is already imported). Returns the
    function that undoes it."""
    global _installed
    module = sys.modules.get(name)
    if module is not None:
        try:
            hook(module)
        except Exception:
            pass
        return lambda: None
    with _install_lock:
        _finder.add(name, hook)
        if not _installed:
            sys.meta_path.insert(0, _finder)
            _installed = True

    def undo() -> None:
        global _installed
        with _install_lock:
            if _finder.remove(name, hook) and _installed:
                try:
                    sys.meta_path.remove(_finder)
                except ValueError:
                    pass
                _installed = False

    return undo


def connect_signals(*wired: tuple[Any, Callable[..., None]]) -> Callable[[], None]:
    """Connects each function to its signal (Flask's and Celery's have the same shape). Returns the function
    that disconnects them."""
    for signal, receiver in wired:
        signal.connect(receiver, weak=False)

    def undo() -> None:
        for signal, receiver in wired:
            try:
                signal.disconnect(receiver)
            except Exception:
                pass

    return undo
