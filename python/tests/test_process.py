"""The process: the unhandled error, the end and SIGTERM, in real subprocesses."""

from __future__ import annotations

import io
import json
import os
import signal
import subprocess
import sys
import threading
import time
import unittest
from pathlib import Path
from typing import Any
from unittest import mock

from fita import Client, _process, _threads

from .fake_ingest import FakeIngest
from .support import EVERYONE, toggle

FIXTURES = Path(__file__).resolve().parent / "fixtures"
KEY = "fita_br_sec_test1234567890"


class TheProcess(unittest.TestCase):
    def setUp(self) -> None:
        self.ingest = FakeIngest().start()
        env = {k: v for k, v in os.environ.items() if not k.startswith("FITA_")}
        env.update({"FITA_KEY": KEY, "FITA_HOST": self.ingest.url, "FITA_SERVICE": "process", "FITA_RELEASE": "r1"})
        self.env = env

    def tearDown(self) -> None:
        self.ingest.close()

    def run_fixture(self, name: str, *args: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, str(FIXTURES / name), *args],
            env=self.env,
            capture_output=True,
            text=True,
            timeout=20,
        )

    @unittest.skipUnless(hasattr(os, "fork"), "no fork")
    def test_the_children_of_multiprocessing_send_before_they_leave(self) -> None:
        result = self.run_fixture("children.py")
        self.assertEqual((result.returncode, result.stderr), (0, ""))
        logs = [log for req in self.ingest.at("/v1/logs") for log in req.json()]
        self.assertEqual(sorted(log["message"] for log in logs), ["child 0", "child 1", "parent"])

    @unittest.skipUnless(hasattr(os, "fork"), "no fork")
    def test_in_uwsgi_the_master_starts_no_thread_and_each_worker_its_own(self) -> None:
        self.ingest.rules = [toggle("new", [EVERYONE])]
        result = self.run_fixture("uwsgi_app.py", "threads")
        self.assertEqual((result.returncode, result.stderr), (0, ""))
        self.assertEqual(result.stdout.split("\n")[:-1], ["ready True threads 1", *["flag True"] * 3])
        logs = [log for req in self.ingest.at("/v1/logs") for log in req.json()]
        self.assertEqual([log["message"] for log in logs].count("boot"), 1)
        self.assertEqual([log["worker"] for log in logs if log["message"] == "hit"], [1, 2, 1])

    @unittest.skipUnless(hasattr(os, "fork"), "no fork")
    def test_uwsgi_without_threads_is_said(self) -> None:
        self.assertEqual(self.run_fixture("uwsgi_app.py").stderr.count("Turn on `enable-threads`"), 1)

    def event(self) -> dict:
        [req] = self.ingest.wait_for("/api/1/envelope/")
        return json.loads(req.body.split("\n")[2])

    def test_unhandled_error_is_sent_written_to_stderr_and_exits_with_1(self) -> None:
        started = time.monotonic()
        done = self.run_fixture("crash.py")
        self.assertEqual(done.returncode, 1)
        self.assertIn("Traceback (most recent call last)", done.stderr)
        self.assertIn("TypeError: unhandled crash", done.stderr)
        self.assertLess(time.monotonic() - started, 10)
        last = self.event()["exception"]["values"][-1]
        self.assertEqual((last["type"], last["value"]), ("TypeError", "unhandled crash"))
        self.assertEqual(last["mechanism"], {"type": "excepthook", "handled": False})
        self.assertEqual(last["stacktrace"]["frames"][-1]["function"], "charge")

    def test_the_app_that_handles_its_own_error_decides(self) -> None:
        done = self.run_fixture("handled.py")
        self.assertEqual(done.stderr, "the app handled it its own way: handled by the app\n")
        self.assertEqual(done.returncode, 1)
        self.assertEqual(self.event()["exception"]["values"][-1]["value"], "handled by the app")

    def test_an_error_in_a_thread_is_sent_and_the_process_goes_on(self) -> None:
        done = self.run_fixture("thread_crash.py")
        self.assertEqual(done.returncode, 0)
        self.assertIn("the process carried on", done.stdout)
        self.assertIn("RuntimeError: thread crash", done.stderr)
        last = self.event()["exception"]["values"][-1]
        self.assertEqual(last["mechanism"], {"type": "threading", "handled": False})

    def test_the_normal_end_sends_what_is_in_the_queue(self) -> None:
        done = self.run_fixture("exit_flush.py")
        self.assertEqual(done.returncode, 0)
        self.assertEqual([log["message"] for log in self.ingest.items("/v1/logs")], ["last log"])

    def test_a_log_while_the_interpreter_ends_does_not_hold_the_process(self) -> None:
        process = subprocess.Popen(
            [sys.executable, str(FIXTURES / "del_at_end.py")],
            env=self.env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            out, err = process.communicate(timeout=10)
        except subprocess.TimeoutExpired:
            # stuck like this, it does not even respond to SIGTERM
            process.kill()
            process.communicate()
            self.fail("the process did not end")
        self.assertEqual((process.returncode, err), (0, ""))
        self.assertEqual(out, "end of the script\n__del__ finished\n")
        self.assertEqual([log["message"] for log in self.ingest.items("/v1/logs")], ["before the end"])

    def _signal(self, name: str) -> subprocess.Popen[str]:
        process = subprocess.Popen(
            [sys.executable, str(FIXTURES / name)],
            env=self.env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        assert process.stdout is not None
        self.assertEqual(process.stdout.readline().strip(), "ready")
        process.send_signal(signal.SIGTERM)
        process.wait(10)
        self.addCleanup(process.stdout.close)
        self.addCleanup(process.stderr.close)  # type: ignore[union-attr]
        return process

    @unittest.skipUnless(hasattr(signal, "SIGTERM") and os.name == "posix", "POSIX signals")
    def test_sigterm_sends_what_is_missing_and_ends_by_the_signal(self) -> None:
        process = self._signal("sigterm.py")
        self.assertEqual(process.returncode, -signal.SIGTERM)
        self.assertEqual([log["message"] for log in self.ingest.items("/v1/logs")], ["before the signal"])

    @unittest.skipUnless(hasattr(signal, "SIGTERM") and os.name == "posix", "POSIX signals")
    def test_with_the_app_handler_the_app_decides(self) -> None:
        process = self._signal("sigterm_app.py")
        self.assertEqual(process.returncode, 3)
        assert process.stdout is not None
        self.assertIn("the app left its own way", process.stdout.read())
        # the app's sys.exit goes through atexit, which sends what is left
        self.assertEqual([log["message"] for log in self.ingest.items("/v1/logs")], ["before the signal"])


class TheHooks(unittest.TestCase):
    """The process hooks, right here: in a process that ends by a signal, coverage sees nothing."""

    def setUp(self) -> None:
        self.calls: list[Any] = []
        for owner, name in ((sys, "excepthook"), (threading, "excepthook")):
            self.addCleanup(setattr, owner, name, getattr(owner, name))

    def hook(self) -> Any:
        return _process.hook_uncaught(
            lambda error, origin: self.calls.append((origin, error)), lambda: self.calls.append("waited")
        )

    def test_the_error_goes_the_hook_of_the_app_runs_and_then_it_waits(self) -> None:
        sys.excepthook = lambda kind, value, tb: self.calls.append("the app's")
        undo = self.hook()
        error = ValueError("x")
        sys.excepthook(ValueError, error, None)
        self.assertEqual(self.calls, [("excepthook", error), "the app's", "waited"])
        undo()
        self.calls.clear()
        sys.excepthook(ValueError, error, None)
        self.assertEqual(self.calls, ["the app's"])

    def test_ctrl_c_is_not_an_error_and_a_hook_of_the_app_that_breaks_does_not_stop_the_send(self) -> None:
        def broken(kind: Any, value: Any, tb: Any) -> None:
            raise RuntimeError("the app's failed")

        sys.excepthook = broken
        self.addCleanup(self.hook())
        sys.excepthook(KeyboardInterrupt, KeyboardInterrupt(), None)
        self.assertEqual(self.calls, ["waited"])

    def test_the_end_of_a_thread_by_sys_exit_is_not_an_error(self) -> None:
        threading.excepthook = lambda args: self.calls.append("the app's")
        self.addCleanup(self.hook())
        error = SystemExit(1)
        threading.excepthook(threading.ExceptHookArgs((SystemExit, error, None, None)))
        self.assertEqual(self.calls, ["the app's"])

    def test_the_hook_someone_put_over_ours_stays(self) -> None:
        undo = self.hook()

        def theirs(*args: Any) -> None:
            pass

        sys.excepthook = theirs
        threading.excepthook = theirs
        undo()
        self.assertIs(sys.excepthook, theirs)
        self.assertIs(threading.excepthook, theirs)

    @unittest.skipUnless(os.name == "posix", "POSIX signals")
    def test_sigterm_waits_for_the_send_and_gives_the_signal_back_by_the_default(self) -> None:
        self.addCleanup(signal.signal, signal.SIGTERM, signal.getsignal(signal.SIGTERM))
        signal.signal(signal.SIGTERM, signal.SIG_DFL)
        _process.hook_sigterm(lambda: self.calls.append(("sent", threading.current_thread().name)))
        ours = signal.getsignal(signal.SIGTERM)
        with mock.patch.object(
            _process.signal,
            "raise_signal",
            side_effect=lambda signum: self.calls.append((signum, signal.getsignal(signum))),
        ):
            assert callable(ours)
            ours(signal.SIGTERM, None)
        self.assertEqual(self.calls, [("sent", "fita-sigterm"), (signal.SIGTERM, signal.SIG_DFL)])

    @unittest.skipUnless(os.name == "posix", "POSIX signals")
    def test_sigterm_is_given_back_even_if_the_send_cannot_start(self) -> None:
        self.addCleanup(signal.signal, signal.SIGTERM, signal.getsignal(signal.SIGTERM))
        signal.signal(signal.SIGTERM, signal.SIG_DFL)
        _process.hook_sigterm(lambda: None)
        ours = signal.getsignal(signal.SIGTERM)
        assert callable(ours)
        with (
            mock.patch.object(_process, "start_daemon", side_effect=RuntimeError("no thread")),
            mock.patch.object(_process.signal, "raise_signal") as raised,
        ):
            ours(signal.SIGTERM, None)
        raised.assert_called_once_with(signal.SIGTERM)

    @unittest.skipUnless(os.name == "posix", "POSIX signals")
    def test_close_gives_the_default_back_and_outside_the_main_thread_nothing_is_touched(self) -> None:
        self.addCleanup(signal.signal, signal.SIGTERM, signal.getsignal(signal.SIGTERM))
        signal.signal(signal.SIGTERM, signal.SIG_DFL)
        undo = _process.hook_sigterm(lambda: None)
        self.assertIsNot(signal.getsignal(signal.SIGTERM), signal.SIG_DFL)
        undo()
        self.assertIs(signal.getsignal(signal.SIGTERM), signal.SIG_DFL)
        thread = threading.Thread(target=lambda: _process.hook_sigterm(lambda: None)())
        thread.start()
        thread.join()
        self.assertIs(signal.getsignal(signal.SIGTERM), signal.SIG_DFL)


class TheEndingInterpreter(unittest.TestCase):
    """The interpreter shutting down, when no thread can start anymore: nothing here may hang the process."""

    def test_nothing_starts_waits_or_is_queued(self) -> None:
        client = Client(stderr=io.StringIO())
        with mock.patch("sys.is_finalizing", return_value=True):
            with self.assertRaises(RuntimeError):
                _threads.start_daemon(lambda: None, "x")
            client.init(key=KEY)
            self.assertFalse(client.flush(5))
        self.assertIsNone(client._config)

    def test_where_the_signals_cannot_be_blocked_the_thread_starts_anyway(self) -> None:
        ran = threading.Event()
        with mock.patch.object(_threads.signal, "pthread_sigmask", side_effect=OSError("not allowed")):
            _threads.start_daemon(ran.set, "x")
        self.assertTrue(ran.wait(2))

    @unittest.skipUnless(hasattr(signal, "pthread_sigmask"), "no signal mask")
    def test_the_thread_is_deaf_to_the_signals_of_the_process_and_the_app_s_is_not(self) -> None:
        masks: list[set[Any]] = []
        thread = _threads.start_daemon(lambda: masks.append(signal.pthread_sigmask(signal.SIG_BLOCK, [])), "x")
        thread.join(2)
        self.assertIn(signal.SIGTERM, masks[0])
        self.assertNotIn(signal.SIGSEGV, masks[0])
        self.assertNotIn(signal.SIGTERM, signal.pthread_sigmask(signal.SIG_BLOCK, []))


if __name__ == "__main__":
    unittest.main()
