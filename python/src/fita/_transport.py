"""Sending and the queue: gathers, sends and keeps what did not go out.

Sending uses the standard library's ``urllib``, with the default TLS verification, a timeout and without
following redirects, and returns what to do: it worked, try again (network, 408, 429, 5xx, with the
``Retry-After`` when there is one) or give up (the rest of the 4xx: key rejected, plan without the product,
invalid body). Giving up means warning once and dropping it: repeating a 401 does not fix it and would waste
the app's network.

The queue gathers items and sends them together, on whichever comes first: 1 s, 500 items or 1 MB. Without a
connection, it keeps items up to the limit (10 MB on the server) and tries again in 1 s, 2 s, 4 s… up to
5 min. When full, it drops the lowest priority first (``debug``, then ``info``), and errors are the last to
go. Each queue sends from a daemon thread, which does not keep the process alive.
"""

from __future__ import annotations

import email.utils
import encodings.idna  # noqa: F401
import gzip
import json
import threading
import time
import urllib.error
import urllib.request
from collections.abc import Callable, Iterator, Mapping
from contextlib import contextmanager
from dataclasses import dataclass
from typing import Any

# `encodings.idna` is imported above because the first request would import it in the SDK's thread: a `fork` in the
# middle of it leaves the module locked in the child, and the child's first request stops there forever.
from ._keys import Secret
from ._threads import finalizing, start_daemon
from ._version import VERSION

# who is sending: the header of every request, the ``sdk`` of the error envelope and the scope of the metrics
USER_AGENT = f"fita-sh-python/{VERSION}"
SDK = {"name": "fita-sh.python", "version": VERSION}

MAX_BACKOFF = 5 * 60.0
GZIP_FROM = 1024


@dataclass(frozen=True)
class SendResult:
    """What to do with the batch: it worked, try again (``retry``) or give up, with the reason for the rejection."""

    ok: bool
    retry: bool = False
    retry_after: float | None = None
    status: int = 0
    code: str = ""


SENT = SendResult(ok=True)
RETRY = SendResult(ok=False, retry=True)


