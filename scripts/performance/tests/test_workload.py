"""Tests for the deterministic synthetic terminal workload."""

from __future__ import annotations

import importlib.util
import io
import os
from pathlib import Path
import re
import subprocess
import sys
import unittest
from unittest import mock


ROOT = Path(__file__).resolve().parents[3]
SCRIPT = ROOT / "scripts/performance/terminal-workload.py"
ANSI = re.compile(rb"\x1b\[[0-9;]*m")


def load_workload():
    spec = importlib.util.spec_from_file_location("terminal_workload", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


class TerminalWorkloadTests(unittest.TestCase):
    def setUp(self):
        self.workload = load_workload()

    def stream(self, *arguments, clock=None, sleep=None):
        output = io.BytesIO()
        sleeps: list[float] = []
        parsed = self.workload.parse_args([str(argument) for argument in arguments])
        self.workload.stream(
            parsed,
            write=output.write,
            flush=output.flush,
            clock=clock or (lambda: 0.0),
            sleep=sleeps.append if sleep is None else sleep,
        )
        return output.getvalue(), sleeps

    def test_emits_exactly_the_configured_records_deterministically(self):
        first, _ = self.stream("--lines-per-second", 5, "--seconds", 3, "--columns", 40)
        second, _ = self.stream("--lines-per-second", 5, "--seconds", 3, "--columns", 40)
        self.assertEqual(first, second)
        lines = first.splitlines()
        self.assertEqual(len(lines), 15)
        self.assertTrue(lines[-1].endswith(b"MH-P1-MARKER 15"))
        for line in lines:
            visible = ANSI.sub(b"", line)
            self.assertLessEqual(len(visible), 39)
            self.assertGreater(len(visible), 0)
            self.assertNotIn(b"\x00", visible)

    def test_records_are_plain_synthetic_ascii_without_provider_content(self):
        output, _ = self.stream("--lines-per-second", 20, "--seconds", 1, "--columns", 80)
        lowered = output.lower()
        for forbidden in (b"claude", b"codex", b"opencode", b"/users/", b"api_key", b"token="):
            self.assertNotIn(forbidden, lowered)
        self.assertTrue(all(byte < 128 for byte in output))

    def test_records_are_paced_and_each_record_is_written_once(self):
        output = io.BytesIO()
        sleeps: list[float] = []
        state = {"now": 0.0}

        def clock():
            return state["now"]

        def sleep(delay):
            sleeps.append(delay)
            state["now"] += delay

        parsed = self.workload.parse_args(
            ["--lines-per-second", "10", "--seconds", "2", "--columns", "40"]
        )
        self.workload.stream(
            parsed, write=output.write, flush=output.flush, clock=clock, sleep=sleep
        )
        self.assertEqual(len(output.getvalue().splitlines()), 20)
        self.assertEqual(len(sleeps), 19)
        expected = 1 / 10
        for delay in sleeps:
            self.assertAlmostEqual(delay, expected, places=6)

    def test_rejects_unbounded_or_out_of_range_arguments(self):
        invalid = [
            ["--lines-per-second", 0, "--seconds", 1, "--columns", 40],
            ["--lines-per-second", 1, "--seconds", 0, "--columns", 40],
            ["--lines-per-second", 1, "--seconds", 1, "--columns", 1],
            ["--lines-per-second", 1, "--seconds", 1, "--columns", 513],
            ["--lines-per-second", 100000, "--seconds", 3600, "--columns", 40],
            ["--lines-per-second", 1, "--seconds", 1],
        ]
        for arguments in invalid:
            with self.subTest(arguments=arguments):
                with self.assertRaises(SystemExit) as failure:
                    self.workload.parse_args([str(argument) for argument in arguments])
                self.assertEqual(failure.exception.code, 2)

    def test_never_starts_a_subprocess_or_provider(self):
        with mock.patch.object(subprocess, "Popen") as popen, \
                mock.patch.object(os, "fork") as fork, \
                mock.patch.object(os, "posix_spawn") as posix_spawn, \
                mock.patch.object(os, "execv") as execv:
            output, _ = self.stream("--lines-per-second", 5, "--seconds", 1, "--columns", 40)
        self.assertEqual(len(output.splitlines()), 5)
        self.assertFalse(popen.called)
        self.assertFalse(fork.called)
        self.assertFalse(posix_spawn.called)
        self.assertFalse(execv.called)


if __name__ == "__main__":
    unittest.main()
