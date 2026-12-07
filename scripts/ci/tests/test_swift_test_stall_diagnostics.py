"""Local fake-process checks for the macOS Swift-test stall diagnostics wrapper."""
import contextlib
import importlib.util
import io
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock


ROOT = Path(__file__).resolve().parents[3]
SCRIPT = ROOT / "scripts/ci/swift_test_stall_diagnostics.py"


def load_module():
    if not SCRIPT.is_file():
        raise AssertionError("Swift test stall diagnostics helper is not implemented")
    spec = importlib.util.spec_from_file_location("swift_test_stall_diagnostics", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class SwiftTestStallDiagnosticsTests(unittest.TestCase):
    def setUp(self):
        self.module = load_module()

    def run_wrapper(self, argv, stall_seconds=10.0):
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            code = self.module.main(argv, stall_seconds=stall_seconds)
        return code, output.getvalue()

    def test_streams_output_and_preserves_success(self):
        code, output = self.run_wrapper(
            ["/bin/sh", "-c", "printf 'alpha\\n'; sleep 0.1; printf 'omega\\n'"])
        self.assertEqual(code, 0)
        self.assertEqual(output, "alpha\nomega\n")

    def test_preserves_nonzero_exit_code(self):
        code, output = self.run_wrapper(
            ["/bin/sh", "-c", "printf 'partial\\n'; exit 23"])
        self.assertEqual(code, 23)
        self.assertEqual(output, "partial\n")

    def test_child_forces_unbuffered_foundation_output(self):
        code, output = self.run_wrapper(
            ["/bin/sh", "-c", 'printf "%s" "$NSUnbufferedIO"'])
        self.assertEqual(code, 0)
        self.assertEqual(output, "YES")

    def test_child_overrides_inherited_buffered_output_setting(self):
        with mock.patch.dict(os.environ, {"NSUnbufferedIO": "NO"}):
            code, output = self.run_wrapper(
                ["/bin/sh", "-c", 'printf "%s" "$NSUnbufferedIO"'])
        self.assertEqual(code, 0)
        self.assertEqual(output, "YES")

    def test_diagnostic_points_at_last_unfinished_test_on_every_repeat(self):
        with mock.patch.object(self.module, "_sample", return_value=[]):
            code, output = self.run_wrapper(
                ["/bin/sh", "-c",
                 "printf '◇ Test first() started.\\n"
                 "✔ Test first() passed after 0.001 seconds.\\n"
                 "◇ Test stalled() started.\\n'; sleep 2.0"],
                stall_seconds=0.3)
        self.assertEqual(code, 0)
        self.assertIn("◇ Test first() started.\n", output)
        self.assertIn("✔ Test first() passed after 0.001 seconds.\n", output)
        pointer = "last unfinished Test started event: ◇ Test stalled() started."
        self.assertGreaterEqual(output.count(pointer), 2, output)
        self.assertIn("lead, not proof", output)
        self.assertNotIn("last line above", output)
        self.assertNotIn("last unfinished Test started event: ◇ Test first()",
                         output)

    def test_completed_test_and_run_event_are_not_reported_as_unfinished(self):
        with mock.patch.object(self.module, "_sample", return_value=[]):
            code, output = self.run_wrapper(
                ["/bin/sh", "-c",
                 "printf '◇ Test run started.\\n"
                 "◇ Test finished() started.\\n"
                 "✔ Test finished() passed after 0.001 seconds.\\n'; "
                 "sleep 1.0"],
                stall_seconds=0.3)
        self.assertEqual(code, 0)
        self.assertIn("✔ Test finished() passed after 0.001 seconds.\n", output)
        self.assertIn("no child output for", output)
        self.assertNotIn("last unfinished Test started event:", output)

    def test_tracks_test_events_split_across_output_chunks(self):
        progress = self.module._TestProgress()
        progress.feed("◇ Test run started.\n◇ Test fir".encode())
        progress.feed("st() started.\n✔ Test fir".encode())
        progress.feed("st() passed after 0.001 seconds.\n".encode())
        self.assertIsNone(progress.last_unfinished())
        progress.feed("◇ Test stalled() star".encode())
        progress.feed("ted.\n".encode())
        self.assertEqual(progress.last_unfinished(),
                         "◇ Test stalled() started.")
        progress.feed("✘ Test stalled() recorded an issue at Foo.swift:1:1: "
                     "boom\n".encode())
        self.assertEqual(progress.last_unfinished(),
                         "◇ Test stalled() started.")
        progress.feed("✘ Test stalled() failed after 0.001 seconds with 1 "
                     "issue.\n".encode())
        self.assertIsNone(progress.last_unfinished())

    def test_parameterized_test_case_events_end_with_summary_pass(self):
        progress = self.module._TestProgress()
        progress.feed(
            "◇ Test referenceOnlyLaunchesWithOpenCode(kind:) started.\n"
            "◇ Test case passing 1 argument kind → .shell to "
            "referenceOnlyLaunchesWithOpenCode(kind:) started.\n"
            "◇ Test case passing 1 argument kind → .opencode to "
            "referenceOnlyLaunchesWithOpenCode(kind:) started.\n"
            "◇ Test case passing 1 argument kind → .claudeCode to "
            "referenceOnlyLaunchesWithOpenCode(kind:) started.\n"
            "◇ Test case passing 1 argument kind → .codexCLI to "
            "referenceOnlyLaunchesWithOpenCode(kind:) started.\n".encode())
        self.assertEqual(
            progress.last_unfinished(),
            "◇ Test referenceOnlyLaunchesWithOpenCode(kind:) started.")
        progress.feed(
            "✔ Test referenceOnlyLaunchesWithOpenCode(kind:) with 4 test cases "
            "passed after 0.001 se".encode())
        progress.feed("conds.\n".encode())
        self.assertIsNone(progress.last_unfinished())

    def test_parameterized_test_failure_stays_open_until_terminal_summary(self):
        progress = self.module._TestProgress()
        progress.feed(
            "◇ Test referenceOnlyLaunchesWithOpenCode(kind:) started.\n"
            "◇ Test case passing 1 argument kind → .shell to "
            "referenceOnlyLaunchesWithOpenCode(kind:) started.\n".encode())
        progress.feed(
            "✘ Test referenceOnlyLaunchesWithOpenCode(kind:) recorded an issue "
            "with 1 argument kind → .shell at "
            "OpenCodeConfigurationReferenceTests.swift:37:9: Expectation "
            "failed: ...\n".encode())
        self.assertEqual(
            progress.last_unfinished(),
            "◇ Test referenceOnlyLaunchesWithOpenCode(kind:) started.")
        progress.feed(
            "✘ Test referenceOnlyLaunchesWithOpenCode(kind:) with 4 test cases "
            "failed after 0.001 seconds with 1 issue.\n".encode())
        self.assertIsNone(progress.last_unfinished())

    def test_single_case_parameterized_summary_is_terminal(self):
        progress = self.module._TestProgress()
        progress.feed("◇ Test singleCase(value:) started.\n".encode())
        progress.feed(
            "✔ Test singleCase(value:) with 1 test case passed after 0.001 "
            "seconds.\n".encode())
        self.assertIsNone(progress.last_unfinished())

    def test_exited_command_returns_while_descendant_keeps_writing(self):
        # A live descendant inherits stdout, so continuous output keeps
        # select() ready. Exit detection must not wait for the pipe to go idle.
        child = (
            "import os, time\n"
            "os.write(1, b'before\\n')\n"
            "if os.fork() == 0:\n"
            "    try:\n"
            "        while True:\n"
            "            os.write(1, b'descendant\\n')\n"
            "            time.sleep(0.01)\n"
            "    except OSError:\n"
            "        pass\n"
            "    os._exit(0)\n"
            "os._exit(23)\n")
        started = time.monotonic()
        completed = subprocess.run(
            [sys.executable, str(SCRIPT), "--", sys.executable, "-c", child],
            capture_output=True, timeout=8)
        elapsed = time.monotonic() - started
        self.assertEqual(
            completed.returncode, 23, completed.stderr.decode("utf-8", "replace"))
        self.assertIn(b"before\n", completed.stdout)
        self.assertLess(elapsed, 8)

    def test_quiet_owned_child_emits_bounded_stacks_without_changing_result(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            helper = root / "swiftpm-testing-helper"
            unowned = root / "unowned-process-marker"
            shutil.copy("/bin/sleep", helper)
            shutil.copy("/bin/sleep", unowned)
            outsider = subprocess.Popen([str(unowned), "30"])
            try:
                code, output = self.run_wrapper(
                    ["/bin/sh", "-c",
                     f"printf 'before\\n'; '{helper}' 5 & sleep 2; printf 'after\\n'; wait"],
                    stall_seconds=1.0)
            finally:
                outsider.terminate()
                outsider.wait(timeout=5)
        self.assertEqual(code, 0)
        self.assertIn("before\n", output)
        self.assertIn("after\n", output)
        self.assertIn("[swift-test-diagnostics]", output)
        self.assertIn("no child output for", output)
        self.assertIn("swiftpm-testing-helper", output)
        self.assertIn("Call graph:", output)
        self.assertNotIn("unowned-process-marker", output)
        self.assertNotIn("HOME=", output)
        self.assertNotIn("PATH=", output)
        self.assertLess(len(output.splitlines()), 600)
