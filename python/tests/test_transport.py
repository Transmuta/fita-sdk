"""The send queue and sending through urllib."""

from __future__ import annotations

import email.utils
import threading
import time
import unittest
from datetime import datetime, timedelta, timezone
from typing import Any
from unittest import mock

from fita import _transport
from fita._transport import RETRY, SENT, Lane, SendResult, http_get, http_post_json, http_send

from .fake_ingest import FakeIngest


class Recorder:
    def __init__(self, results: list[SendResult] | None = None) -> None:
        self.batches: list[list[bytes]] = []
        self.times: list[float] = []
        self.results = results or []
        self.refused: list[tuple[int, str]] = []
        self.dropped: list[int] = []
        self.lock = threading.Lock()

    def send(self, items: list[bytes]) -> SendResult:
        with self.lock:
            self.batches.append(list(items))
            self.times.append(time.monotonic())
            return self.results.pop(0) if self.results else SENT

    def lane(self, **options: Any) -> Lane:
        settings: dict[str, Any] = {
            "name": "test",
            "max_items": 3,
            "max_bytes": 1024,
            "max_buffer": 10_000,
            "interval": 0.05,
            "send": self.send,
            "on_refused": lambda status, code: self.refused.append((status, code)),
            "on_dropped": self.dropped.append,
        }
        settings.update(options)
        return Lane(**settings)


def flush(lane: Lane, timeout: float) -> bool:
    """Sends what there is and waits up to ``timeout`` seconds, like ``fita.flush``."""
    return lane.wait(lane.request_flush(), time.monotonic() + timeout)


