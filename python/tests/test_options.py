"""The ``fita.init`` options the specification asks of every server language: the region, the batch,
``sample_rate``, the discovered service, and the error sent only once."""

from __future__ import annotations

import json
import os
import tempfile
import time
import unittest
from pathlib import Path
from typing import Any
from unittest import mock

from fita import _bridge, _service
from fita._keys import safe_host
from fita._service import _from_text, discover_service

from .test_client import Base


class Region(Base):
    def test_without_host_the_address_is_the_one_of_the_key_region(self) -> None:
        c = self.start(host=None, key="fita_us_sec_test1234567890")
        self.assertEqual(c._config.host, "https://in-us.fita.sh")  # type: ignore[union-attr]

    def test_a_region_that_contradicts_the_key_loses_to_the_key_with_one_warning(self) -> None:
        c = self.start(host=None, region="de")
        self.assertEqual(c._config.host, "https://in-br.fita.sh")  # type: ignore[union-attr]
        self.assertEqual(self.warnings.count("the key belongs to region br, not de"), 1)

    def test_the_same_region_as_the_key_says_nothing(self) -> None:
        c = self.start(host=None, region="br")
        self.assertEqual(c._config.host, "https://in-br.fita.sh")  # type: ignore[union-attr]
        self.assertEqual(self.warnings, "")

    def test_an_unknown_region_warns(self) -> None:
        self.start(host=None, region="xx")
        self.assertIn("region 'xx' does not exist", self.warnings)

    def test_fita_region_from_the_environment(self) -> None:
        os.environ["FITA_REGION"] = "us"
        self.start(host=None)
        self.assertIn("the key belongs to region br, not us", self.warnings)


class Batch(Base):
    def lanes(self, c: Any) -> dict[str, Any]:
        return {name: (lane._interval, lane._max_items, lane._max_bytes) for name, lane in c._lanes.items()}

    def test_the_default_is_one_second_500_items_and_1_mb(self) -> None:
        lanes = self.lanes(self.start())
        self.assertEqual(lanes["logs"], (1.0, 500, 1024 * 1024))
        self.assertEqual(lanes["events"], (1.0, 500, 1024 * 1024))
        self.assertEqual(lanes["traces"], (1.0, 100, 1024 * 1024))
        self.assertEqual(self.warnings, "")

    def test_smaller_values_are_used(self) -> None:
        lanes = self.lanes(self.start(batch={"interval": 0.2, "max_items": 10, "max_bytes": 64 * 1024}))
        self.assertEqual(lanes["logs"], (0.2, 10, 64 * 1024))
        self.assertEqual(lanes["traces"], (0.2, 10, 64 * 1024))
        # an error always goes out on its own
        self.assertEqual(lanes["errors"][1], 1)

    def test_values_out_of_range_become_the_limit_with_a_warning(self) -> None:
        lanes = self.lanes(
            self.start(batch={"interval": 600, "max_items": 5000, "max_bytes": 50 * 1024 * 1024, "x": 1})
        )
        self.assertEqual(lanes["logs"], (60.0, 500, 1024 * 1024))
        self.assertIn("batch.interval goes from 0.1 to 60, and 600 is outside: using 60", self.warnings)
        self.assertIn("batch.max_items goes from 1 to 500, and 5000 is outside: using 500", self.warnings)
        self.assertIn("ignored: x", self.warnings)
        # one per wrong value
        self.assertEqual(self.warnings.count("[fita]"), 4)

    def test_too_small_and_strange_values(self) -> None:
        lanes = self.lanes(self.start(batch={"interval": 0.001, "max_items": "ten", "max_bytes": True}))
        self.assertEqual(lanes["logs"], (0.1, 500, 1024 * 1024))
        self.assertIn("batch.max_items must be a number", self.warnings)

    def test_the_batch_goes_out_at_max_items(self) -> None:
        c = self.start(batch={"interval": 60, "max_items": 3})
        for i in range(3):
            c.info(f"log {i}")
        [req] = self.ingest.wait_for("/v1/logs")
        self.assertEqual(len(req.json()), 3)


