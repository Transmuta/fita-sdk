"""The import hook: turns the integration on when the app imports the library, and the app's import goes on as
it would without the SDK, even when something goes wrong."""

from __future__ import annotations

import importlib
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Any
from unittest import mock

from fita import _hooks


class WhenImported(unittest.TestCase):
    def setUp(self) -> None:
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.dir = Path(folder.name)
        sys.path.insert(0, folder.name)
        self.addCleanup(sys.path.remove, folder.name)
        self.finders = list(sys.meta_path)
        self.seen: list[Any] = []

    def module(self, name: str, text: str = "value = 1\n") -> str:
        (self.dir / f"{name}.py").write_text(text, encoding="utf-8")
        importlib.invalidate_caches()
        self.addCleanup(sys.modules.pop, name, None)
        return name

    def wait_for(self, name: str, hook: Any = None) -> Any:
        undo = _hooks.when_imported(name, hook or (lambda module: self.seen.append(module.value)))
        self.addCleanup(undo)
        return undo

    def test_runs_after_the_module_loads_and_the_module_is_as_it_would_be(self) -> None:
        name = self.module("lib_fita_a")
        self.wait_for(name)
        module = importlib.import_module(name)
        self.assertEqual(self.seen, [1])
        self.assertNotIsInstance(module.__loader__, _hooks._Loader)
        self.assertNotIsInstance(module.__spec__.loader, _hooks._Loader)

    def test_already_imported_runs_right_away_and_a_hook_that_breaks_is_swallowed(self) -> None:
        name = self.module("lib_fita_b")
        importlib.import_module(name)
        self.wait_for(name)
        self.assertEqual(self.seen, [1])
        self.wait_for(name, lambda module: 1 / 0)
        self.assertEqual(sys.meta_path, self.finders)

    def test_a_hook_that_breaks_does_not_stop_the_import_nor_the_other_hook(self) -> None:
        name = self.module("lib_fita_c")
        self.wait_for(name, lambda module: 1 / 0)
        self.wait_for(name)
        self.assertEqual(importlib.import_module(name).value, 1)
        self.assertEqual(self.seen, [1])

    def test_the_error_of_the_library_is_the_one_the_app_sees(self) -> None:
        name = self.module("lib_fita_d", "raise RuntimeError('from the library')\n")
        self.wait_for(name)
        with self.assertRaisesRegex(RuntimeError, "from the library"):
            importlib.import_module(name)
        self.assertEqual(self.seen, [])

    def test_a_library_that_is_not_installed_still_says_so(self) -> None:
        self.wait_for("lib_fita_that_does_not_exist")
        with self.assertRaises(ModuleNotFoundError):
            importlib.import_module("lib_fita_that_does_not_exist")

    def test_a_finder_that_breaks_is_the_app_s_problem_and_not_ours(self) -> None:
        name = self.module("lib_fita_e")
        self.wait_for(name)

        class Broken:
            calls = 0

            def find_spec(self, *args: Any) -> Any:
                # breaks only when the hook asks: when Python asks, the import goes on
                Broken.calls += 1
                if Broken.calls == 1:
                    raise RuntimeError("the app's finder")
                return None

        class Old:
            """A finder from before ``find_spec``, which Python 3.10 still accepts."""

            def find_module(self, *args: Any) -> Any:
                return None

        with mock.patch.object(sys, "meta_path", [sys.meta_path[0], Old(), Broken(), *sys.meta_path[1:]]):
            self.assertEqual(importlib.import_module(name).value, 1)
        # without the hook, but with the module
        self.assertEqual(self.seen, [])

    def test_undo_leaves_the_import_system_as_it_was(self) -> None:
        first, second = self.wait_for("lib_fita_f"), self.wait_for("lib_fita_g")
        self.assertIs(sys.meta_path[0], _hooks._finder)
        first()
        self.assertIs(sys.meta_path[0], _hooks._finder)
        second()
        self.assertEqual(sys.meta_path, self.finders)
        second()
        self.assertEqual(sys.meta_path, self.finders)

    def test_undo_when_the_app_already_threw_the_finder_away(self) -> None:
        undo = self.wait_for("lib_fita_h")
        sys.meta_path.remove(_hooks._finder)
        undo()
        self.assertEqual(sys.meta_path, self.finders)


class ConnectSignals(unittest.TestCase):
    def test_a_signal_that_does_not_disconnect_does_not_hold_the_others(self) -> None:
        good, bad = mock.Mock(), mock.Mock()
        bad.disconnect.side_effect = ValueError("already gone")

        def receiver(**kwargs: Any) -> None:
            pass

        undo = _hooks.connect_signals((bad, receiver), (good, receiver))
        good.connect.assert_called_once_with(receiver, weak=False)
        undo()
        good.disconnect.assert_called_once_with(receiver)


if __name__ == "__main__":
    unittest.main()