class _Redirected(urllib.error.URLError):
    """The server pointed to another address: that is a rejection, not a network failure."""

    def __init__(self, status: int) -> None:
        super().__init__(f"redirect refused ({status})")
        self.status = status


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    """Redirects are not followed: the key does not go to another address, nor again later."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):  # type: ignore[no-untyped-def]
        raise _Redirected(int(code))


_opener = urllib.request.build_opener(_NoRedirect)


def open_url(request: urllib.request.Request, timeout: float):  # type: ignore[no-untyped-def]
    """Opens the request through urllib, without following redirects."""
    return _opener.open(request, timeout=timeout)


def _retry_after(header: str | None) -> float | None:
    if not header:
        return None
    try:
        seconds = float(header)
    except ValueError:
        try:
            when = email.utils.parsedate_to_datetime(header)
            seconds = when.timestamp() - time.time()
        except (TypeError, ValueError, IndexError, OverflowError):
            return None
    if seconds != seconds or seconds <= 0:
        return None
    return min(seconds, MAX_BACKOFF)


def _refusal_code(status: int, body: bytes) -> str:
    try:
        code = json.loads(body[:4096].decode("utf-8"))["error"]["code"]
        return code[:64] if isinstance(code, str) else f"http_{status}"
    except Exception:
        return f"http_{status}"


@contextmanager
def _request(
    method: str, url: str, headers: Mapping[str, str | Secret], body: bytes | None, timeout: float
) -> Iterator[Any]:
    """The response to a request. This is the only place where the key becomes text. Whatever propagates and is
    not a network error (a Ctrl-C in the middle of sending) reaches the caller without the stack from here on
    down, which would have the key in its variables."""
    plain = {name: value.reveal() if isinstance(value, Secret) else value for name, value in headers.items()}
    request = urllib.request.Request(url, data=body, headers=plain, method=method)
    del plain
    try:
        response = open_url(request, timeout)
    except Exception:
        raise
    except BaseException as error:
        del request
        raise error.with_traceback(None)  # noqa: B904 (it is the same error, without the stack from here)
    del request
    with response:
        yield response


def http_send(url: str, headers: Mapping[str, str | Secret], body: bytes, timeout: float = 10.0) -> SendResult:
    """A ``POST`` through urllib, with a timeout and gzip from 1 KB up. Never raises."""
    send_headers = dict(headers)
    payload = body
    if len(body) >= GZIP_FROM:
        try:
            payload = gzip.compress(body, mtime=0)
            send_headers["content-encoding"] = "gzip"
        except Exception:
            payload = body
    try:
        with _request("POST", url, send_headers, payload, timeout) as response:
            response.read(65536)
            return SENT
    except urllib.error.HTTPError as error:
        status = error.code
        try:
            raw = error.read(4096) or b""
        except Exception:
            raw = b""
        finally:
            error.close()
        if status == 408 or status == 429 or (status >= 500 and status != 501):
            return SendResult(ok=False, retry=True, retry_after=_retry_after(error.headers.get("retry-after")))
        return SendResult(ok=False, retry=False, status=status, code=_refusal_code(status, raw))
    except _Redirected as error:
        # repeating does not change the destination: warn and drop, like a 4xx
        return SendResult(ok=False, retry=False, status=error.status, code="redirect")
    except Exception:
        return RETRY


class _Item:
    """An item in the queue, already in JSON."""

    __slots__ = ("data", "priority")

    def __init__(self, data: bytes, priority: int) -> None:
        self.data = data
        self.priority = priority


class Lane:
    """A send queue: logs, errors, events or spans, each with its own. ``parallel`` is how many requests may be on
    their way at once (the errors go one per request, and a burst has to arrive before the process ends). After a
    failure it is one, until Fita answers again."""

    def __init__(
        self,
        *,
        name: str,
        max_items: int,
        max_bytes: int,
        max_buffer: int,
        interval: float,
        send: Callable[[list[bytes]], SendResult],
        on_refused: Callable[[int, str], None],
        on_dropped: Callable[[int], None] | None = None,
        parallel: int = 1,
    ) -> None:
        self.name = name
        self._parallel = parallel
        self._max_items = max_items
        self._max_bytes = max_bytes
        self._max_buffer = max_buffer
        self._interval = interval
        self._send = send
        self._on_refused = on_refused
        self._on_dropped = on_dropped
        self._reset()

    def _reset(self) -> None:
        # reentrant: the GC can run in the middle of any computation here, and the __del__ of an app object
        # that logs comes back to this queue on the same thread
        self._cond = threading.Condition(threading.RLock())
        self._items: list[_Item] = []
        self._bytes = 0
        # the items on their way, which stay in the queue until Fita answers
        self._flying: set[int] = set()
        self._closed = False
        self._backoff = 0.0
        self._wake_at = 0.0
        self._due: float | None = None
        self._threads: set[threading.Thread] = set()
        # how many of them have nothing to do
        self._idle = 0

    def after_fork(self, keep: bool = False) -> None:
        """In the child of a ``fork``: the thread did not come along, and what was queued belongs to the parent.
        ``keep`` is for the child that sends it in the parent's place."""
        closed, items = self._closed, self._items
        self._reset()
        self._closed = closed
        for item in items if keep else ():
            self.push(item.data, item.priority)

    @property
    def closed(self) -> bool:
        """``close`` has already happened: whatever arrives is dropped."""
        return self._closed

    def push(self, data: bytes, priority: int) -> None:
        """One more item, already in JSON. ``priority``: 0 debug, 1 info, 2 warning, 3 error."""
        dropped = 0
        if finalizing():
            return
        with self._cond:
            if self._closed:
                return
            self._items.append(_Item(data, priority))
            self._bytes += len(data)
            if self._bytes > self._max_buffer:
                dropped = self._shed()
            now = time.monotonic()
            due = self._due
            if len(self._items) >= self._max_items or self._bytes >= self._max_bytes:
                # already due, it stays: the thread was woken for it
                self._due = now if due is None else min(due, now)
            elif due is None:
                self._due = now + self._interval
            self._ensure_thread()
            # Only when there is something for a thread to do: one that already waits for this moment would wake up at
            # every item, take the interpreter from the app and read the whole queue, to go back to waiting.
            if self._due != due or self._idle:
                self._cond.notify_all()
        if dropped and self._on_dropped:
            self._on_dropped(dropped)

    def request_flush(self) -> bool:
        """Asks for the send now, without waiting. ``False`` if there is no thread to send it (one cannot be
        created while the interpreter is shutting down), and whoever waits has to send it themselves."""
        with self._cond:
            if not self._items:
                return True
            self._wake_at = 0.0
            self._due = time.monotonic()
            started = self._ensure_thread()
            self._cond.notify_all()
            return started

    def wait(self, threaded: bool, deadline: float) -> bool:
        """Waits for the queue to empty until ``deadline`` (on the ``time.monotonic`` clock)."""
        if not threaded:
            return self._drain_here(deadline)
        with self._cond:
            while self._items:
                left = deadline - time.monotonic()
                if left <= 0:
                    return False
                self._cond.wait(left)
            return True

    def close(self) -> None:
        """Accepts nothing more; what is already in the queue can still go out with a ``flush``."""
        with self._cond:
            self._closed = True
            self._cond.notify_all()

    # Full: the lowest priority goes first, from oldest to newest, until the queue is at 90% of the limit.
    def _shed(self) -> int:
        target = self._max_buffer * 0.9
        dropped = 0
        for priority in range(4):
            if self._bytes <= target:
                break
            keep = []
            for item in self._items:
                if self._bytes > target and item.priority == priority and id(item) not in self._flying:
                    self._bytes -= len(item.data)
                    dropped += 1
                else:
                    keep.append(item)
            self._items = keep
        return dropped

    def _ensure_thread(self) -> bool:
        """The threads that send: one, or as many as the requests that can go at once. ``False`` without any."""
        self._threads = {thread for thread in self._threads if thread.is_alive()}
        waiting = len(self._items) - len(self._flying)
        batches = (waiting + self._max_items - 1) // self._max_items
        busy = len(self._threads) - self._idle
        wanted = 1 if self._backoff or self._parallel == 1 else min(self._parallel, busy + batches)
        try:
            while len(self._threads) < max(1, wanted):
                self._threads.add(start_daemon(self._run, f"fita-{self.name}"))
        except RuntimeError:
            # the interpreter is shutting down (whoever asked for the flush sends it themselves), or the system has
            # no more threads to give
            pass
        return bool(self._threads)

    def _take(self) -> list[_Item]:
        batch: list[_Item] = []
        size = 0
        for item in self._items:
            if id(item) in self._flying:
                continue
            if len(batch) >= self._max_items:
                break
            if batch and size + len(item.data) > self._max_bytes:
                break
            batch.append(item)
            size += len(item.data)
        return batch

    def _next(self) -> tuple[list[_Item], float] | None:
        """The next batch to send, and the wait there was when it left; ``None`` when this thread is over."""
        with self._cond:
            while True:
                batch = [] if self._backoff and self._flying else self._take()
                if not batch:
                    if not self._items:
                        self._due = None
                        self._cond.notify_all()
                    if (self._closed and not self._items) or len(self._threads) > 1:
                        self._threads.discard(threading.current_thread())
                        return None
                    self._idle += 1
                    self._cond.wait(30.0)
                    self._idle -= 1
                    continue
                at = max(self._due if self._due is not None else time.monotonic(), self._wake_at)
                delay = at - time.monotonic()
                if delay <= 0:
                    self._flying.update(id(item) for item in batch)
                    return batch, self._backoff
                self._cond.wait(delay)

    def _run(self) -> None:
        while (found := self._next()) is not None:
            self._deliver(*found)

    def _deliver(self, batch: list[_Item], backoff: float) -> bool:
        """Sends a batch and brings the queue up to date. ``False`` when it should be tried again later."""
        try:
            result = self._send([item.data for item in batch])
        except Exception:
            result = RETRY
        refused = None
        with self._cond:
            sent = {id(item) for item in batch}
            self._flying -= sent
            now = time.monotonic()
            # another request that left with this one may have failed already: the wait grows once for all of them
            first = self._backoff == backoff
            if not result.ok and result.retry:
                if first:
                    self._backoff = min(MAX_BACKOFF, self._backoff * 2 if self._backoff else 1.0)
                if first or result.retry_after is not None:
                    self._wake_at = now + (result.retry_after if result.retry_after is not None else self._backoff)
                self._due = now
                self._cond.notify_all()
                return False
            if first:
                self._backoff = 0.0
                self._wake_at = 0.0
            keep = []
            for item in self._items:
                if id(item) in sent:
                    self._bytes -= len(item.data)
                else:
                    keep.append(item)
            self._items = keep
            # the rest goes out now, without waiting for the interval
            self._due = now if self._items else None
            if not result.ok:
                refused = (result.status, result.code)
            if self._parallel > 1 and self._items:
                self._ensure_thread()
            self._cond.notify_all()
        if refused is not None:
            try:
                self._on_refused(*refused)
            except Exception:
                pass
        return True

    def _drain_here(self, deadline: float) -> bool:
        """Sends on the caller's thread, until it empties or the deadline passes (interpreter shutdown)."""
        while time.monotonic() < deadline:
            with self._cond:
                if not self._items:
                    return True
                if self._flying:
                    self._cond.wait(max(0.0, deadline - time.monotonic()))
                    continue
                batch, backoff = self._take(), self._backoff
                self._flying.update(id(item) for item in batch)
            if not self._deliver(batch, backoff):
                return False
        with self._cond:
            return not self._items


def http_get(url: str, headers: Mapping[str, str | Secret], timeout: float = 10.0) -> tuple[int, str | None, bytes]:
    """A ``GET`` through urllib, without following redirects: ``(status, etag, body)``. Raises the network
    error, so the caller can decide how long to wait."""
    try:
        with _request("GET", url, headers, None, timeout) as response:
            return response.status, response.headers.get("etag"), response.read(16 * 1024 * 1024)
    except urllib.error.HTTPError as error:
        try:
            return error.code, error.headers.get("etag"), b""
        finally:
            error.close()


def http_post_json(
    url: str, headers: Mapping[str, str | Secret], body: bytes, timeout: float = 10.0
) -> tuple[int, bytes]:
    """A ``POST`` with a response, for the cohort question: ``(status, body)``."""
    try:
        with _request("POST", url, headers, body, timeout) as response:
            return response.status, response.read(1024 * 1024)
    except urllib.error.HTTPError as error:
        error.close()
        return error.code, b""
