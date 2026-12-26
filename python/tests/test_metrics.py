"""Metrics through the whole client: what goes out to ``/v1/metrics``, when it goes, and what does not go."""

from __future__ import annotations

import decimal
import io
import os
import signal
import subprocess
import sys
import threading
import time
import unittest
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any
from unittest import mock
from wsgiref.simple_server import WSGIRequestHandler, make_server

from fita import Client, tracing
from fita._metrics import LIMITS, Aggregator
from fita._redact import make_policy

from .fake_ingest import FakeIngest
from .support import Integration

KEY = "fita_br_sec_test1234567890"
DURATION = "http.server.request.duration"
FIXTURES = Path(__file__).resolve().parent / "fixtures"
PROCESS = {
    "process.cpu.utilization": ("gauge", "1"),
    "process.memory.usage": ("gauge", "By"),
    "process.thread.count": ("gauge", "{thread}"),
}


def _attrs(items: list[dict[str, Any]]) -> dict[str, str]:
    return {a["key"]: a["value"]["stringValue"] for a in items}


def points(ingest: FakeIngest, name: str | None = None) -> list[dict[str, Any]]:
    """Every point that arrived, without the OTLP nesting."""
    out = []
    for request in ingest.at("/v1/metrics"):
        for rm in request.json()["resourceMetrics"]:
            for sm in rm["scopeMetrics"]:
                for m in sm["metrics"]:
                    [kind] = {"gauge", "sum", "histogram"} & set(m)
                    for point in m[kind]["dataPoints"]:
                        out.append(
                            {
                                **m[kind],
                                **point,
                                "name": m["name"],
                                "kind": kind,
                                "unit": m.get("unit", ""),
                                "labels": _attrs(point["attributes"]),
                                "resource": _attrs(rm["resource"]["attributes"]),
                                "scope": sm["scope"],
                            }
                        )
    return [p for p in out if name is None or p["name"] == name]


def durations(ingest: FakeIngest) -> list[tuple[str, str | None, str | None, int]]:
    """The measured requests: method, route, status and how many."""
    return sorted(
        (
            (
                p["labels"]["http.request.method"],
                p["labels"].get("http.route"),
                p["labels"].get("http.response.status_code"),
                p["count"],
            )
            for p in points(ingest, DURATION)
        ),
        key=str,
    )


class Base(unittest.TestCase):
    def setUp(self) -> None:
        patch = mock.patch.dict(
            os.environ, {k: v for k, v in os.environ.items() if not k.startswith("FITA_")}, clear=True
        )
        patch.start()
        self.addCleanup(patch.stop)
        self.ingest = FakeIngest().start()
        self.addCleanup(self.ingest.close)
        self.stderr = io.StringIO()

    def start(self, interval: float | None = None, **options: Any) -> Client:
        client = Client(stderr=self.stderr, **({"metrics_interval": interval} if interval else {}))
        client.init(
            **{
                "key": KEY,
                "host": self.ingest.url,
                "logging": False,
                "flush_on_exit": False,
                "capture_uncaught": False,
                "service": "shop",
                **options,
            }
        )
        self.addCleanup(client.close, 0.5)
        return client


