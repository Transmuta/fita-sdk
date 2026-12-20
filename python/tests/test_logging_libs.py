"""The real structlog and loguru (the ``test`` group in ``uv.lock``): the log goes with its fields, the error
goes without source code, and nothing goes twice."""

from __future__ import annotations

import io
import logging
import sys
import unittest
from typing import Any
from unittest import mock

from .support import Integration

try:
    import structlog

    HAS_STRUCTLOG = True
except ImportError:
    HAS_STRUCTLOG = False

try:
    from loguru import logger as loguru_logger

    HAS_LOGURU = True
except ImportError:
    HAS_LOGURU = False


@unittest.skipUnless(HAS_STRUCTLOG, "without structlog")
class Structlog(Integration):
    def setUp(self) -> None:
        super().setUp()
        self.addCleanup(structlog.reset_defaults)

    def test_the_event_goes_with_its_fields_and_continues_as_it_was(self) -> None:
        import fita.structlog

        out = io.StringIO()
        structlog.configure(
            processors=[
                structlog.processors.add_log_level,
                structlog.processors.format_exc_info,
                fita.structlog.processor,
                structlog.processors.JSONRenderer(),
            ],
            logger_factory=structlog.PrintLoggerFactory(out),
        )
        log = structlog.get_logger().bind(order=88231)
        log.info("charging", gateway="new", senha="must-not-leak")
        log.debug("below the level")
        try:
            raise ConnectionError("gateway down")
        except ConnectionError:
            log.exception("failed")
        first, second = self.logs()
        self.assertEqual(first["message"], "charging")
        self.assertEqual((first["level"], first["order"], first["gateway"]), ("info", 88231, "new"))
        self.assertEqual(first["senha"], "[redacted]")
        self.assertEqual(second["level"], "error")
        self.assertEqual(second["error"]["name"], "ConnectionError")
        self.assertNotIn('raise ConnectionError("gateway down")', second["error"]["stack"])
        self.assertNotIn("exception", second)
        # the app's chain went on unchanged: the renderer got the whole event
        self.assertIn('"senha": "must-not-leak"', out.getvalue())
        self.assertIn('"exception": "Traceback', out.getvalue())

    def test_over_the_standard_logging_it_goes_once_by_fita_s_handler(self) -> None:
        import fita.structlog
        from fita import Client

        from .test_client import KEY

        self.client.close(0.5)
        c = Client(stderr=self.stderr)
        c.init(key=KEY, host=self.ingest.url, flush_on_exit=False, capture_uncaught=False, service="shop")
        import fita

        saved = fita._client
        fita._client = c
        self.addCleanup(setattr, fita, "_client", saved)
        self.addCleanup(c.close, 0.5)

        handler = logging.StreamHandler(io.StringIO())
        handler.setFormatter(
            structlog.stdlib.ProcessorFormatter(
                processors=[
                    structlog.stdlib.ProcessorFormatter.remove_processors_meta,
                    structlog.processors.JSONRenderer(),
                ]
            )
        )
        app_logger = logging.getLogger("shop.structlog")
        app_logger.addHandler(handler)
        app_logger.setLevel(logging.INFO)
        self.addCleanup(app_logger.removeHandler, handler)
        structlog.configure(
            processors=[
                structlog.stdlib.add_log_level,
                fita.structlog.processor,
                structlog.stdlib.ProcessorFormatter.wrap_for_formatter,
            ],
            logger_factory=structlog.stdlib.LoggerFactory(),
            wrapper_class=structlog.stdlib.BoundLogger,
        )
        structlog.get_logger("shop.structlog").info("through logging", order=7)
        c.flush(3)
        [log] = self.ingest.items("/v1/logs")
        self.assertEqual((log["message"], log["order"], log["logger"]), ("through logging", 7, "shop.structlog"))


@unittest.skipUnless(HAS_LOGURU, "without loguru")
class Loguru(Integration):
    def test_the_record_goes_with_extra_and_the_error_without_source(self) -> None:
        import fita.loguru

        # loguru's default handler writes the error to stderr: just noise here
        loguru_logger.remove()
        self.addCleanup(loguru_logger.add, sys.stderr)
        sink_id = loguru_logger.add(fita.loguru.sink, level="INFO")
        self.addCleanup(loguru_logger.remove, sink_id)
        out = io.StringIO()
        other = loguru_logger.add(out, level="DEBUG", format="{message}")
        self.addCleanup(loguru_logger.remove, other)
        log = loguru_logger.bind(order=88231)
        log.info("charging")
        log.debug("below the sink's level")
        log.warning("careful", cpf="529.982.247-25")
        try:
            raise ConnectionError("gateway down")
        except ConnectionError:
            log.exception("failed")
        logs: list[dict[str, Any]] = self.logs()
        self.assertEqual(
            [(x["level"], x["message"]) for x in logs], [("info", "charging"), ("warn", "careful"), ("error", "failed")]
        )
        self.assertEqual(logs[0]["order"], 88231)
        self.assertEqual(logs[0]["logger"], "tests.test_logging_libs")
        self.assertEqual(logs[2]["error"]["name"], "ConnectionError")
        self.assertNotIn('raise ConnectionError("gateway down")', logs[2]["error"]["stack"])
        self.assertNotIn("529.982.247-25", str(logs))
        # the app's other sink got everything, as before
        self.assertIn("below the sink's level", out.getvalue())


