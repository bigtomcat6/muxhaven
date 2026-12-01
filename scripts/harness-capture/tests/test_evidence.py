"""Evidence transports use synthetic pipe/PTY peers, never installed programs."""
import base64
import io
import json
import os
import pty
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import unittest
from typing import BinaryIO
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import capture


class EvidenceTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="evidence 'é ")
        self.addCleanup(self.temp.cleanup)
        self.parent = Path(self.temp.name).resolve()
        self.home = self.parent / "fake HOME"
        self.home.mkdir()
        self.env = {"HOME": str(self.home), "PATH": "/synthetic-only"}

    def test_approval_launch_adds_notifications_without_changing_normal_notify(self):
        normal = capture.create_capture(self.parent, [], "codex")
        approval = capture.create_capture(self.parent, [], "codex")
        old = capture.prepare("codex", normal, self.home)
        new = capture.prepare("codex", approval, self.home, mode="approvals")
        self.assertEqual(new[-2:], ["-c", "tui.notifications=true"])
        self.assertNotIn("tui.notifications=true", old)
        self.assertEqual(json.loads((normal / "notify-chain.json").read_text()),
                         json.loads((approval / "notify-chain.json").read_text()))

    def test_user_help_flow_uses_only_help_and_final_configuration_comparison(self):
        calls = []
        def record(argv, **kwargs):
            calls.append((argv, kwargs))
            return 0
        result = capture.run("claude", mode="help", home=self.home, parent=self.parent,
                             environ=self.env, output=io.StringIO(), evidence_runner=record,
                             runner=lambda *a, **k: subprocess.CompletedProcess(a[0], 0))
        self.assertEqual(result, 0)
        self.assertEqual([item[0] for item in calls], [["claude", "--help"]])
        root = next(self.parent.glob("muxhaven-claude-*"))
        self.assertEqual(json.loads((root / "checksums.json").read_text())["status"],
                         {".claude/settings.json": "missing", ".codex/config.toml": "missing"})
        self.assertFalse((root / "launch-settings.json").exists())

    def root(self):
        root = capture.create_capture(self.parent, [])
        (root / "raw").mkdir(mode=0o700)
        (root / "work").mkdir(mode=0o700)
        return root

    def test_help_transport_caps_output_and_reaps_owned_process(self):
        import evidence_io
        root = self.root()
        calls, owned = [], []
        def spawn(argv, **kwargs):
            calls.append((argv, kwargs))
            process = PipeProcess(b"synthetic help" * 4)
            owned.append(process)
            return process
        self.assertNotEqual(evidence_io.capture_help(["codex", "--help"], root=root, env=self.env,
                                                    spawn=spawn, byte_limit=8), 0)
        self.assertEqual((root / "raw/help.bin").read_bytes(), b"syntheti")
        self.assertEqual((root / "raw/help.bin").stat().st_size, 8)
        report = json.loads((root / "help.json").read_text())
        self.assertEqual(report["reason"], "byte limit")
        self.assertTrue(owned[0].terminated and owned[0].stdout.closed)
        self.assertEqual(calls[0][0], ["codex", "--help"])
        self.assertEqual(calls[0][1]["env"], self.env)
        self.assertEqual(calls[0][1]["stdin"], subprocess.DEVNULL)
        self.assertEqual(stat.S_IMODE((root / "raw/help.bin").stat().st_mode), 0o600)

    def test_help_deadline_interrupt_and_failed_reap_close_owned_pipes(self):
        import evidence_io
        for interrupt, stuck in ((False, False), (True, False), (False, True)):
            with self.subTest(interrupt=interrupt, stuck=stuck):
                root = self.root()
                process = PipeProcess(b"", keep_open=True, stuck=stuck)
                context = (mock.patch.object(evidence_io.selectors.DefaultSelector, "select",
                                             side_effect=KeyboardInterrupt) if interrupt else
                           mock.patch.object(evidence_io.time, "monotonic", side_effect=[0, 1]))
                with context:
                    result = evidence_io.capture_help(["opencode", "--help"], root=root, env=self.env,
                                                       spawn=lambda *a, **k: process, duration=0.01)
                self.assertNotEqual(result, 0)
                assert process.stdout is not None
                self.assertTrue(process.terminated and process.stdout.closed)
                self.assertEqual(process.killed, stuck)
                report = json.loads((root / "help.json").read_text())
                self.assertIn(report["reason"], ("interrupted", "time limit"))
                self.assertEqual(report["cleanup_failed"], stuck)
                process.close_writer()

    def test_osc9_split_terminators_overflow_and_file_limit(self):
        import evidence_io
        root = self.root()
        with capture.open_private(root / "raw/osc9.jsonl") as file:
            parser = evidence_io.OSC9(file, sequence_limit=32, file_limit=1024)
            for chunk in (b"ordinary\x1b]77;ignored\a\x1b]", b"9;synthetic\a\x1b]9;two\x1b", b"\\",
                          b"\x1b]9;" + b"x" * 40 + b"\a", b"\x1b]9;three\a"):
                parser.feed(chunk)
            self.assertEqual(parser.oversized, 1)
            self.assertEqual(parser.count, 3)
        frames = [json.loads(line) for line in (root / "raw/osc9.jsonl").read_bytes().splitlines()]
        self.assertEqual([base64.b64decode(frame["sequence_base64"]) for frame in frames],
                         [b"\x1b]9;synthetic\a", b"\x1b]9;two\x1b\\", b"\x1b]9;three\a"])
        with capture.open_private(root / "raw/limited.jsonl") as file:
            parser = evidence_io.OSC9(file, file_limit=1)
            parser.feed(b"\x1b]9;synthetic\a" * 100)
            self.assertEqual(parser.count, 0)
            self.assertTrue(parser.limited)
        self.assertEqual((root / "raw/limited.jsonl").stat().st_size, 0)

    def test_approval_pty_collects_osc9_and_closes_owned_handles_on_eof_and_limit(self):
        import evidence_io
        for limit in (4096, 8):
            with self.subTest(limit=limit):
                root = self.root()
                peer, keyboard = pty.openpty()
                read, display = os.pipe()
                self.addCleanup(os.close, peer)
                self.addCleanup(os.close, keyboard)
                self.addCleanup(os.close, read)
                self.addCleanup(os.close, display)
                original = os.get_blocking(keyboard), os.get_blocking(display)
                handles, child_slave = [], []
                def spawn(argv, **kwargs):
                    self.assertEqual(argv[-2:], ["-c", "tui.notifications=true"])
                    self.assertEqual(kwargs["env"], self.env)
                    os.write(kwargs["stdout"], b"\x1b]9;synthetic\a")
                    child_slave.append(os.dup(kwargs["stdout"]))
                    handles.extend([kwargs["stdin"], kwargs["stdout"]])
                    process = PipeProcess(b"")
                    assert process.stdout is not None
                    process.stdout.close()
                    process.stdout = None
                    return process
                read_bytes = os.read
                def consume(fd, size):
                    data = read_bytes(fd, size)
                    if child_slave:
                        os.close(child_slave.pop())
                    return data
                with mock.patch.object(evidence_io.os, "read", side_effect=consume):
                    result = evidence_io.capture_approvals(["codex", "-c", "tui.notifications=true"],
                                root=root, env=self.env, spawn=spawn, input_fd=keyboard,
                                output_fd=display, byte_limit=limit, duration=0.1)
                report = json.loads((root / "pty.json").read_text())
                self.assertEqual(report["reason"], "EOF" if limit == 4096 else "byte limit")
                self.assertLessEqual((root / "raw/pty.bin").stat().st_size, limit)
                self.assertEqual(report["osc9_count"], 1 if limit == 4096 else 0)
                self.assertEqual(result, 0 if limit == 4096 else 1)
                self.assertEqual((os.get_blocking(keyboard), os.get_blocking(display)), original)
                for fd in set(handles):
                    with self.assertRaises(OSError):
                        os.fstat(fd)

    def test_approval_deadline_disconnect_interrupt_restore_terminal_and_reap(self):
        import evidence_io
        import termios
        for reason in ("time limit", "input disconnected", "interrupted", "cleanup failure"):
            with self.subTest(reason=reason):
                root = self.root()
                peer, keyboard = pty.openpty()
                read, display = os.pipe()
                for fd in (peer, keyboard, read, display):
                    self.addCleanup(os.close, fd)
                original = termios.tcgetattr(keyboard)
                process = PipeProcess(b"", stuck=reason == "cleanup failure")
                assert process.stdout is not None
                process.stdout.close()
                process.stdout = None
                child_slave = []
                def spawn(*args, **kwargs):
                    child_slave.append(os.dup(kwargs["stdout"]))
                    return process
                with mock.patch.object(evidence_io.select, "select") as ready:
                    if reason == "interrupted":
                        ready.side_effect = KeyboardInterrupt
                    elif reason == "input disconnected":
                        ready.return_value = ([keyboard], [], [])
                    else:
                        ready.return_value = ([], [], [])
                    read_bytes = os.read
                    with mock.patch.object(evidence_io.os, "read", side_effect=lambda fd, n:
                                           b"" if fd == keyboard else read_bytes(fd, n)):
                        result = evidence_io.capture_approvals(["codex"], root=root, env=self.env,
                            spawn=spawn, input_fd=keyboard, output_fd=display, duration=0.005)
                os.close(child_slave.pop())
                self.assertEqual(result, 1)
                restored = termios.tcgetattr(keyboard)
                # Darwin sets the transient PENDIN flag when cooked mode is restored.
                restored[3] &= ~termios.PENDIN
                original[3] &= ~termios.PENDIN
                self.assertEqual(restored, original)
                self.assertTrue(os.get_blocking(keyboard) and os.get_blocking(display))
                self.assertTrue(process.terminated)
                self.assertEqual(process.killed, reason == "cleanup failure")
                report = json.loads((root / "pty.json").read_text())
                self.assertEqual(report["reason"], "time limit" if reason == "cleanup failure" else reason)
                self.assertEqual(report["cleanup_failed"], reason == "cleanup failure")

    def test_terminal_restore_failure_is_reported_without_skipping_flag_cleanup(self):
        import evidence_io
        import termios
        root = self.root()
        peer, keyboard = pty.openpty()
        read, display = os.pipe()
        for fd in (peer, keyboard, read, display):
            self.addCleanup(os.close, fd)
        set_attributes = termios.tcsetattr
        def restore_failed(fd, when, attrs):
            if when == termios.TCSANOW:
                raise termios.error("synthetic restore failure")
            return set_attributes(fd, when, attrs)
        with mock.patch.object(evidence_io.termios, "tcsetattr", side_effect=restore_failed):
            result = evidence_io.capture_approvals(["codex"], root=root, env=self.env,
                         spawn=mock.Mock(side_effect=OSError("synthetic failed launch")),
                         input_fd=keyboard, output_fd=display)
        self.assertEqual(result, 1)
        self.assertTrue(os.get_blocking(keyboard) and os.get_blocking(display))
        self.assertTrue(json.loads((root / "pty.json").read_text())["cleanup_failed"])

    def test_shared_terminal_file_description_restores_original_blocking_flags(self):
        import evidence_io
        root = self.root()
        peer, keyboard = pty.openpty()
        display = os.dup(keyboard)
        for fd in (peer, keyboard, display):
            self.addCleanup(os.close, fd)
        result = evidence_io.capture_approvals(["codex"], root=root, env=self.env,
                     spawn=mock.Mock(side_effect=OSError("synthetic failed launch")),
                     input_fd=keyboard, output_fd=display)
        self.assertEqual(result, 1)
        self.assertTrue(os.get_blocking(keyboard) and os.get_blocking(display))

    def test_approval_pty_forwards_keyboard_and_display_without_logging_keyboard(self):
        import evidence_io
        import tty
        root = self.root()
        peer, keyboard = pty.openpty()
        read, display = os.pipe()
        for fd in (peer, keyboard, read, display):
            self.addCleanup(os.close, fd)
        child_slave, received = [], []
        read_bytes, write_bytes = os.read, os.write
        def spawn(*args, **kwargs):
            child_slave.append(os.dup(kwargs["stdout"]))
            tty.setraw(child_slave[0])
            write_bytes(peer, b"synthetic keyboard")
            process = PipeProcess(b"")
            assert process.stdout is not None
            process.stdout.close()
            process.stdout = None
            return process
        def forward(fd, data):
            count = write_bytes(fd, data)
            if fd != display and child_slave:
                received.append(read_bytes(child_slave[0], 1024))
                write_bytes(child_slave[0], b"synthetic display")
            return count
        def consume(fd, size):
            data = read_bytes(fd, size)
            if fd != keyboard and child_slave:
                os.close(child_slave.pop())
            return data
        with mock.patch.object(evidence_io.os, "write", side_effect=forward), \
                mock.patch.object(evidence_io.os, "read", side_effect=consume):
            result = evidence_io.capture_approvals(["codex"], root=root, env=self.env,
                         spawn=spawn, input_fd=keyboard, output_fd=display, duration=0.1)
        self.assertEqual(result, 0)
        self.assertEqual(received, [b"synthetic keyboard"])
        self.assertEqual(read_bytes(read, 1024), b"synthetic display")
        self.assertEqual((root / "raw/pty.bin").read_bytes(), b"synthetic display")

    def test_evidence_modes_reject_custom_configuration_and_compare_after_cancel(self):
        for mode in ("help", "approvals"):
            calls = []
            result = capture.run("codex", mode=mode, home=self.home, parent=self.parent,
                         environ={**self.env, "OPENCODE_CONFIG_CONTENT": "synthetic"}, output=io.StringIO(),
                         evidence_runner=lambda *a, **k: calls.append(a))
            self.assertEqual(result, 1)
            self.assertEqual(calls, [])
        path = self.home / ".codex"
        path.mkdir()
        config = path / "config.toml"
        config.write_text("notify=[]")
        original_env = dict(self.env)
        def interrupted(argv, **kwargs):
            self.assertEqual(argv[-2:], ["-c", "tui.notifications=true"])
            kwargs["env"]["HOME"] = "synthetic child-only change"
            config.write_text("notify=[]\n# synthetic change")
            raise KeyboardInterrupt
        output = io.StringIO()
        result = capture.run("codex", mode="approvals", home=self.home, parent=self.parent,
                             environ=self.env, output=output, evidence_runner=interrupted)
        self.assertEqual(result, 130)
        self.assertEqual(self.env, original_env)
        self.assertIn("changed", output.getvalue())


class PipeProcess:
    def __init__(self, data, keep_open=False, stuck=False):
        read, self.write = os.pipe()
        if data:
            os.write(self.write, data)
        self.stdout: BinaryIO | None = os.fdopen(read, "rb", buffering=0)
        self.terminated = self.killed = False
        self.stuck = stuck
        if not keep_open:
            self.close_writer()

    def close_writer(self):
        if self.write is not None:
            os.close(self.write)
            self.write = None

    def poll(self):
        return None

    def terminate(self):
        self.terminated = True

    def kill(self):
        self.killed = True

    def wait(self, timeout=None):
        if self.stuck:
            raise subprocess.TimeoutExpired("synthetic", 1 if timeout is None else timeout)
        return 0


if __name__ == "__main__":
    unittest.main()