class SampleRate(Base):
    def test_the_init_option_reaches_the_tracing_package(self) -> None:
        self.start(sample_rate=0.25)
        assert _bridge.sink is not None
        self.assertEqual(_bridge.sink.sample_rate(), 0.25)

    def test_the_environment_wins_over_the_code(self) -> None:
        os.environ["FITA_SAMPLE_RATE"] = "0.5"
        self.start(sample_rate=0.25)
        assert _bridge.sink is not None
        self.assertEqual(_bridge.sink.sample_rate(), 0.5)

    def test_without_it_the_tracing_package_decides(self) -> None:
        self.start()
        assert _bridge.sink is not None
        self.assertIsNone(_bridge.sink.sample_rate())

    def test_out_of_range_is_clamped_with_a_warning(self) -> None:
        self.start(sample_rate=7)
        assert _bridge.sink is not None
        self.assertEqual(_bridge.sink.sample_rate(), 1.0)
        self.assertIn("sample_rate 7.0 is outside 0 to 1", self.warnings)


class Service(Base):
    def setUp(self) -> None:
        super().setUp()
        self.cwd = os.getcwd()
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        self.saved_otel = os.environ.pop("OTEL_SERVICE_NAME", None)

    def tearDown(self) -> None:
        os.chdir(self.cwd)
        if self.saved_otel is not None:
            os.environ["OTEL_SERVICE_NAME"] = self.saved_otel
        else:
            os.environ.pop("OTEL_SERVICE_NAME", None)
        super().tearDown()

    def in_project(self, text: str) -> None:
        root = Path(self.dir.name)
        (root / "pyproject.toml").write_text(text, encoding="utf-8")
        (root / "app").mkdir()
        os.chdir(root / "app")

    def service(self) -> str:
        c = self.start(service=None)
        return c._config.service  # type: ignore[union-attr]

    def test_the_project_name_of_the_pyproject(self) -> None:
        self.in_project('[tool.x]\nname = "no"\n\n[project]\nname = "my-api"\nversion = "1"\n')
        self.assertEqual(self.service(), "my-api")

    def test_the_poetry_name(self) -> None:
        self.in_project('[tool.poetry]\nname = "shop"\n')
        self.assertEqual(self.service(), "shop")

    def test_otel_service_name_comes_before_the_project(self) -> None:
        self.in_project('[project]\nname = "my-api"\n')
        os.environ["OTEL_SERVICE_NAME"] = "from-otel"
        self.assertEqual(self.service(), "from-otel")

    def test_the_option_and_fita_service_come_first(self) -> None:
        self.in_project('[project]\nname = "my-api"\n')
        os.environ["OTEL_SERVICE_NAME"] = "from-otel"
        c = self.start(service="checkout")
        self.assertEqual(c._config.service, "checkout")  # type: ignore[union-attr]

    def test_without_anything_it_is_python(self) -> None:
        os.chdir(self.dir.name)
        found = discover_service()
        self.assertEqual(self.service(), found or "python")

    def test_a_strange_name_is_ignored(self) -> None:
        self.in_project('[project]\nname = "../../etc"\n')
        self.assertNotEqual(self.service(), "../../etc")

    def test_the_310_reader_understands_the_same(self) -> None:
        self.assertEqual(_from_text('[project]\nname = "my-api" # the name\n'), "my-api")
        self.assertEqual(_from_text("[tool.poetry]\nname = 'shop'\n"), "shop")
        self.assertIsNone(_from_text('[tool.x]\nname = "no"\n'))