class TheQueue(unittest.TestCase):
    def test_joins_up_to_the_item_limit_and_sends_the_rest_later(self) -> None:
        r = Recorder()
        lane = r.lane()
        # all five go in together: without the lock, the queue's thread could send before the last one
        with lane._cond:
            for i in range(5):
                lane.push(f'"{i}"'.encode(), 1)
        self.assertTrue(flush(lane, 2))
        self.assertEqual([len(b) for b in r.batches], [3, 2])

    def test_waits_the_interval_before_sending_little(self) -> None:
        r = Recorder()
        lane = r.lane(interval=0.3)
        started = time.monotonic()
        lane.push(b"1", 1)
        time.sleep(0.1)
        self.assertEqual(r.batches, [])
        deadline = time.monotonic() + 2
        while not r.batches and time.monotonic() < deadline:
            time.sleep(0.01)
        self.assertGreaterEqual(r.times[0] - started, 0.25)

    def test_what_arrives_while_it_waits_does_not_wake_the_thread(self) -> None:
        r = Recorder()
        lane = r.lane(max_items=500, interval=0.3)
        looked = []
        take = lane._take
        with mock.patch.object(lane, "_take", lambda: looked.append(1) or take()):
            for i in range(200):
                lane.push(b"%d" % i, 1)
                # lets the thread run, if something woke it up
                time.sleep(0.0005)
            self.assertTrue(lane.wait(True, time.monotonic() + 3))
        self.assertEqual([len(batch) for batch in r.batches], [200])
        # when it starts, when the interval ends and after the batch, and never one per item
        self.assertLess(len(looked), 10)

    def test_a_full_batch_goes_without_waiting_for_the_interval(self) -> None:
        r = Recorder()
        lane = r.lane(interval=30.0)
        for i in range(3):
            lane.push(b"%d" % i, 1)
            time.sleep(0.01)
        self.assertTrue(lane.wait(True, time.monotonic() + 3))
        self.assertEqual(r.batches, [[b"0", b"1", b"2"]])

    def test_the_byte_limit_splits_the_batch(self) -> None:
        r = Recorder()
        lane = r.lane(max_items=100, max_bytes=10)
        for _ in range(3):
            lane.push(b"123456", 1)
        flush(lane, 2)
        self.assertEqual([len(b) for b in r.batches], [1, 1, 1])

    def test_without_connection_keeps_and_retries_with_growing_wait(self) -> None:
        r = Recorder([RETRY, RETRY])
        lane = r.lane(interval=0.0)
        lane.push(b"1", 1)
        deadline = time.monotonic() + 6
        while len(r.batches) < 3 and time.monotonic() < deadline:
            time.sleep(0.01)
        self.assertEqual(len(r.batches), 3)
        first_wait = r.times[1] - r.times[0]
        second_wait = r.times[2] - r.times[1]
        self.assertGreaterEqual(first_wait, 0.9)
        self.assertGreaterEqual(second_wait, 1.9)
        self.assertEqual(len(lane._items), 0)

    def test_respects_retry_after(self) -> None:
        r = Recorder([SendResult(ok=False, retry=True, retry_after=0.2)])
        lane = r.lane(interval=0.0)
        lane.push(b"1", 1)
        deadline = time.monotonic() + 2
        while len(r.batches) < 2 and time.monotonic() < deadline:
            time.sleep(0.01)
        self.assertEqual(len(r.batches), 2)
        self.assertLess(r.times[1] - r.times[0], 0.8)

    def test_flush_retries_right_away_instead_of_waiting_the_backoff(self) -> None:
        r = Recorder([SendResult(ok=False, retry=True, retry_after=60)])
        lane = r.lane(interval=0.0)
        lane.push(b"1", 1)
        deadline = time.monotonic() + 2
        while not r.batches and time.monotonic() < deadline:
            time.sleep(0.01)
        self.assertTrue(flush(lane, 2))
        self.assertEqual(len(r.batches), 2)

    def test_a_refusal_warns_and_drops_without_repeating(self) -> None:
        r = Recorder([SendResult(ok=False, retry=False, status=403, code="plan")])
        lane = r.lane()
        lane.push(b"1", 1)
        self.assertTrue(flush(lane, 2))
        time.sleep(0.1)
        self.assertEqual(len(r.batches), 1)
        self.assertEqual(r.refused, [(403, "plan")])

    def test_full_drops_the_lowest_priority_first_and_the_error_stays(self) -> None:
        r = Recorder()
        lane = r.lane(max_buffer=100, max_items=1000, max_bytes=100_000, interval=60)
        for _ in range(4):
            lane.push(b"d" * 20, 0)
        for _ in range(2):
            lane.push(b"i" * 20, 1)
        lane.push(b"e" * 20, 3)
        kept = [item.data[:1] for item in lane._items]
        # cuts down to 90% of the limit, and only debug left: the info and the error stayed
        self.assertEqual(kept, [b"d", b"d", b"i", b"i", b"e"])
        self.assertEqual(sum(r.dropped), 2)
        self.assertLessEqual(sum(len(item.data) for item in lane._items), 100)

    def test_flush_gives_up_on_time_without_hanging(self) -> None:
        def slow(items: list[bytes]) -> SendResult:
            time.sleep(1)
            return SENT

        lane = Recorder().lane(send=slow)
        lane.push(b"1", 1)
        started = time.monotonic()
        self.assertFalse(flush(lane, 0.2))
        self.assertLess(time.monotonic() - started, 0.6)

    def test_after_closing_it_takes_nothing_more(self) -> None:
        r = Recorder()
        lane = r.lane()
        lane.close()
        lane.push(b"1", 1)
        self.assertEqual(len(lane._items), 0)
        self.assertTrue(flush(lane, 0.1))

    def test_without_a_thread_the_flush_sends_by_itself(self) -> None:
        # no thread can be created while the interpreter shuts down: whoever waits sends by themselves
        r = Recorder()
        lane = r.lane(interval=60)
        lane.push(b"1", 1)
        lane._threads = set()
        original = lane._ensure_thread
        lane._ensure_thread = lambda: False  # type: ignore[method-assign]
        try:
            self.assertTrue(lane.wait(lane.request_flush(), time.monotonic() + 2))
        finally:
            lane._ensure_thread = original  # type: ignore[method-assign]
        self.assertEqual(r.batches[-1], [b"1"])

    def test_the_thread_is_a_daemon(self) -> None:
        r = Recorder()
        lane = r.lane()
        lane.push(b"1", 1)
        [thread] = lane._threads
        self.assertTrue(thread.daemon)