class Metric(Base):
    def test_a_thousand_calls_become_one_point_in_delta_with_the_service_and_the_key(self) -> None:
        client = self.start(release="2.14.1")
        before = time.time_ns()
        for _ in range(1000):
            client.metric("orders", 1, {"gateway": "pix"}, type="counter")
        self.assertTrue(client.flush(3))
        [request] = self.ingest.at("/v1/metrics")
        self.assertEqual(request.headers["authorization"], f"Bearer {KEY}")
        [point] = points(self.ingest)
        self.assertEqual((point["name"], point["kind"], point["asDouble"]), ("orders", "sum", 1000))
        self.assertEqual((point["aggregationTemporality"], point["isMonotonic"]), (1, True))
        self.assertEqual(point["labels"], {"gateway": "pix"})
        self.assertEqual(point["scope"]["name"], "fita-sh.python")
        self.assertEqual(
            {k: point["resource"].get(k) for k in ("service.name", "deployment.environment.name", "service.version")},
            {"service.name": "shop", "deployment.environment.name": "production", "service.version": "2.14.1"},
        )
        self.assertTrue(point["resource"]["host.name"])
        self.assertLessEqual(int(point["startTimeUnixNano"]), int(point["timeUnixNano"]))
        self.assertLess(abs(int(point["timeUnixNano"]) - before), 10e9)

    def test_it_goes_alone_in_the_interval_and_the_next_period_starts_over(self) -> None:
        client = self.start(0.1, metrics="app")
        client.metric("queue", 3)
        self.ingest.wait_for("/v1/metrics")
        client.metric("orders", 2, type="counter")
        self.ingest.wait_for("/v1/metrics", 2)
        self.assertEqual([(p["name"], p["asDouble"]) for p in points(self.ingest)], [("queue", 3), ("orders", 2)])

    def test_many_threads_at_once_lose_nothing(self) -> None:
        client = self.start(0.05, metrics="app")

        def work(n: int) -> None:
            for i in range(2000):
                client.metric("orders", 1, {"thread": n % 4}, type="counter")
                client.metric("elapsed", 0.2, {"i": i % 7}, type="histogram", unit="s")

        threads = [threading.Thread(target=work, args=(n,)) for n in range(8)]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
        self.assertTrue(client.flush(5))
        self.assertEqual(sum(p["asDouble"] for p in points(self.ingest, "orders")), 16000)
        self.assertEqual(sum(p["count"] for p in points(self.ingest, "elapsed")), 16000)

    def test_the_person_and_the_flag_are_not_labels_and_the_password_does_not_leave(self) -> None:
        client = self.start()
        with client.with_user("u_4932"):
            client.metric("logins", 1, {"senha": "must-not-leak", "customer": "529.982.247-25"})
        client.flush(3)
        [point] = points(self.ingest, "logins")
        self.assertEqual(point["labels"], {"customer": "[redacted]", "senha": "[redacted]"})
        self.assertNotIn("must-not-leak", "".join(r.body for r in self.ingest.received))

    def test_with_fita_down_the_point_waits_in_the_queue_and_arrives_later(self) -> None:
        client = self.start(metrics="app")
        self.ingest.status["/v1/metrics"] = 503
        client.metric("queue", 3)
        self.assertFalse(client.flush(0.3))
        when = points(self.ingest)[0]["timeUnixNano"]
        del self.ingest.status["/v1/metrics"]
        time.sleep(1.1)
        self.assertTrue(client.flush(3))
        # the time is the period's, not the time of sending
        self.assertEqual((points(self.ingest)[-1]["asDouble"], points(self.ingest)[-1]["timeUnixNano"]), (3, when))

    def test_it_never_raises_not_even_off_and_says_what_did_not_go(self) -> None:
        Client(stderr=self.stderr).metric("queue", 1)
        client = self.start(metrics="app")

        class Hostile(str):
            def __str__(self) -> str:
                raise ValueError("no")

        client.metric("a", 1, {"x": Hostile("y"), 3: "z"})
        client.metric("b", "x")  # type: ignore[arg-type]
        client.metric(None, 1)  # type: ignore[arg-type]
        client.metric("c", 1, "not a dictionary")  # type: ignore[arg-type]
        client.metric("d", 10**400)
        client.metric("e", 1, type=["gauge"], unit=3)  # type: ignore[arg-type]
        self.assertIn('"b" came without a number', self.stderr.getvalue())
        self.assertTrue(client.flush(3))

    def test_numbers_of_python_and_labels_by_name(self) -> None:
        client = self.start(metrics="app")
        client.metric("revenue", decimal.Decimal("129.90"), gateway="pix", type="counter")
        client.metric("yes", True)
        # 1, 1.0 and True are equal in Python, and these are three calls: the series is decided by the text
        for value in (1, 1.0, True):
            client.metric("n", 1, {"v": value}, type="counter")
        client.flush(3)
        self.assertEqual(
            [(p["asDouble"], p["labels"]) for p in points(self.ingest, "revenue")], [(129.9, {"gateway": "pix"})]
        )
        self.assertEqual(points(self.ingest, "yes"), [])
        self.assertEqual(
            sorted((p["labels"]["v"], p["asDouble"]) for p in points(self.ingest, "n")), [("1", 2), ("true", 1)]
        )

    def test_more_than_500_points_go_in_parts(self) -> None:
        client = self.start(metrics="app")
        for i in range(600):
            client.metric(f"m{i}", 1)
        client.flush(3)
        self.assertEqual(len(points(self.ingest)), 600)


