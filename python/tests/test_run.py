"""``fita-run``: the SDK turned on from the environment, without a line in the app's code, with the app's exit
code and ``sitecustomize`` as they would be without it."""

from __future__ import annotations

import contextlib
import io
import os
import shutil
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path
from unittest import mock

from fita import run

from .fake_ingest import FakeIngest
from .test_client import KEY

APP = textwrap.dedent(
    """
    import asyncio, gc, logging, sys
    import fita
    logging.basicConfig(level=logging.INFO)
    logging.getLogger("app").info("started without init in the code")

    async def forgotten():
        raise LookupError("forgotten task")

    async def main():
        asyncio.create_task(forgotten())
        await asyncio.sleep(0.01)
        gc.collect()

    asyncio.run(main())
    gc.collect()
    print("args", sys.argv[1:])
    raise RuntimeError("unhandled crash")
    """
)


class Run(unittest.TestCase):
    def setUp(self) -> None:
        self.ingest = FakeIngest().start()
        self.addCleanup(self.ingest.close)
        self.dir = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.dir, True)
        (self.dir / "app.py").write_text(APP, encoding="utf-8")
        self.env = {k: v for k, v in os.environ.items() if not k.startswith("FITA_")}
        self.env.update({"FITA_KEY": KEY, "FITA_HOST": self.ingest.url, "FITA_SERVICE": "launched", "FITA_ENV": "test"})

    def run_app(self, *args: str, env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, "-m", "fita.run", sys.executable, str(self.dir / "app.py"), *args],
            capture_output=True,
            text=True,
            timeout=60,
            env=env or self.env,
            cwd=self.dir,
        )

    def test_the_app_runs_with_the_sdk_on_and_exits_as_it_would(self) -> None:
        out = self.run_app("--port", "8000")
        self.assertEqual(out.returncode, 1, out.stderr)
        self.assertIn("args ['--port', '8000']", out.stdout)
        # Python still writes the error, as without the SDK
        self.assertIn("RuntimeError: unhandled crash", out.stderr)
        bodies = [r.body for r in self.ingest.at("/api/1/envelope/")]
        self.assertEqual(len(bodies), 2, out.stderr)
        self.assertTrue(any("unhandled crash" in b for b in bodies))
        self.assertTrue(any("forgotten task" in b for b in bodies))
        [log] = [x for x in self.ingest.items("/v1/logs") if x["message"] == "started without init in the code"]
        self.assertEqual(log["service"], "launched")

    def test_the_sitecustomize_the_app_already_had_still_runs(self) -> None:
        own = self.dir / "own"
        own.mkdir()
        (own / "sitecustomize.py").write_text("print('the app had its own')\n", encoding="utf-8")
        env = {**self.env, "PYTHONPATH": str(own)}
        out = self.run_app(env=env)
        self.assertIn("the app had its own", out.stdout)
        self.assertEqual(len(self.ingest.at("/api/1/envelope/")), 2, out.stderr)

    def test_without_a_key_the_app_runs_the_same(self) -> None:
        env = {k: v for k, v in self.env.items() if k != "FITA_KEY"}
        out = self.run_app(env=env)
        self.assertEqual(out.returncode, 1)
        self.assertIn("args []", out.stdout)
        self.assertEqual(self.ingest.received, [])

    def test_a_command_that_does_not_exist(self) -> None:
        out = subprocess.run(
            [sys.executable, "-m", "fita.run", "this-command-is-missing"], capture_output=True, text=True, timeout=30
        )
        self.assertEqual(out.returncode, 127)
        self.assertIn("command not found", out.stderr)

    def test_without_arguments_it_explains(self) -> None:
        out = subprocess.run([sys.executable, "-m", "fita.run"], capture_output=True, text=True, timeout=30)
        self.assertEqual(out.returncode, 64)
        self.assertIn("usage: fita-run", out.stdout)

    def test_a_command_that_does_not_run(self) -> None:
        for error, code, reason in (
            (FileNotFoundError(2, "gone"), 127, "command not found"),
            (PermissionError(13, "no permission"), 126, "could not run"),
        ):
            stderr = io.StringIO()
            with (
                self.subTest(code=code),
                mock.patch.dict(os.environ),
                mock.patch("os.execv", side_effect=error),
                contextlib.redirect_stderr(stderr),
                self.assertRaises(SystemExit) as done,
            ):
                run.main([sys.executable])
            self.assertEqual(done.exception.code, code)
            self.assertIn(reason, stderr.getvalue())

    def test_the_folder_goes_first_in_the_path_and_once(self) -> None:
        with (
            mock.patch.dict(os.environ, {"PYTHONPATH": os.pathsep.join(["/a", run.boot_dir(), "/b"])}),
            mock.patch("os.execv") as execv,
        ):
            run.main([sys.executable, "app.py"])
            self.assertEqual(os.environ["PYTHONPATH"].split(os.pathsep), [run.boot_dir(), "/a", "/b"])
        execv.assert_called_once_with(sys.executable, [sys.executable, "app.py"])

    def test_the_command_is_declared_in_the_package(self) -> None:
        text = (Path(__file__).resolve().parents[1] / "pyproject.toml").read_text(encoding="utf-8")
        self.assertIn('fita-run = "fita.run:main"', text)


if __name__ == "__main__":
    unittest.main()