class OnceOnly(Base):
    def envelopes(self) -> list[dict[str, Any]]:
        return [json.loads(r.body.split("\n")[2]) for r in self.ingest.at("/api/1/envelope/")]

    def test_the_same_error_leaves_once_and_gets_the_same_id(self) -> None:
        c = self.start(capture_uncaught=True)
        error = ValueError("once")
        first = c.capture_error(error)
        second = c.capture_error(error)
        third = c._capture_unhandled(error, "django")
        self.assertIsNotNone(first)
        self.assertEqual(first, second)
        self.assertEqual(first, third)
        self.assertTrue(c.flush(2))
        time.sleep(0.1)
        self.assertEqual(len(self.envelopes()), 1)

    def test_a_new_error_with_the_old_one_as_cause_still_leaves(self) -> None:
        c = self.start()
        cause = ValueError("cause")
        c.capture_error(cause)
        try:
            raise RuntimeError("new") from cause
        except RuntimeError as err:
            c.capture_error(err)
        self.assertTrue(c.flush(2))
        self.assertEqual(len(self.ingest.wait_for("/api/1/envelope/", 2)), 2)

    def test_the_unhandled_one_carries_mechanism_tags_and_transaction(self) -> None:
        c = self.start(capture_uncaught=True)
        c._capture_unhandled(KeyError("k"), "celery", fields={"task": "t"}, tags={"celery.task": "t"}, transaction="t")
        self.assertTrue(c.flush(2))
        [event] = self.envelopes()
        self.assertEqual(event["exception"]["values"][-1]["mechanism"], {"type": "celery", "handled": False})
        self.assertEqual(event["tags"]["celery.task"], "t")
        self.assertEqual(event["transaction"], "t")
        self.assertEqual(event["extra"], {"task": "t"})

    def test_without_capture_uncaught_what_the_framework_caught_does_not_go(self) -> None:
        c = self.start()
        self.assertIsNone(c._capture_unhandled(KeyError("k"), "django"))
        self.assertIsNotNone(c.capture_error(KeyError("k")))


class Defaults(Base):
    def test_log_level_is_info_in_production_and_debug_outside(self) -> None:
        c = self.start()
        self.assertEqual(c._config.min_level, 1)  # type: ignore[union-attr]
        c.close(0.5)
        c = self.start(env="staging")
        self.assertEqual(c._config.min_level, 0)  # type: ignore[union-attr]

    def test_development_writes_and_does_not_send(self) -> None:
        c = self.start(env="development")
        c.info("console only")
        c.capture_error(ValueError("not this one either"))
        c.flush(0.5)
        self.assertEqual(self.ingest.received, [])
        self.assertIn("(development, not sent) log", self.warnings)
        self.assertIn("(development, not sent) error", self.warnings)


