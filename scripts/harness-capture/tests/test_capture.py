"""Synthetic, non-interactive tests. No installed harness is ever invoked."""
import base64
import concurrent.futures
import hashlib
import io
import json
import os
from pathlib import Path
import shlex
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

KIT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(KIT))


class CaptureTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="capture tests 'é 🐚 ")
        self.addCleanup(self.temp.cleanup)
        self.parent = Path(self.temp.name).resolve()
        self.home = self.parent / "fake HOME 'é"
        self.home.mkdir()

    def kit(self):
        self.assertTrue((KIT / "capture.py").is_file(), "capture kit is not implemented")
        import capture
        return capture

    def root(self):
        return self.kit().create_capture(self.parent, [KIT.parents[1]])

    def config(self, relative, data):
        path = self.home / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
        return path

    def test_fresh_private_directory_and_files(self):
        kit = self.kit()
        first, second = self.root(), self.root()
        self.assertNotEqual(first, second)
        self.assertEqual(stat.S_IMODE(first.stat().st_mode), 0o700)
        kit.prepare("claude", first, self.home)
        for path in first.rglob("*"):
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o700 if path.is_dir() else 0o600)

    def test_copied_hook_never_creates_nonprivate_bytecode(self):
        root = self.root()
        self.kit().prepare("claude", root, self.home)
        # Deliberately do not inherit the test command's bytecode suppression.
        env = dict(os.environ)
        env.pop("PYTHONDONTWRITEBYTECODE", None)
        result = subprocess.run([sys.executable, str(root / "collector.py"), "--event", "Stop"],
                                input=b"synthetic", env=env, capture_output=True, timeout=5)
        self.assertEqual(result.returncode, 0)
        self.assertFalse(list(root.rglob("__pycache__")))

    def test_reject_repository_parent_symlink_and_nested_git_directory(self):
        kit = self.kit()
        with self.assertRaises(ValueError):
            kit.create_capture(self.parent, [self.parent])
        link = self.parent / "link"
        link.symlink_to(self.parent, target_is_directory=True)
        with self.assertRaises((ValueError, OSError)):
            kit.create_capture(link, [])
        (self.parent / ".git").mkdir()
        with self.assertRaises(ValueError):
            kit.create_capture(self.parent, [])

    def test_checksums_missing_unchanged_changed_and_no_contents(self):
        kit = self.kit()
        secret = b"synthetic SECRET not for output"
        path = self.config(".claude/settings.json", secret)
        before = kit.snapshot(self.home)
        self.assertEqual(before[".claude/settings.json"],
                         {"size": len(secret), "sha256": hashlib.sha256(secret).hexdigest()})
        report = kit.compare(before, kit.snapshot(self.home))
        self.assertEqual(report, {".claude/settings.json": "unchanged", ".codex/config.toml": "missing"})
        path.write_bytes(b"changed")
        self.assertEqual(kit.compare(before, kit.snapshot(self.home))[".claude/settings.json"], "changed")
        path.unlink()
        self.assertEqual(kit.compare(before, kit.snapshot(self.home))[".claude/settings.json"], "changed")
        self.assertNotIn(secret.decode(), json.dumps(before))

    def test_global_symlink_and_nonregular_config_rejected_without_read(self):
        kit = self.kit()
        target = self.config("target", b"secret")
        (self.home / ".claude").mkdir()
        (self.home / ".claude/settings.json").symlink_to(target)
        with self.assertRaises((ValueError, OSError)):
            kit.snapshot(self.home)
        (self.home / ".claude/settings.json").unlink()
        os.mkfifo(self.home / ".claude/settings.json")
        with self.assertRaises((ValueError, OSError)):
            kit.snapshot(self.home)

    def test_claude_hooks_and_markers_use_quoted_argv(self):
        kit = self.kit()
        root = self.root()
        argv = kit.prepare("claude", root, self.home)
        self.assertEqual(argv[:2], ["claude", "--settings"])
        settings = json.loads(Path(argv[2]).read_text())
        required = {"SessionStart", "SessionEnd", "UserPromptSubmit", "PreToolUse", "PostToolUse",
                    "PostToolUseFailure", "PermissionRequest", "Notification", "Stop", "SubagentStop",
                    "SubagentStart", "PreCompact"}
        self.assertTrue(required <= set(settings["hooks"]))
        project = json.loads((root / "work/.claude/settings.json").read_text())
        self.assertEqual(set(project["hooks"]), {"UserPromptSubmit", "Stop"})
        for source in (settings, project):
            for event, groups in source["hooks"].items():
                command = groups[0]["hooks"][0]["command"]
                parsed = shlex.split(command)
                self.assertEqual(parsed[0], sys.executable)
                self.assertEqual(Path(parsed[1]), root / "collector.py")
                self.assertEqual(parsed[-1], event if source is settings else "project-" + event)

    def test_codex_quoted_toml_trust_and_preserved_notify(self):
        kit = self.kit()
        self.config(".codex/config.toml", b'notify = ["/synthetic path/notify", "a\\\"b", "e\\u00e9"]\n')
        root = self.root()
        argv = kit.prepare("codex", root, self.home)
        import tomllib
        trust = tomllib.loads(argv[2])
        self.assertEqual(trust, {"projects": {str(root / "work"): {"trust_level": "trusted"}}})
        notify = tomllib.loads(argv[4])["notify"]
        self.assertEqual(notify[:2], [sys.executable, str(root / "collector.py")])
        self.assertEqual(json.loads((root / "notify-chain.json").read_text()),
                         ["/synthetic path/notify", 'a"b', "eé"])

    def test_codex_missing_empty_nested_and_invalid_notify(self):
        kit = self.kit()
        self.assertEqual(kit.read_notify(self.home), [])
        for fixture in (b"notify=[]", b"[profile]\nnotify=['ignored']"):
            self.config(".codex/config.toml", fixture)
            self.assertEqual(kit.read_notify(self.home), [])
        for fixture in (b"notify='shell string'", b"notify=[1]", b"notify=['']", b'notify=["x\\u0000"]', b"not toml!"):
            self.config(".codex/config.toml", fixture)
            with self.assertRaises((ValueError, OSError)):
                kit.read_notify(self.home)

    def hook(self, root, event, data, args=()):
        # Only our Python collector subprocess, never a fake/real harness.
        return subprocess.run([sys.executable, str(root / "collector.py"), "--event", event, "--", *args],
                              input=data, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=5)

    def test_concurrent_hook_records_are_framed_and_private(self):
        root = self.root()
        self.kit().prepare("claude", root, self.home)
        payloads = [f"synthetic {n}\n\x00".encode() for n in range(24)]
        with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
            results = list(pool.map(lambda data: self.hook(root, "Stop", data, ["arg 'é"]), payloads))
        self.assertTrue(all(result.returncode == 0 for result in results),
                        [(result.returncode, result.stderr) for result in results if result.returncode])
        path = root / "raw/Stop.jsonl"
        records = [json.loads(line) for line in path.read_bytes().splitlines()]
        self.assertCountEqual([base64.b64decode(record["stdin_base64"]) for record in records], payloads)
        self.assertTrue(all(record["argv"] == ["arg 'é"] for record in records))
        self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)

    def test_hook_rejects_symlinks_hardlinks_and_event_traversal(self):
        root = self.root()
        self.kit().prepare("claude", root, self.home)
        target = self.parent / "untouched"
        target.write_bytes(b"safe")
        path = root / "raw/Stop.jsonl"
        path.symlink_to(target)
        self.assertNotEqual(self.hook(root, "Stop", b"bad").returncode, 0)
        path.unlink()
        os.link(target, path)
        self.assertNotEqual(self.hook(root, "Stop", b"bad").returncode, 0)
        self.assertNotEqual(self.hook(root, "../escape", b"bad").returncode, 0)
        self.assertEqual(target.read_bytes(), b"safe")

    def test_notify_records_before_chaining_same_opaque_arguments(self):
        kit = self.kit()
        self.assertTrue((KIT / "collector.py").is_file())
        import collector
        root = self.root()
        kit.prepare("codex", root, self.home)
        kit.write_json(root / "notify-chain.json", ["/no execution/notify", "fixed"], replace=True)
        calls = []
        def record(argv, **kwargs):
            self.assertTrue((root / "raw/CodexNotify.jsonl").exists())
            calls.append((argv, kwargs))
        collector.capture(root, "CodexNotify", ['{"opaque":"é"}'], b"stdin", False, spawn=record)
        self.assertEqual(calls[0][0], ["/no execution/notify", "fixed", '{"opaque":"é"}'])
        self.assertTrue(calls[0][1]["start_new_session"])
        self.assertEqual(calls[0][1]["stdin"], subprocess.DEVNULL)

    def test_sse_discovery_only_valid_relative_get_event_streams(self):
        kit = self.kit()
        def operation():
            return {"get": {"responses": {"200": {"content": {"text/event-stream": {}}}}}}
        doc = {"paths": {"/event": operation(), "/global/event": operation(), "/normal": {"get": {}},
                         "//evil/event": operation(), "http://evil/event": operation(),
                         "/../event": operation(), "/%2f%2fevil": operation(),
                         "/event?target=http://evil": operation(), "/event/{id}": operation()}}
        accepted, refused = kit.discover_streams(doc)
        self.assertEqual(accepted, ["/event", "/global/event"])
        self.assertEqual(len(refused), 6)

    def test_loopback_port_launch_and_curl_are_bounded_no_proxy_no_redirect(self):
        kit = self.kit()
        root = self.root()
        argv = kit.prepare("opencode", root, self.home, port=12345)
        self.assertEqual(argv, ["opencode", "--port", "12345", "--hostname", "127.0.0.1"])
        curl = kit.curl_command(12345, "/global/event")
        self.assertIn("-N", curl)
        self.assertEqual(curl[-1], "http://127.0.0.1:12345/global/event")
        self.assertNotIn("-L", curl)
        self.assertIn("--noproxy", curl)
        self.assertIn("--max-time", curl)
        with self.assertRaises(ValueError):
            kit.curl_command(12345, "//remote")
        with self.assertRaises(ValueError):
            kit.curl_command(0, "/event")

    def test_failed_launch_still_reports_checksums_and_private_path(self):
        kit = self.kit()
        self.config(".claude/settings.json", b'{"model":"synthetic"}')
        output = io.StringIO()
        calls = []
        def failed(argv, **kwargs):
            calls.append(argv)
            raise FileNotFoundError("synthetic launch failure")
        result = kit.run("claude", home=self.home, parent=self.parent, runner=failed, output=output,
                         environ={})
        self.assertNotEqual(result, 0)
        self.assertEqual(calls[0][0], "claude")
        text = output.getvalue()
        self.assertIn("unchanged", text)
        self.assertIn("missing", text)
        self.assertIn("PRIVATE", text)
        self.assertIn("Send only the directory path", text)
        root = next(self.parent.glob("muxhaven-claude-*"))
        report = json.loads((root / "checksums.json").read_text())
        self.assertEqual(report["status"][".claude/settings.json"], "unchanged")

    def test_unreadable_notify_and_config_overrides_fail_before_launch(self):
        kit = self.kit()
        calls = []
        self.config(".codex/config.toml", b"notify='unsafe'")
        for env in ({}, {"CODEX_HOME": "/elsewhere"}):
            self.assertNotEqual(kit.run("codex", home=self.home, parent=self.parent,
                                       runner=lambda *a, **k: calls.append(a), output=io.StringIO(),
                                       environ=env), 0)
        self.assertEqual(calls, [])

    def test_stream_collector_saves_doc_all_streams_caps_and_owned_cleanup(self):
        kit = self.kit()
        root = self.root()
        kit.prepare("opencode", root, self.home, port=12345)
        operation = {"get": {"responses": {"200": {"content": {"text/event-stream": {}}}}}}
        doc = json.dumps({"paths": {"/event": operation, "/global/event": operation}}).encode()
        processes, commands = [], []
        class PipeProcess:
            def __init__(self):
                read, self.write = os.pipe()
                self.stdout = os.fdopen(read, "rb", buffering=0)
                os.write(self.write, b"data: synthetic\n\n" * 8)
                self.terminated = False
            def terminate(self):
                self.terminated = True
            def wait(self, timeout=None):
                os.close(self.write)
                return 0
            def poll(self):
                return None
        def spawn(argv, **kwargs):
            commands.append(argv)
            process = PipeProcess()
            processes.append(process)
            return process
        streams = kit.Streams(root, 12345, fetch=lambda url: doc, spawn=spawn, byte_limit=16)
        streams.collect()
        self.assertEqual((root / "raw/doc.json").read_bytes(), doc)
        self.assertEqual(len(commands), 2)
        self.assertTrue(all(p.terminated and p.stdout.closed for p in processes))
        self.assertEqual([p.stat().st_size for p in sorted((root / "raw").glob("stream-*.sse"))], [16, 16])
        report = json.loads((root / "streams.json").read_text())
        self.assertEqual(report["paths"], ["/event", "/global/event"])
        self.assertTrue(all(item["reason"] == "byte limit" for item in report["streams"]))
        self.assertFalse(list(root.rglob("*.pid")))

    def test_collector_readiness_failure_and_stop_are_bounded(self):
        kit = self.kit()
        root = self.root()
        kit.prepare("opencode", root, self.home, port=12345)
        calls = []
        def unavailable(url):
            calls.append(url)
            raise OSError("synthetic not ready")
        streams = kit.Streams(root, 12345, fetch=unavailable, readiness_seconds=0.02)
        streams.collect()
        self.assertGreater(len(calls), 0)
        self.assertEqual(json.loads((root / "streams.json").read_text())["result"], "readiness timeout")
        streams = kit.Streams(root, 12345, fetch=unavailable)
        streams.stop.set()
        streams.collect()
        self.assertEqual(json.loads((root / "streams.json").read_text())["result"], "stopped")

    def test_main_finally_runs_after_changed_config_and_interrupt(self):
        kit = self.kit()
        path = self.config(".codex/config.toml", b"notify=[]")
        output = io.StringIO()
        def interrupted(*args, **kwargs):
            path.write_bytes(b"notify=[]\n# changed by fixture")
            raise KeyboardInterrupt
        self.assertNotEqual(kit.run("codex", home=self.home, parent=self.parent, runner=interrupted,
                                   output=output, environ={}), 0)
        self.assertIn("changed", output.getvalue())

    def test_bounded_stdin_does_not_read_tty(self):
        self.kit()
        import collector
        read, write = os.pipe()
        self.addCleanup(os.close, read)
        self.addCleanup(os.close, write)
        os.write(write, b"123456789")
        self.assertEqual(collector.read_stdin(read, limit=4, timeout=0.01), (b"1234", True))

    def test_doc_fetch_owns_process_caps_bytes_and_refuses_nonloopback(self):
        kit = self.kit()
        calls, owned = [], []
        class DocProcess:
            def __init__(self):
                read, write = os.pipe()
                os.write(write, b'{"paths":{}}')
                os.close(write)
                self.stdout = os.fdopen(read, "rb", buffering=0)
                self.terminated = False
            def poll(self):
                return None
            def terminate(self):
                self.terminated = True
            def wait(self, timeout=None):
                return 0
        def spawn(argv, **kwargs):
            calls.append(argv)
            process = DocProcess()
            owned.append(process)
            return process
        self.assertEqual(kit.fetch_doc("http://127.0.0.1:12345/doc", spawn=spawn), b'{"paths":{}}')
        self.assertTrue(owned[-1].stdout.closed)
        with self.assertRaises(ValueError):
            kit.fetch_doc("http://127.0.0.1:12345/doc", spawn=spawn, limit=4)
        self.assertTrue(owned[-1].terminated and owned[-1].stdout.closed)
        for url in ("http://evil/doc", "http://127.0.0.1:12345//evil", "http://127.0.0.1:0/doc"):
            with self.assertRaises(ValueError):
                kit.fetch_doc(url, spawn=spawn)
        self.assertEqual(len(calls), 2)

    def test_failed_doc_reap_still_closes_pipe_and_records_cleanup_failure(self):
        kit = self.kit()
        handles = []
        class StuckProcess:
            def __init__(self):
                read, write = os.pipe()
                os.write(write, b"oversized")
                os.close(write)
                self.stdout = os.fdopen(read, "rb", buffering=0)
                self.killed = False
                handles.append(self)
            def poll(self):
                return None
            def terminate(self):
                pass
            def wait(self, timeout=None):
                raise subprocess.TimeoutExpired("synthetic collector", 1)
            def kill(self):
                self.killed = True
        with self.assertRaises(subprocess.TimeoutExpired):
            kit.fetch_doc("http://127.0.0.1:12345/doc", spawn=lambda *a, **k: StuckProcess(), limit=4)
        self.assertTrue(handles[0].killed)
        self.assertTrue(handles[0].stdout.closed)
        root = self.root()
        kit.prepare("opencode", root, self.home, port=12345)
        def failed_fetch(url):
            raise subprocess.TimeoutExpired("synthetic collector", 1)
        kit.Streams(root, 12345, fetch=failed_fetch).collect()
        report = json.loads((root / "streams.json").read_text())
        self.assertIn("cleanup", report["result"])

    def test_too_many_sse_paths_are_recorded_without_starting_any_collectors(self):
        kit = self.kit()
        root = self.root()
        kit.prepare("opencode", root, self.home, port=12345)
        operation = {"get": {"responses": {"200": {"content": {"text/event-stream": {}}}}}}
        doc = json.dumps({"paths": {"/event" + str(n): operation for n in range(17)}}).encode()
        calls = []
        kit.Streams(root, 12345, fetch=lambda url: doc, spawn=lambda *a, **k: calls.append(a)).collect()
        self.assertEqual(calls, [])
        report = json.loads((root / "streams.json").read_text())
        self.assertEqual(len(report["paths"]), 17)
        self.assertIn("16", report["result"])

    def test_sse_cleanup_error_cannot_skip_final_checksum_comparison(self):
        kit = self.kit()
        output = io.StringIO()
        class FailedCleanup:
            def __init__(self, *args):
                pass
            def start(self):
                pass
            def close(self):
                raise OSError("synthetic cleanup failure")
        with mock.patch.object(kit, "Streams", FailedCleanup), mock.patch.object(kit, "free_port", return_value=12345):
            result = kit.run("opencode", home=self.home, parent=self.parent, output=output, environ={},
                             runner=lambda *a, **k: subprocess.CompletedProcess(a[0], 0))
        self.assertNotEqual(result, 0)
        root = next(self.parent.glob("muxhaven-opencode-*"))
        self.assertEqual(json.loads((root / "checksums.json").read_text())["status"],
                         {".claude/settings.json": "missing", ".codex/config.toml": "missing"})

    def test_generated_shell_hooks_preserve_marker_and_payload_at_quoted_path(self):
        root = self.root()
        self.kit().prepare("claude", root, self.home)
        for settings_path in (root / "launch-settings.json", root / "work/.claude/settings.json"):
            settings = json.loads(settings_path.read_text())
            command = settings["hooks"]["Stop"][0]["hooks"][0]["command"]
            result = subprocess.run(["/bin/sh", "-c", command], input=b"synthetic\n\0", capture_output=True, timeout=5)
            self.assertEqual(result.returncode, 0)
        for event in ("Stop", "project-Stop"):
            record = json.loads((root / "raw" / (event + ".jsonl")).read_text())
            self.assertEqual(base64.b64decode(record["stdin_base64"]), b"synthetic\n\0")

    def test_global_directory_symlink_and_capture_directory_symlink_are_rejected(self):
        kit = self.kit()
        target = self.parent / "not config"
        target.mkdir()
        (self.home / ".claude").symlink_to(target, target_is_directory=True)
        with self.assertRaises((OSError, ValueError)):
            kit.snapshot(self.home)
        root = self.root()
        kit.prepare("claude", root, self.home)
        (root / "raw").rmdir()
        (root / "raw").symlink_to(target, target_is_directory=True)
        self.assertNotEqual(self.hook(root, "Stop", b"bad").returncode, 0)
        self.assertEqual(list(target.iterdir()), [])

    def test_tty_stdin_is_not_consumed(self):
        self.kit()
        import collector
        read, write = os.pipe()
        self.addCleanup(os.close, read)
        self.addCleanup(os.close, write)
        os.write(write, b"keyboard")
        with mock.patch.object(collector.os, "isatty", return_value=True):
            self.assertEqual(collector.read_stdin(read), (b"", False))
        self.assertEqual(os.read(read, 8), b"keyboard")

    def test_capture_storage_failure_does_not_suppress_known_user_notify(self):
        kit = self.kit()
        import collector
        root = self.root()
        kit.prepare("codex", root, self.home)
        kit.write_json(root / "notify-chain.json", ["/no execution/notify"], replace=True)
        target = self.parent / "untouched"
        target.write_bytes(b"safe")
        (root / "raw/CodexNotify.jsonl").symlink_to(target)
        calls = []
        with self.assertRaises((OSError, ValueError)):
            collector.capture(root, "CodexNotify", ["opaque"], b"data", False,
                              spawn=lambda argv, **kwargs: calls.append(argv))
        self.assertEqual(calls, [["/no execution/notify", "opaque"]])
        self.assertEqual(target.read_bytes(), b"safe")


if __name__ == "__main__":
    unittest.main()
