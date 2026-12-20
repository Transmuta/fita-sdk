"""What the integration tests share: the test client in place of ``fita._client`` (the integrations use the
one from ``fita.init``), and reading what reached the fake ingest."""

from __future__ import annotations

import io
import json
import os
import unittest
from typing import Any

import fita
from fita import Client

from .fake_ingest import FakeIngest
from .test_client import EVERYONE, KEY, toggle

__all__ = ["EVERYONE", "KEY", "Integration", "attrs", "toggle"]


def attrs(item: dict[str, Any]) -> dict[str, Any]:
    out = {}
    for a in item.get("attributes", []):
        [(kind, value)] = a["value"].items()
        out[a["key"]] = int(value) if kind == "intValue" else value
    return out


class Integration(unittest.TestCase):
    """A client turned on against the fake ingest, set as ``fita._client``."""

    options: dict[str, Any] = {}
    rules: list[Any] = []

    def setUp(self) -> None:
        self._env = {k: os.environ.pop(k) for k in [k for k in os.environ if k.startswith("FITA_")]}
        self.ingest = FakeIngest().start()
        self.ingest.rules = list(self.rules)
        self.stderr = io.StringIO()
        self.client = Client(stderr=self.stderr)
        # the package's functions (fita.info, fita.flag…) also become the test client's
        self._saved = {name: getattr(fita, name) for name in [*fita.__all__, "_client"] if name != "Client"}
        fita._client = self.client
        for name in self._saved:
            if name != "_client":
                setattr(fita, name, getattr(self.client, name))
        self.tracing: Any = None
        settings: dict[str, Any] = {
            "key": KEY,
            "host": self.ingest.url,
            "logging": False,
            "flush_on_exit": False,
            "service": "shop",
        }
        settings.update(self.options)
        self.client.init(**settings)
        if self.rules:
            self.assertTrue(self.client.ready(3))

    def tearDown(self) -> None:
        if self.tracing is not None:
            self.tracing.shutdown()
        self.client.close(0.5)
        for name, value in self._saved.items():
            setattr(fita, name, value)
        self.ingest.close()
        os.environ.update(self._env)

    def start_tracing(self, **options: Any) -> None:
        import fita.tracing

        self.tracing = fita.tracing.start(**options)

    def errors(self, count: int | None = None) -> list[dict[str, Any]]:
        """The error events that arrived (waiting for ``count``, when given)."""
        self.client.flush(3)
        if count:
            self.ingest.wait_for("/api/1/envelope/", count)
        return [json.loads(r.body.split("\n")[2]) for r in self.ingest.at("/api/1/envelope/")]

    def logs(self) -> list[dict[str, Any]]:
        self.client.flush(3)
        return self.ingest.items("/v1/logs")

    def spans(self) -> list[dict[str, Any]]:
        self.client.flush(3)
        out = []
        for req in self.ingest.at("/v1/traces"):
            for rs in req.json()["resourceSpans"]:
                for scope in rs["scopeSpans"]:
                    for span in scope["spans"]:
                        span["scope"] = scope["scope"]["name"]
                        out.append(span)
        return out

    def server_span(self) -> dict[str, Any]:
        [server] = [s for s in self.spans() if s["kind"] == 2]
        return server