class Edges(Base):
    def test_a_lock_left_by_a_thread_that_stopped_does_not_hold_the_end_of_the_process(self) -> None:
        # on SIGTERM, the app's thread may have stopped in the middle of a call, holding the lock
        client = self.start(metrics="app")
        client.metric("queue", 1)
        client.info("the log goes anyway")
        assert client._meter is not None
        with client._meter.aggregator._lock:
            started = time.monotonic()
            self.assertTrue(client.flush(5))
            self.assertLess(time.monotonic() - started, 3)
        self.assertEqual(len(self.ingest.items("/v1/logs")), 1)
        self.assertTrue(client.flush(5))
        self.assertEqual([p["asDouble"] for p in points(self.ingest)], [1])

    def test_the_ceiling_of_series_starts_over_after_a_day(self) -> None:
        clock = [0.0]
        warnings: list[str] = []
        aggregator = Aggregator(
            make_policy(),
            lambda topic, message: warnings.append(topic),
            limits=LIMITS._replace(series_per_metric=1),
            now=lambda: clock[0],
        )
        aggregator.record("queue", 1, {"id": "a"})
        aggregator.drain()
        aggregator.record("queue", 1, {"id": "b"})
        self.assertEqual((aggregator.drain(), warnings), ([], ["metric:series:queue"]))
        clock[0] += 24 * 3600
        aggregator.drain()
        aggregator.record("queue", 1, {"id": "b"})
        self.assertEqual([p.labels for p in aggregator.drain()], [{"id": "b"}])

    def test_a_sum_that_passes_the_largest_number_does_not_take_the_others(self) -> None:
        client = self.start(metrics="app")
        for _ in range(2):
            client.metric("huge", 1.7e308, type="counter")
        client.metric("queue", 1)
        self.assertTrue(client.flush(5))
        self.assertEqual([p["name"] for p in points(self.ingest)], ["queue"])


class WhatTurnsOn(Base):
    def test_off_sends_nothing_not_even_the_app_s(self) -> None:
        client = self.start(metrics="off")
        client.metric("queue", 1)
        client.close(2)
        self.assertEqual(points(self.ingest), [])

    def test_app_sends_only_metric_and_the_variable_wins(self) -> None:
        with mock.patch.dict(os.environ, {"FITA_METRICS": "app"}):
            client = self.start(metrics="all")
        client.metric("queue", 1)
        client.close(2)
        self.assertEqual([p["name"] for p in points(self.ingest)], ["queue"])

    def test_the_public_key_and_development_send_nothing(self) -> None:
        for options in ({"key": "fita_br_pub_test1234567890"}, {"env": "development"}):
            client = self.start(**options)
            client.metric("queue", 1)
            client.close(2)
        self.assertEqual(points(self.ingest), [])
        self.assertIn("(development, not sent)", self.stderr.getvalue())