class TemplatedSecrets(Integration):
    """A message built from a template carries the raw value of the field: the part that came from a field with
    a secret's name goes out hidden, like the field itself, in every logging integration."""

    def assert_hidden(self, logs: list[dict[str, Any]]) -> None:
        self.assertTrue(logs)
        for log in logs:
            self.assertNotIn("s3cr3t0", str(log))
            self.assertNotIn("529.982.247-25", str(log))
            self.assertIn("[redacted]", log["message"])

    def test_the_standard_logging_with_named_args_and_extra(self) -> None:
        self.client.close(0.5)
        from fita import Client

        from .test_client import KEY

        c = Client(stderr=self.stderr)
        c.init(key=KEY, host=self.ingest.url, flush_on_exit=False, capture_uncaught=False, service="shop")
        self.addCleanup(c.close, 0.5)
        log = logging.getLogger("shop.template")
        log.setLevel(logging.INFO)
        log.info("login %(username)s with %(senha)s", {"username": "ana", "senha": "s3cr3t0"})
        log.info("login with password s3cr3t0", extra={"senha": "s3cr3t0"})
        log.info("document %s", "529.982.247-25", extra={"cpf": "529.982.247-25"})
        c.flush(3)
        logs = self.ingest.items("/v1/logs")
        self.assertEqual(len(logs), 3)
        self.assert_hidden(logs)
        self.assertEqual(logs[0]["message"], "login ana with [redacted]")

    @unittest.skipUnless(HAS_STRUCTLOG, "without structlog")
    def test_the_structlog_event(self) -> None:
        import fita.structlog

        self.addCleanup(structlog.reset_defaults)
        structlog.configure(
            processors=[fita.structlog.processor, structlog.processors.JSONRenderer()],
            logger_factory=structlog.PrintLoggerFactory(io.StringIO()),
        )
        password = "s3cr3t0"
        structlog.get_logger().info(f"login with {password}", senha=password, username="ana")
        logs = self.logs()
        self.assert_hidden(logs)
        self.assertEqual(logs[0]["message"], "login with [redacted]")

    @unittest.skipUnless(HAS_LOGURU, "without loguru")
    def test_the_loguru_template_and_kwargs(self) -> None:
        import fita.loguru

        loguru_logger.remove()
        self.addCleanup(loguru_logger.add, sys.stderr)
        sink_id = loguru_logger.add(fita.loguru.sink, level="INFO")
        self.addCleanup(loguru_logger.remove, sink_id)
        loguru_logger.info("login {username} with {senha}", username="ana", senha="s3cr3t0")
        loguru_logger.bind(token="s3cr3t0").info("the token is s3cr3t0")
        logs = self.logs()
        self.assertEqual(len(logs), 2)
        self.assert_hidden(logs)
        self.assertEqual(logs[0]["message"], "login ana with [redacted]")


class NeverBreaksTheLog(Integration):
    """Both integrations run inside the app's log: the event goes on, whatever happens."""

    def test_structlog_gives_the_event_back_as_it_came(self) -> None:
        import fita.structlog

        for event in ("a text", {"event": "hi"}):
            self.assertIs(fita.structlog.processor(None, "info", event), event)
        with mock.patch.object(self.client, "_log", side_effect=RuntimeError("crashed")):
            event = {"event": "hi"}
            self.assertIs(fita.structlog.processor(None, "info", event), event)
        with mock.patch("fita.structlog.current_client", side_effect=RuntimeError("crashed")):
            self.assertIs(fita.structlog.processor(None, "info", event), event)

    def test_structlog_finds_the_error_in_each_form(self) -> None:
        import fita.structlog

        error = ValueError("went wrong")
        for exc_info in (error, (ValueError, error, None)):
            fita.structlog.processor(None, "error", {"event": "failed", "exc_info": exc_info})
        fita.structlog.processor(None, "error", {"event": "no error at all", "exc_info": True})
        logs = self.logs()
        self.assertEqual([x.get("error", {}).get("message") for x in logs], ["went wrong", "went wrong", None])

    def test_loguru_with_a_record_of_another_shape(self) -> None:
        import fita.loguru

        fita.loguru.sink("no record")
        message = mock.Mock(record={"message": "odd level", "level": None, "time": None, "name": 3})
        fita.loguru.sink(message)
        self.client.close(1)
        fita.loguru.sink(message)
        [log] = self.ingest.items("/v1/logs")
        self.assertEqual((log["message"], log["level"]), ("odd level", "info"))
        self.assertNotIn("logger", log)

    def test_off_they_do_nothing(self) -> None:
        import fita.structlog

        self.client.close(1)
        event = {"event": "hi"}
        self.assertIs(fita.structlog.processor(None, "info", event), event)
        self.assertEqual(self.ingest.items("/v1/logs"), [])


if __name__ == "__main__":
    unittest.main()