class TheSendByUrllib(unittest.TestCase):
    def setUp(self) -> None:
        self.ingest = FakeIngest().start()

    def tearDown(self) -> None:
        self.ingest.close()

    def test_202_is_success_and_the_big_body_goes_in_gzip(self) -> None:
        self.assertEqual(http_send(f"{self.ingest.url}/v1/logs", {"x-a": "1"}, b"[1]"), SENT)
        big = b"[" + b",".join([b'"abcdefgh"'] * 200) + b"]"
        self.assertEqual(http_send(f"{self.ingest.url}/v1/logs", {}, big), SENT)
        small, large = self.ingest.at("/v1/logs")
        self.assertNotIn("content-encoding", small.headers)
        self.assertEqual(small.headers["x-a"], "1")
        self.assertEqual(large.headers["content-encoding"], "gzip")
        self.assertEqual(large.body.encode(), big)

    def test_redirect_is_refused(self) -> None:
        self.ingest.status["/v1/logs"] = 302
        self.ingest.headers["/v1/logs"] = {"location": f"{self.ingest.url}/other"}
        result = http_send(f"{self.ingest.url}/v1/logs", {}, b"[]")
        # a rejection, not a network failure: repeating does not change the destination
        self.assertEqual(result, SendResult(ok=False, retry=False, status=302, code="redirect"))
        self.assertEqual(self.ingest.at("/other"), [])

    def test_429_and_503_retry_with_retry_after(self) -> None:
        self.ingest.status["/v1/logs"] = 429
        self.ingest.headers["/v1/logs"] = {"retry-after": "7"}
        self.assertEqual(
            http_send(f"{self.ingest.url}/v1/logs", {}, b"[]"), SendResult(ok=False, retry=True, retry_after=7.0)
        )
        self.ingest.status["/v1/logs"] = 503
        self.ingest.headers["/v1/logs"] = {"retry-after": "100000"}
        self.assertEqual(http_send(f"{self.ingest.url}/v1/logs", {}, b"[]").retry_after, 300.0)

    def test_the_4xx_brings_the_refusal_code(self) -> None:
        self.ingest.status["/v1/logs"] = 403
        self.assertEqual(
            http_send(f"{self.ingest.url}/v1/logs", {}, b"[]"),
            SendResult(ok=False, retry=False, status=403, code="forced"),
        )

    def test_the_other_statuses(self) -> None:
        url = f"{self.ingest.url}/v1/logs"
        for status, expected in (
            (408, SendResult(ok=False, retry=True)),
            (500, SendResult(ok=False, retry=True)),
            # the server does not know how to do it: repeating does not teach it
            (501, SendResult(ok=False, retry=False, status=501, code="forced")),
        ):
            self.ingest.status["/v1/logs"] = status
            self.assertEqual(http_send(url, {}, b"[]"), expected)

    def test_a_body_that_does_not_compress_goes_as_it_is(self) -> None:
        big = b"[" + b"1," * 1000 + b"1]"
        with mock.patch.object(_transport.gzip, "compress", side_effect=MemoryError):
            self.assertEqual(http_send(f"{self.ingest.url}/v1/logs", {}, big), SENT)
        [request] = self.ingest.at("/v1/logs")
        self.assertNotIn("content-encoding", request.headers)
        self.assertEqual(request.body.encode(), big)

    def test_the_reads_tell_the_status_without_raising(self) -> None:
        self.ingest.status["/v1/flags"] = 503
        self.assertEqual(http_get(f"{self.ingest.url}/v1/flags", {}), (503, None, b""))
        self.assertEqual(http_post_json(f"{self.ingest.url}/v1/flags", {}, b"{}"), (503, b""))
        status, body = http_post_json(f"{self.ingest.url}/another", {}, b"{}")
        self.assertEqual((status, body), (202, b'{"accepted":1}'))

    def test_network_down_retries(self) -> None:
        url = self.ingest.url
        self.ingest.close()
        self.assertEqual(http_send(f"{url}/v1/logs", {}, b"[]", timeout=1), RETRY)


