"""A fake ingest server, on the machine itself: keeps what arrives and answers like Fita."""

from __future__ import annotations

import gzip
import json
import threading
import time
from dataclasses import dataclass, field
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Any


@dataclass
class Received:
    method: str
    path: str
    query: str
    headers: dict[str, str]
    body: str

    def json(self) -> Any:
        return json.loads(self.body)


@dataclass
class FakeIngest:
    url: str = ""
    received: list[Received] = field(default_factory=list)
    rules: list[Any] = field(default_factory=list)
    etag: str = '"v1"'
    status: dict[str, int] = field(default_factory=dict)
    headers: dict[str, dict[str, str]] = field(default_factory=dict)
    delay: float = 0.0
    lock: threading.Lock = field(default_factory=threading.Lock)
    server: ThreadingHTTPServer | None = None

    def start(self) -> FakeIngest:
        ingest = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args: Any) -> None:
                pass

            def _handle(self) -> None:
                length = int(self.headers.get("content-length") or 0)
                raw = self.rfile.read(length) if length else b""
                if self.headers.get("content-encoding") == "gzip":
                    raw = gzip.decompress(raw)
                path, _, query = self.path.partition("?")
                with ingest.lock:
                    ingest.received.append(
                        Received(
                            method=self.command,
                            path=path,
                            query=query,
                            headers={k.lower(): v for k, v in self.headers.items()},
                            body=raw.decode("utf-8"),
                        )
                    )
                if ingest.delay:
                    time.sleep(ingest.delay)
                forced = ingest.status.get(path)
                if forced:
                    self.send_response(forced)
                    self.send_header("content-type", "application/json")
                    for k, v in ingest.headers.get(path, {}).items():
                        self.send_header(k, v)
                    body = json.dumps({"error": {"code": "forced", "message": "test"}}).encode()
                    self.send_header("content-length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                    return
                if path == "/v1/flags/rules":
                    if self.headers.get("if-none-match") == ingest.etag:
                        self.send_response(304)
                        self.end_headers()
                        return
                    body = json.dumps({"flags": ingest.rules}).encode()
                    self.send_response(200)
                    self.send_header("content-type", "application/json")
                    self.send_header("etag", ingest.etag)
                elif path.startswith("/api/"):
                    body = b'{"id":"x"}'
                    self.send_response(200)
                    self.send_header("content-type", "application/json")
                else:
                    body = b'{"accepted":1}'
                    self.send_response(202)
                    self.send_header("content-type", "application/json")
                self.send_header("content-length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            do_GET = _handle
            do_POST = _handle

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.server.daemon_threads = True
        self.url = f"http://127.0.0.1:{self.server.server_address[1]}"
        threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True).start()
        return self

    def close(self) -> None:
        if self.server is not None:
            self.server.shutdown()
            self.server.server_close()

    def at(self, path: str) -> list[Received]:
        with self.lock:
            return [r for r in self.received if r.path == path]

    def wait_for(self, path: str, count: int = 1, timeout: float = 5.0) -> list[Received]:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            found = self.at(path)
            if len(found) >= count:
                return found
            time.sleep(0.01)
        raise AssertionError(f"expected {count} at {path}, got {len(self.at(path))}")

    def items(self, path: str) -> list[Any]:
        """The items of all the JSON lists that arrived at ``path``."""
        out: list[Any] = []
        for r in self.at(path):
            out.extend(r.json())
        return out
