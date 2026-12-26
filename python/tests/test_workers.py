"""Real Celery tasks and RQ jobs (the ``test`` group in ``uv.lock``): the failure becomes an error once, with the
name of the task. Celery runs the tasks right away (``task_always_eager``), through the same path as the worker;
RQ, with a fake Redis, in the worker that does not fork and in the one that does (the child sends before
``os._exit``)."""

from __future__ import annotations

import logging
import os
import subprocess
import sys
import textwrap
import unittest
from typing import Any

from .support import KEY, Integration, attrs

try:
    import celery

    HAS_CELERY = True
except ImportError:
    HAS_CELERY = False

try:
    import fakeredis
    import rq

    HAS_RQ = True
except ImportError:
    HAS_RQ = False

try:
    import opentelemetry.sdk  # noqa: F401

    HAS_OTEL = True
except ImportError:
    HAS_OTEL = False


def charge(order: int) -> None:
    import fita

    fita.info("charging", order=order)
    raise ConnectionError(f"gateway down {order}")


def add(a: int, b: int) -> int:
    return a + b


@unittest.skipUnless(HAS_CELERY, "without Celery")
class Celery(Integration):
    def setUp(self) -> None:
        super().setUp()
        app = celery.Celery("shop", set_as_current=False)
        app.conf.update(task_always_eager=True, task_eager_propagates=False, task_store_eager_result=False)
        self.charge = app.task(name="shop.charge")(charge)
        self.add = app.task(name="shop.add")(add)
        self.retry_calls: list[int] = []
        retry_calls = self.retry_calls

        @app.task(name="shop.attempt", bind=True, max_retries=2, default_retry_delay=0)
        def attempt(task: Any) -> str:
            retry_calls.append(1)
            if len(retry_calls) < 3:
                raise task.retry(exc=TimeoutError("not yet"))
            return "done"

        self.attempt = attempt

    def test_the_failed_task_goes_once_with_its_name(self) -> None:
        result = self.charge.delay(88231)
        self.assertTrue(result.failed())
        [event] = self.errors(1)
        self.assertEqual(event["exception"]["values"][-1]["value"], "gateway down 88231")
        self.assertEqual(event["exception"]["values"][-1]["mechanism"], {"type": "celery", "handled": False})
        self.assertEqual(event["transaction"], "shop.charge")
        self.assertEqual(event["tags"]["celery.task"], "shop.charge")
        self.assertEqual(event["extra"]["task"], "shop.charge")
        self.assertTrue(event["extra"]["task_id"])

    def test_a_task_that_works_and_a_retry_that_works_are_not_errors(self) -> None:
        self.assertEqual(self.add.delay(1, 2).get(), 3)
        self.assertEqual(self.attempt.delay().get(), "done")
        self.assertEqual(self.errors(), [])

    def test_each_task_has_its_own_fields_and_breadcrumbs_and_the_user_of_the_request_stays_in_a_direct_one(
        self,
    ) -> None:
        self.charge.delay(1)
        self.charge.delay(2)
        with self.client.with_user("u_1"):
            self.charge.delay(3)
        first, second, direct = sorted(self.errors(3), key=lambda e: str(e["exception"]["values"][-1]["value"]))
        for event in (first, second):
            self.assertEqual([s["message"] for s in event["breadcrumbs"]["values"]], ["charging"])
            self.assertNotIn("user", event)
        self.assertEqual(direct["user"], {"id": "u_1"})
        self.assertIsNone(self.client._scopes.context)

    @unittest.skipUnless(HAS_OTEL, "without the tracing extra")
    def test_a_task_continues_the_trace_of_the_request_that_queued_it(self) -> None:
        from celery.contrib.testing.worker import start_worker

        self.start_tracing()
        app = celery.Celery("shop", broker="memory://", backend="cache+memory://", set_as_current=False)
        app.conf.update(worker_hijack_root_logger=False)
        charge_later = app.task(name="shop.charge")(charge)
        add_later = app.task(name="shop.add")(add)
        with self.assertLogs("celery", "ERROR"), start_worker(app, perform_ping_check=False, loglevel="CRITICAL"):
            with self.client.span("request"):
                failed, done = charge_later.delay(1), add_later.delay(1, 2)
            self.assertEqual(done.get(timeout=10), 3)
            with self.assertRaises(ConnectionError):
                failed.get(timeout=10)
            # outside a trace, the task has its own
            add_later.delay(1, 2).get(timeout=10)
            [event] = self.errors(1)
        spans = self.spans()
        [request] = [s for s in spans if s["name"] == "request"]
        [charged] = [s for s in spans if s["name"] == "shop.charge"]
        inside, alone = sorted((s for s in spans if s["name"] == "shop.add"), key=lambda s: "parentSpanId" not in s)
        for span in (charged, inside):
            self.assertEqual((span["traceId"], span["parentSpanId"]), (request["traceId"], request["spanId"]))
            self.assertEqual((span["kind"], attrs(span)["messaging.system"]), (5, "celery"))
        self.assertNotEqual(alone["traceId"], request["traceId"])
        self.assertEqual((charged["status"]["code"], inside["status"]["code"]), (2, 0))
        self.assertEqual(event["contexts"]["trace"]["trace_id"], request["traceId"])

    def test_the_worker_logging_setup_gets_fita_s_handler_back(self) -> None:
        self.client.close(0.5)
        from fita import Client

        c = Client(stderr=self.stderr)
        c.init(key=KEY, host=self.ingest.url, flush_on_exit=False, capture_uncaught=True, service="shop")
        self.addCleanup(c.close, 0.5)
        root = logging.getLogger()
        ours = [h for h in root.handlers if type(h).__name__ == "_LogHandler"]
        self.assertTrue(ours)
        saved = list(root.handlers)
        root.handlers = []  # what the Celery worker does at startup
        try:
            celery.signals.after_setup_logger.send(sender=None, logger=root)
            self.assertTrue(any(type(h).__name__ == "_LogHandler" for h in root.handlers))
        finally:
            root.handlers = saved

    def test_the_worker_shutdown_sends_what_is_left(self) -> None:
        self.client._lanes["logs"]._interval = 60.0
        import fita

        fita.info("before leaving")
        celery.signals.worker_process_shutdown.send(sender=None, pid=os.getpid(), exitcode=0)
        self.assertEqual([log["message"] for log in self.ingest.items("/v1/logs")], ["before leaving"])