class WhatTheServerSays(unittest.TestCase):
    """The headers and the body of a rejection, which come from outside."""

    def test_retry_after_in_seconds_or_in_a_date_up_to_five_minutes(self) -> None:
        soon = email.utils.format_datetime(datetime.now(timezone.utc) + timedelta(seconds=60))
        found = _transport._retry_after(soon)
        assert found is not None
        self.assertTrue(55 < found <= 60, found)
        for header, expected in (
            ("2", 2.0),
            ("9999", 300.0),
            (None, None),
            ("", None),
            ("-3", None),
            ("nan", None),
            ("tomorrow", None),
            ("Wed, 21 Oct 2015 07:28:00 GMT", None),
        ):
            self.assertEqual(_transport._retry_after(header), expected, header)

    def test_the_refusal_code_or_the_status(self) -> None:
        for body, expected in (
            (b'{"error":{"code":"plan"}}', "plan"),
            (b'{"error":{"code":3}}', "http_403"),
            (b"<html>", "http_403"),
            (b'{"error":{"code":"' + b"x" * 100 + b'"}}', "x" * 64),
        ):
            self.assertEqual(_transport._refusal_code(403, body), expected)


class WhenSomethingBreaks(unittest.TestCase):
    def test_a_send_that_raises_counts_as_network_down(self) -> None:
        def broken(items: list[bytes]) -> SendResult:
            raise RuntimeError("crashed")

        lane = Recorder().lane(send=broken, interval=60)
        lane.push(b"1", 1)
        self.assertFalse(flush(lane, 0.2))
        self.assertEqual(len(lane._items), 1)

    def test_a_refusal_warning_that_raises_does_not_stop_the_queue(self) -> None:
        def broken(status: int, code: str) -> None:
            raise RuntimeError("crashed")

        r = Recorder([SendResult(ok=False, retry=False, status=403, code="plan")])
        lane = r.lane(on_refused=broken, max_items=1, interval=60)
        lane.push(b"1", 1)
        lane.push(b"2", 1)
        self.assertTrue(flush(lane, 2))
        self.assertEqual(r.batches, [[b"1"], [b"2"]])

    def test_at_the_end_the_one_who_waits_sends_until_the_deadline(self) -> None:
        # interpreter shutdown: without a thread, whoever asked for the flush sends by themselves
        with mock.patch.object(_transport, "start_daemon", side_effect=RuntimeError("shutting down")):
            r = Recorder()
            lane = r.lane(max_items=1, interval=60)
            for body in (b"1", b"2"):
                lane.push(body, 1)
            self.assertTrue(flush(lane, 2))
            self.assertEqual(r.batches, [[b"1"], [b"2"]])
            down = Recorder([RETRY]).lane(interval=60)
            down.push(b"1", 1)
            # Fita did not answer: there is no time to try again
            self.assertFalse(flush(down, 2))
            self.assertFalse(flush(down, 0))

    def test_at_the_end_it_waits_for_the_batch_that_is_already_leaving(self) -> None:
        lane = Recorder().lane(interval=60)
        with mock.patch.object(lane, "_ensure_thread", return_value=False):
            lane.push(b"1", 1)
            lane._flying = {id(lane._items[0])}
            started = time.monotonic()
            self.assertFalse(lane.wait(lane.request_flush(), time.monotonic() + 0.2))
        self.assertGreaterEqual(time.monotonic() - started, 0.19)


class GarbageCollectedInTheMiddle(unittest.TestCase):
    def test_a_push_from_inside_the_lock_does_not_wait_for_itself(self) -> None:
        # the GC can run in the middle of any of the queue's work, on its thread, and the app object's __del__ logs
        lane = Lane(
            name="logs",
            max_items=10,
            max_bytes=1000,
            max_buffer=10000,
            interval=60.0,
            send=lambda items: SendResult(ok=True),
            on_refused=lambda status, code: None,
        )

        def collected() -> None:
            with lane._cond:
                lane.push(b"{}", 1)

        thread = threading.Thread(target=collected, daemon=True)
        thread.start()
        thread.join(2)
        self.assertFalse(thread.is_alive(), "the queue waited for itself")
        self.assertEqual(len(lane._items), 1)
        lane.close()


if __name__ == "__main__":
    unittest.main()
