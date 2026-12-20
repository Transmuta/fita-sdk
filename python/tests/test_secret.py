"""The project's key does not show up in any dump: the ``repr`` of every object reachable from the public API,
``pickle``, and the stack with local variables (what rich, Sentry and ``pytest -l`` write)."""

from __future__ import annotations

import copy
import dataclasses
import pickle
import traceback
import types
import unittest
from typing import Any
from unittest import mock

import fita
from fita import Client, _bridge, _lanes, _transport

from .support import KEY, Integration

try:
    import opentelemetry.sdk  # noqa: F401

    HAS_OTEL = True
except ImportError:
    HAS_OTEL = False

PART = KEY[12:]


def reachable(*roots: Any) -> list[Any]:
    """Everything a dump reaches: the attributes, the items and what functions hold, only in the SDK's types and
    the language's (the process environment, which has FITA_KEY, belongs to the app)."""
    seen: dict[int, Any] = {}
    queue = list(roots)
    while queue:
        o = queue.pop()
        if id(o) in seen or isinstance(o, (type, types.ModuleType)):
            continue
        seen[id(o)] = o
        if isinstance(o, dict):
            queue += [*o.keys(), *o.values()]
        elif isinstance(o, (list, tuple, set, frozenset)):
            queue += list(o)
        elif isinstance(o, types.FunctionType):
            if o.__module__.startswith("fita") and o.__qualname__ != "Secret.__init__.<locals>.<lambda>":
                queue += [c.cell_contents for c in o.__closure__ or () if c.cell_contents is not None]
        elif isinstance(o, types.MethodType):
            queue += [o.__self__, o.__func__]
        elif type(o).__module__.startswith("fita"):
            queue += list(getattr(o, "__dict__", {}).values())
            queue += [getattr(o, s) for c in type(o).__mro__ for s in getattr(c, "__slots__", ()) if hasattr(o, s)]
    return list(seen.values())


class TheKey(Integration):
    def check(self, *roots: Any) -> None:
        found = reachable(*roots)
        self.assertGreater(len(found), 100)
        for o in found:
            for dump in (repr, str, lambda x: f"{x!r:>5}"):
                try:
                    text = dump(o)
                except Exception:
                    continue
                self.assertNotIn(PART, text, type(o))
            try:
                data = pickle.dumps(o)
            except Exception:
                continue
            self.assertNotIn(PART.encode(), data, type(o))

    def test_no_object_from_the_public_api_shows_it(self) -> None:
        self.client.info("hi")
        self.client.metric("queue", 1)
        self.check(*(getattr(fita, name) for name in fita.__all__ if name != "Client"), self.client, _bridge.sink)
        self.assertTrue(self.client.flush(3))
        # and it still goes in the header
        self.assertEqual(self.ingest.at("/v1/logs")[0].headers["authorization"], f"Bearer {KEY}")

    @unittest.skipUnless(HAS_OTEL, "without the tracing extra")
    def test_nor_with_tracing_on(self) -> None:
        self.start_tracing()
        self.check(self.client, self.tracing, _bridge.tracing, _bridge.sink)

    def test_nor_the_copies_of_the_settings(self) -> None:
        config = self.client._config
        assert config is not None
        self.assertNotIn(PART, repr(dataclasses.asdict(config)))
        self.assertNotIn(PART, repr(copy.deepcopy(config.key)))
        self.assertNotIn(PART, f"{config.key.value}")

    def test_nor_the_stack_with_the_local_variables(self) -> None:
        class Interrupted(BaseException):
            pass

        # a Ctrl-C in the middle of a request goes up the SDK's stack, with whatever each function was holding
        def stop(request: Any, timeout: float) -> Any:
            raise Interrupted

        config = self.client._config
        assert config is not None
        for name in ("http_send", "http_get", "http_post_json"):
            headers = _lanes.bearer(config)
            args = (b"{}",) if name != "http_get" else ()
            with mock.patch.object(_transport, "open_url", stop):
                try:
                    getattr(_transport, name)("http://127.0.0.1:9/x", headers, *args)
                except Interrupted as error:
                    text = "".join(traceback.TracebackException.from_exception(error, capture_locals=True).format())
                    self.assertIn(name, text)
                    self.assertNotIn(PART, text, name)
                else:
                    self.fail("the error did not propagate")

    def test_nor_the_refused_key_in_the_warning(self) -> None:
        for key in (KEY.replace("_sec_", "_api_"), KEY + "!"):
            client = Client(stderr=self.stderr)
            client.init(key=key)
        self.assertIn("the SDK stays off", self.stderr.getvalue())
        self.assertNotIn(PART, self.stderr.getvalue())


if __name__ == "__main__":
    unittest.main()
