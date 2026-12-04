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