class Process(Base):
    def test_they_go_in_the_interval_and_once_in_the_close(self) -> None:
        import gc

        client = self.start()
        gc.collect()
        client.close(3)
        for name, (kind, unit) in PROCESS.items():
            [point] = points(self.ingest, name)
            self.assertEqual((point["kind"], point["unit"], point["labels"]), (kind, unit, {}), name)
        value = {p["name"]: p.get("asDouble") for p in points(self.ingest)}
        self.assertGreater(value["process.memory.usage"], 5_000_000)
        self.assertTrue(0 <= value["process.cpu.utilization"] <= 1)
        self.assertGreaterEqual(value["process.thread.count"], 1)
        # only the collections since init, not the process total
        old = [p for p in points(self.ingest, "cpython.gc.collections") if p["labels"] == {"generation": "2"}]
        self.assertEqual([(p["kind"], p["unit"]) for p in old], [("sum", "{collection}")])
        self.assertLess(old[0]["asDouble"], 20)

        ticking = self.start(0.1)
        self.ingest.received.clear()
        self.ingest.wait_for("/v1/metrics", 2)
        ticking.close(2)

    def test_the_app_s_flush_does_not_send_them(self) -> None:
        client = self.start()
        client.metric("queue", 1)
        client.flush(3)
        self.assertEqual([p["name"] for p in points(self.ingest)], ["queue"])

    def test_in_a_function_neither_them_nor_the_name_of_the_machine(self) -> None:
        with mock.patch.dict(os.environ, {"AWS_LAMBDA_FUNCTION_NAME": "charge"}):
            client = self.start()
            client.metric("queue", 1)
            client.close(3)
        [point] = points(self.ingest)
        self.assertEqual(point["name"], "queue")
        self.assertNotIn("host.name", point["resource"])

    def test_the_cores_follow_the_container_limit(self) -> None:
        from fita import _runtime

        for text, cores in (
            ("max 100000", 8),
            ("150000 100000", 1),
            ("400000 100000", 4),
            ("50000 100000", 1),
            ("garbage", 8),
        ):
            with (
                mock.patch.object(_runtime, "_read", return_value=text),
                mock.patch.object(_runtime, "_affinity", return_value=8),
            ):
                self.assertEqual(_runtime.cores(), cores, text)


class Quiet(WSGIRequestHandler):
    def log_message(self, *args: Any) -> None:
        pass


class Wsgi(Integration):
    """The WSGI app without a framework, through ``fita.tracing.wsgi``, with traces off."""

    def serve(self, app: Any) -> str:
        server = make_server("127.0.0.1", 0, tracing.wsgi(app), handler_class=Quiet)
        threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        return f"http://127.0.0.1:{server.server_address[1]}"

    def get(self, url: str) -> tuple[int, dict[str, str], bytes]:
        try:
            with urllib.request.urlopen(url, timeout=5) as r:
                return r.status, dict(r.headers), r.read()
        except urllib.error.HTTPError as e:
            with e:
                return e.code, dict(e.headers), e.read()

    def test_the_duration_goes_to_the_end_of_the_body_and_the_response_is_the_app_s(self) -> None:
        def app(environ: Any, start_response: Any) -> Any:
            path = environ["PATH_INFO"]
            if path == "/slow":
                start_response("200 OK", [])

                def body() -> Any:
                    yield b"a"
                    time.sleep(0.15)
                    yield b"b"

                return body()
            if path == "/crash":
                raise ValueError("crashed")
            start_response("404 Not Found", [("content-type", "text/plain")])
            return [b"none"]

        url = self.serve(app)
        self.assertEqual(self.get(url + "/slow")[2], b"ab")
        status, headers, body = self.get(url + "/orders/88231?token=must-not-leak")
        # the list stays a list: that is where the server gets content-length from
        self.assertEqual(
            (status, {k.lower(): v for k, v in headers.items()}["content-length"], body), (404, "4", b"none")
        )
        with mock.patch("sys.stderr", io.StringIO()):
            self.assertEqual(self.get(url + "/crash")[0], 500)
        self.client.flush(3)
        self.assertEqual(
            durations(self.ingest), [("GET", None, "200", 1), ("GET", None, "404", 1), ("GET", None, "500", 1)]
        )
        [slow] = [p for p in points(self.ingest, DURATION) if p["labels"]["http.response.status_code"] == "200"]
        self.assertEqual((slow["kind"], slow["unit"]), ("histogram", "s"))
        self.assertTrue(0.15 <= slow["sum"] < 3, slow["sum"])
        self.assertNotIn("88231", "".join(r.body for r in self.ingest.at("/v1/metrics")))

    def test_after_close_and_with_app_only_nothing_is_measured(self) -> None:
        def app(environ: Any, start_response: Any) -> Any:
            start_response("200 OK", [])
            return [b"ok"]

        url = self.serve(app)
        self.client.close(2)
        self.ingest.received.clear()
        self.assertEqual(self.get(url)[0], 200)
        self.assertEqual(points(self.ingest, DURATION), [])


