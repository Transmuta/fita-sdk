"""The process numbers where the system does not provide them: they are left out, without an error."""

from __future__ import annotations

import os
import unittest
from typing import Any
from unittest import mock

from fita import _runtime


class WhatTheSystemDoesNotSay(unittest.TestCase):
    def test_without_the_memory_the_others_still_go(self) -> None:
        seen: dict[str, Any] = {}
        runtime = _runtime.Runtime()
        with mock.patch.object(_runtime, "_read", side_effect=OSError("no /proc")):
            self.assertIsNone(_runtime.memory())
            runtime.read(lambda name, value, *rest: seen.setdefault(name, value))
        self.assertNotIn("process.memory.usage", seen)
        self.assertIn("process.thread.count", seen)
        self.assertTrue(0 <= seen["process.cpu.utilization"] <= 1)

    def test_without_the_affinity_the_cores_of_the_machine(self) -> None:
        with (
            mock.patch.object(os, "sched_getaffinity", side_effect=OSError, create=True),
            mock.patch.object(os, "cpu_count", return_value=6),
        ):
            self.assertEqual(_runtime._affinity(), 6)
        with (
            mock.patch.object(os, "sched_getaffinity", side_effect=OSError, create=True),
            mock.patch.object(os, "cpu_count", return_value=None),
        ):
            self.assertEqual(_runtime._affinity(), 1)

    def test_a_clock_that_did_not_move_gives_no_cpu(self) -> None:
        seen: list[str] = []
        with mock.patch.object(_runtime.time, "monotonic", return_value=1.0):
            runtime = _runtime.Runtime()
            runtime.read(lambda name, *rest: seen.append(name))
        self.assertNotIn("process.cpu.utilization", seen)


if __name__ == "__main__":
    unittest.main()