@unittest.skipUnless(HAS_CELERY, "without Celery")
class CeleryImportedAfterInit(unittest.TestCase):
    def test_the_signal_connects_when_the_app_imports_celery_after_the_init(self) -> None:
        from .fake_ingest import FakeIngest

        ingest = FakeIngest().start()
        self.addCleanup(ingest.close)
        code = textwrap.dedent(
            """
            import sys, fita
            fita.init(flush_on_exit=False, logging=False)
            assert "celery" not in sys.modules
            import celery
            app = celery.Celery("x", set_as_current=False)
            app.conf.update(task_always_eager=True)

            @app.task(name="x.crash")
            def crash():
                raise RuntimeError("task after init")

            print(crash.delay().failed())
            fita.close(5)
            """
        )
        env = {**os.environ, "FITA_KEY": KEY, "FITA_HOST": ingest.url, "FITA_ENV": "test"}
        out = subprocess.run([sys.executable, "-c", code], capture_output=True, text=True, timeout=60, env=env)
        self.assertEqual(out.stdout.strip(), "True", out.stderr)
        [req] = ingest.at("/api/1/envelope/")
        self.assertIn("task after init", req.body)
        self.assertIn("x.crash", req.body)


@unittest.skipUnless(HAS_RQ, "without RQ")
class RQ(Integration):
    def setUp(self) -> None:
        super().setUp()
        self.redis = fakeredis.FakeStrictRedis()
        # the RQ worker writes each job to stderr: just noise here
        quiet = logging.getLogger("rq.worker")
        self.addCleanup(setattr, quiet, "disabled", quiet.disabled)
        quiet.disabled = True
        self.queue = rq.Queue("orders", connection=self.redis)

    def test_the_failed_job_goes_once_with_its_name_and_the_job_logs_leave_at_the_end(self) -> None:
        import fita.rq

        self.client._lanes["logs"]._interval = 60.0
        self.queue.enqueue(charge, 88231)
        self.queue.enqueue(add, 1, 2)
        fita.rq.SimpleWorker([self.queue], connection=self.redis).work(burst=True)
        # the end of each job has already sent: nothing is left waiting for the interval
        self.assertEqual(sum(len(lane._items) for lane in self.client._lanes.values()), 0)
        [event] = self.errors(1)
        self.assertEqual(event["exception"]["values"][-1]["value"], "gateway down 88231")
        self.assertEqual(event["exception"]["values"][-1]["mechanism"], {"type": "rq", "handled": False})
        self.assertEqual(event["transaction"], "tests.test_workers.charge")
        self.assertEqual(event["tags"]["rq.job"], "tests.test_workers.charge")
        self.assertEqual(event["extra"]["queue"], "orders")
        self.assertEqual([log["message"] for log in self.ingest.items("/v1/logs")], ["charging"])
        # RQ carries on with its own work: the job goes to the failed queue
        self.assertEqual(self.queue.failed_job_registry.count, 1)

    @unittest.skipUnless(hasattr(os, "fork"), "no fork")
    def test_the_forking_worker_sends_from_the_child_before_its_os_exit(self) -> None:
        import fita.rq

        self.client._lanes["logs"]._interval = 60.0
        self.queue.enqueue(charge, 5)
        fita.rq.Worker([self.queue], connection=self.redis).work(burst=True)
        [event] = self.errors(1)
        self.assertEqual(event["exception"]["values"][-1]["value"], "gateway down 5")
        self.assertEqual([log["message"] for log in self.ingest.items("/v1/logs")], ["charging"])

    @unittest.skipUnless(HAS_OTEL, "without the tracing extra")
    def test_a_job_continues_the_trace_of_the_request_that_queued_it(self) -> None:
        import fita.rq

        self.start_tracing()
        with self.client.span("request"), self.client.with_user("u_1"):
            queued = self.queue.enqueue(charge, 1, meta={"own": 1})
        alone = self.queue.enqueue(add, 1, 2)
        self.assertEqual((queued.meta["own"], alone.meta), (1, {}))
        fita.rq.SimpleWorker([self.queue], connection=self.redis).work(burst=True)
        [event] = self.errors(1)
        self.assertNotIn("user", event)
        spans = {s["name"]: s for s in self.spans() if s["scope"] == "fita.tracing"}
        request, job = spans["request"], spans["tests.test_workers.charge"]
        self.assertEqual((job["traceId"], job["parentSpanId"]), (request["traceId"], request["spanId"]))
        self.assertEqual((job["kind"], job["status"]["code"]), (5, 2))
        self.assertEqual(attrs(job)["messaging.destination.name"], "orders")
        self.assertEqual(event["contexts"]["trace"]["span_id"], job["spanId"])
        self.assertNotEqual(spans["tests.test_workers.add"]["traceId"], request["traceId"])
        ours = rq.job.Job.__dict__["create"]
        self.client.close(0.5)
        self.assertIsNot(rq.job.Job.__dict__["create"], ours)

    def test_the_exception_handler_alone_in_a_worker_of_the_app(self) -> None:
        import fita.rq

        self.queue.enqueue(charge, 7)
        rq.SimpleWorker([self.queue], connection=self.redis, exception_handlers=[fita.rq.exception_handler]).work(
            burst=True
        )
        [event] = self.errors(1)
        self.assertEqual(event["transaction"], "tests.test_workers.charge")
        self.assertEqual(self.queue.failed_job_registry.count, 1)


if __name__ == "__main__":
    unittest.main()