@unittest.skipUnless(hasattr(os, "fork"), "no fork")
class Fork(Base):
    """The server that loads the app and then forks (``gunicorn --preload``)."""

    def run_fixture(self, *args: str, **env: str) -> subprocess.Popen[str]:
        base = {k: v for k, v in os.environ.items() if not k.startswith("FITA_")}
        return subprocess.Popen(
            # Python warns that forking with threads is risky; here, that is what is being tested
            [sys.executable, "-W", "ignore::DeprecationWarning", str(FIXTURES / "prefork.py"), *args],
            env={
                **base,
                "FITA_KEY": KEY,
                "FITA_HOST": self.ingest.url,
                "FITA_SERVICE": "shop",
                "FITA_RELEASE": "r1",
                **env,
            },
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )

    def test_what_the_parent_summed_goes_once_and_each_child_sums_its_own(self) -> None:
        process = self.run_fixture()
        assert process.stdout is not None
        port = int(process.stdout.readline())
        answers: list[int] = []

        def hit() -> None:
            for _ in range(25):
                with urllib.request.urlopen(f"http://127.0.0.1:{port}/", timeout=10) as r:
                    answers.append(int(r.read()))

        threads = [threading.Thread(target=hit) for _ in range(8)]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
        # the interval is 0.3 s in the fixture: each child's timer sends by itself
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline and sum(p["count"] for p in points(self.ingest, DURATION)) < 200:
            time.sleep(0.05)
        process.send_signal(signal.SIGTERM)
        _, err = process.communicate(timeout=15)
        self.assertEqual(err, "")
        self.assertGreater(len(set(answers)), 1, "only one process served")
        self.assertEqual(sum(p["asDouble"] for p in points(self.ingest, "from.parent")), 5)
        self.assertEqual(sum(p["asDouble"] for p in points(self.ingest, "orders")), 200)
        self.assertEqual(durations(self.ingest) and sum(d[3] for d in durations(self.ingest)), 200)


class TheEnd(Base):
    def test_the_end_of_the_process_sends_the_app_s_and_the_process_s_once(self) -> None:
        for fixture, code in (("metrics_exit.py", 0), ("metrics_crash.py", 1), ("metrics_sigterm.py", -signal.SIGTERM)):
            self.ingest.received.clear()
            env = {k: v for k, v in os.environ.items() if not k.startswith("FITA_")}
            done = subprocess.run(
                [sys.executable, str(FIXTURES / fixture)],
                env={**env, "FITA_KEY": KEY, "FITA_HOST": self.ingest.url},
                capture_output=True,
                text=True,
                timeout=20,
            )
            self.assertEqual(done.returncode, code, done.stderr)
            self.assertEqual([p["asDouble"] for p in points(self.ingest, "orders")], [2], fixture)
            self.assertEqual(len(points(self.ingest, "process.cpu.utilization")), 1, fixture)


if __name__ == "__main__":
    unittest.main()