class Edges(Base):
    """The rest of the options: what is not valid becomes the default, with a warning when it was a mistake."""

    def config(self, **options: Any) -> Any:
        c = self.start(**options)
        self.addCleanup(c.close, 0.5)
        assert c._config is not None
        return c._config

    def test_numbers_out_of_place_become_the_default(self) -> None:
        config = self.config(flags_interval="30", buffer_bytes=-1, before_send="nothing")
        self.assertEqual((config.flags_interval, config.max_buffer), (30.0, 10 * 1024 * 1024))
        self.assertIsNone(config.before_send)

    def test_what_is_not_a_fraction_warns_and_samples_everything(self) -> None:
        for value in (True, "half", float("nan"), float("inf")):
            with self.subTest(value=value):
                self.stderr.truncate(0)
                self.assertEqual(self.config(sample_rate=value).sample_rate, 1.0)
                self.assertIn("is not a number between 0 and 1; using 1", self.warnings)

    def test_a_machine_without_a_name(self) -> None:
        with mock.patch("socket.gethostname", side_effect=OSError("no name")):
            c = self.start()
        c.capture_error(ValueError("x"))
        c.metric("queue", 1)
        self.assertTrue(c.flush(3))
        event = json.loads(self.ingest.at("/api/1/envelope/")[0].body.split("\n")[2])
        self.assertEqual(event["server_name"], "")
        resource = self.ingest.at("/v1/metrics")[0].json()["resourceMetrics"][0]["resource"]
        self.assertNotIn("host.name", [a["key"] for a in resource["attributes"]])

    def test_the_lists_and_the_burst_that_are_not_ones(self) -> None:
        config = self.config(
            ignore_paths="/x", ignore_errors=3, keep_properties="plan", trace_propagation_targets=9, burst={"max": -1}
        )
        for name in ("ignore_paths", "ignore_errors", "keep_properties", "trace_propagation_targets", "burst"):
            self.assertIn(f"{name} must be", self.warnings)
        self.assertEqual((config.burst.max_logs, config.keep_properties, config.targets), (10_000, [], []))
        self.assertEqual(self.config(burst={"max": 5, "period": 1}).burst, (5, 1.0))

    def test_the_environment_wins_in_the_lists_too(self) -> None:
        env = {
            "FITA_IGNORE_PATHS": "/ping, saude/",
            "FITA_IGNORE_STATIC_ASSETS": "false",
            "FITA_TRACE_PROPAGATION_TARGETS": "a.example, *.b.example",
        }
        with mock.patch.dict(os.environ, env):
            config = self.config(ignore_static_assets=True, trace_propagation_targets=["c.example"])
        self.assertLessEqual({"/ping", "/saude", "/health"}, set(config.ignored_paths))
        self.assertFalse(config.ignore_static)
        self.assertEqual(len(config.targets), 2)
        with mock.patch.dict(os.environ, {"FITA_TRACE_ROUTINE": "1"}):
            self.assertEqual(self.config(trace_routine=False).ignored_paths, [])

    def test_a_redact_that_is_not_one_is_said(self) -> None:
        for wrong in ("cpf", {"allow": "cpf"}, {"patterns": 1}, {"allowed": ["cpf"]}):
            self.stderr.truncate(0)
            self.config(redact=wrong)
            self.assertIn("redact must be", self.warnings, wrong)
        self.stderr.truncate(0)
        for right in (None, ["cpf"], {}, {"fields": ("x",), "patterns": False}):
            self.config(redact=right)
        self.assertNotIn("redact must be", self.warnings)

    def test_the_release_of_the_host_comes_after_ours(self) -> None:
        with mock.patch.dict(os.environ, {"GITHUB_SHA": "abc", "RENDER_GIT_COMMIT": " def "}):
            self.assertEqual(self.config(release=None).release, "def")
            self.assertEqual(self.config(release="v1").release, "v1")

    def test_in_development_the_trace_is_only_announced_and_after_close_not_even_that(self) -> None:
        c = self.start(env="development")
        sink = _bridge.sink
        assert sink is not None
        sink.send_spans({"scopeSpans": []})
        self.assertEqual(self.warnings.count("(development, not sent) trace"), 1)
        c.close(0.5)
        sink.send_spans({"scopeSpans": []})
        self.assertEqual(self.warnings.count("(development, not sent) trace"), 1)
        self.assertEqual(self.ingest.received, [])


class UnsafeHosts(unittest.TestCase):
    def test_an_address_that_is_not_safe_is_refused(self) -> None:
        for raw in (
            None,
            "",
            "https://in br.example",
            "https://[::2]/",
            "https://[crooked/",
            "https://example.com:port",
            "https://ana:test@example.com",
            "https://example.com?x=1",
            "https://",
            "https://a_b.example",
            "https://" + "ç" * 70 + ".example",
            "ftp://example.com",
        ):
            with self.subTest(raw=raw):
                self.assertIsNone(safe_host(raw))  # type: ignore[arg-type]
        self.assertEqual(safe_host("http://[::1]:8080/"), "http://[::1]:8080")
        self.assertEqual(safe_host("https://IN.example:443/v/"), "https://in.example/v")


class ProjectFile(unittest.TestCase):
    def test_a_file_that_cannot_be_read_leaves_the_name_to_the_next(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "pyproject.toml"
            for content in (b"[project\n", b"\xff\xfe", b"[project]\nname = 3\n", b"#" * (513 * 1024)):
                path.write_bytes(content)
                self.assertIsNone(_service._read(folder))
            path.write_text('[project]\nname = "shop"\n', encoding="utf-8")
            self.assertEqual(_service._read(folder), "shop")

    def test_without_the_current_folder_nor_a_script_there_is_no_name(self) -> None:
        with mock.patch("os.getcwd", side_effect=FileNotFoundError), mock.patch.dict("sys.modules", __main__=None):
            self.assertIsNone(discover_service())


if __name__ == "__main__":
    unittest.main()
