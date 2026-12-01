"""U4 regression tests: fake HOME only; no configuration values in diagnostics."""
import hashlib
import io
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import capture


class ConfigReportTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="u4-synthetic-")
        self.addCleanup(self.temp.cleanup)
        self.parent = Path(self.temp.name).resolve()
        self.home = self.parent / "fake-home"
        self.home.mkdir()
        self.secret = "SYNTHETIC_SECRET_VALUE_NEVER_PRINT"
        self.addCleanup(mock.patch.stopall)
        mock.patch.object(Path, "home", side_effect=AssertionError("Real HOME access forbidden")).start()
        mock.patch.dict(os.environ, {"HOME": str(self.home), "PYTHONDONTWRITEBYTECODE": "1"}).start()
        original = capture.read_regular
        def guarded(path, *args, **kwargs):
            if not Path(path).is_relative_to(self.home):
                raise AssertionError("Read outside fake HOME forbidden")
            return original(path, *args, **kwargs)
        self.read = mock.patch.object(capture, "read_regular", side_effect=guarded).start()

    def config(self, relative, data):
        path = self.home / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
        return path

    def run_capture(self, harness="claude", action=None):
        output = io.StringIO()
        def runner(argv, **kwargs):
            if action:
                action()
            return subprocess.CompletedProcess(argv, 0)
        result = capture.run(harness, home=self.home, parent=self.parent, runner=runner,
                             output=output, environ={})
        root = Path(output.getvalue().split("Capture directory: ")[1].splitlines()[0])
        report_text = (root / "checksums.json").read_text()
        self.assertTrue((root / "checksums-before.json").is_file(), "Before metadata not retained on refusal")
        before_text = (root / "checksums-before.json").read_text()
        self.assertTrue(self.secret not in output.getvalue() + report_text + before_text,
                        "Configuration value leaked")
        self.assertTrue("key_digests" not in report_text + before_text,
                        "Per-key fingerprints must remain in memory")
        for path in (root, root / "checksums.json", root / "checksums-before.json"):
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o700 if path.is_dir() else 0o600)
            self.assertEqual(path.stat().st_uid, os.getuid())
        return result, json.loads(report_text), output.getvalue()

    def test_json_names_added_removed_modified_once_sorted_and_metadata_retained(self):
        before = json.dumps({"hooks": {"Stop": self.secret}, "env": {"TOKEN": self.secret},
                             "model": self.secret}).encode()
        path = self.config(".claude/settings.json", before)
        after = json.dumps({"hooks": {"Stop": "changed", "Start": "changed"},
                            "permissions": {"allow": [self.secret]}, "model": self.secret}).encode()
        result, report, output = self.run_capture(action=lambda: path.write_bytes(after))
        self.assertEqual(result, 0)
        self.assertEqual(report.get("changes", {}).get(".claude/settings.json"),
                         {"added": ["permissions"], "removed": ["env"], "modified": ["hooks"]})
        self.assertEqual(report["before"][".claude/settings.json"],
                         {"size": len(before), "sha256": hashlib.sha256(before).hexdigest()})
        self.assertEqual(report["after"][".claude/settings.json"],
                         {"size": len(after), "sha256": hashlib.sha256(after).hexdigest()})
        self.assertIn("modified: hooks", output)
        self.assertIn("added: permissions", output)
        self.assertIn("removed: env", output)

    def test_nested_toml_tables_arrays_dates_and_types_report_only_top_level(self):
        path = self.config(".codex/config.toml", b'model="old"\nnotify=[]\n'
                           b'[notice]\nseen=false\n[projects."/synthetic/private"]\ntrust_level="old"\n'
                           b'[[mcp_servers.items]]\nwhen=1979-05-27T07:32:00Z\n')
        def change():
            path.write_bytes(b'model="new"\nnotify=[]\n[features]\nx=true\n'
                             b'[projects."/synthetic/private"]\ntrust_level="new"\n'
                             b'[[mcp_servers.items]]\nwhen="1979-05-27T07:32:00+00:00"\n')
        _, report, output = self.run_capture("codex", change)
        self.assertEqual(report.get("changes", {}).get(".codex/config.toml"),
                         {"added": ["features"], "removed": ["notice"],
                          "modified": ["mcp_servers", "model", "projects"]})
        self.assertTrue("/synthetic/private" not in output + json.dumps(report), "Dynamic table path leaked")

    def test_absent_created_deleted_and_empty_files_have_truthful_names(self):
        _, report, _ = self.run_capture()
        self.assertEqual(report["status"], dict.fromkeys(capture.CONFIGS, "missing"))
        self.assertEqual(report.get("changes"), {name: {"added": [], "removed": [], "modified": []}
                                                 for name in capture.CONFIGS})
        def create():
            self.config(".claude/settings.json", b'{"model":"synthetic"}')
            self.config(".codex/config.toml", b'')
        # Use a separate harness name to locate this run deterministically.
        _, report, _ = self.run_capture("codex", create)
        self.assertEqual(report["changes"][".claude/settings.json"]["added"], ["model"])
        self.assertEqual(report["status"][".codex/config.toml"], "changed")
        before_keys, after_keys = {}, {}
        before = capture.snapshot(self.home, structures=before_keys)
        (self.home / ".claude/settings.json").unlink()
        (self.home / ".codex/config.toml").unlink()
        after = capture.snapshot(self.home, structures=after_keys)
        self.assertEqual(capture.compare(before, after), dict.fromkeys(capture.CONFIGS, "changed"))
        self.assertEqual(capture.changed_names(before_keys, after_keys)[".claude/settings.json"],
                         {"added": [], "removed": ["model"], "modified": []})

    def test_formatting_and_object_key_order_do_not_invent_modified_names(self):
        path = self.config(".claude/settings.json", b'{"hooks":{"b":2,"a":1},"model":"x"}')
        _, report, _ = self.run_capture(action=lambda: path.write_bytes(
            b'{ "model": "x", "hooks": {"a": 1, "b": 2} }\n'))
        self.assertEqual(report["status"][".claude/settings.json"], "changed")
        self.assertEqual(report.get("changes", {}).get(".claude/settings.json"),
                         {"added": [], "removed": [], "modified": []})

    def test_unsafe_unknown_and_value_masquerading_names_are_redacted_not_escaped_or_truncated(self):
        names = ["/synthetic/private", "~/private", "..", "line\ncontrol", "\x1b[31m",
                 'escaped\\path', 'quote"value', "x" * 10000, self.secret, "innocent_dynamic_key"]
        path = self.config(".claude/settings.json", json.dumps(dict.fromkeys(names, "old")).encode())
        after = dict.fromkeys(names, "new")
        after["model"] = self.secret
        _, report, output = self.run_capture(action=lambda: path.write_bytes(json.dumps(after).encode()))
        changes = report.get("changes", {}).get(".claude/settings.json")
        self.assertEqual(changes, {"added": ["model"], "removed": [], "modified": ["<redacted>"]})
        text = output + json.dumps(report)
        self.assertTrue(all(name not in text and json.dumps(name)[1:-1] not in text for name in names),
                        "Unsafe key name leaked")
        self.assertLess(len(json.dumps(changes)), 512)

    def test_invalid_json_and_toml_before_launch_are_unreadable_without_parser_messages(self):
        cases = [(".claude/settings.json", data) for data in
                 (b'{bad secret', b'[]', b'{"model":NaN}', b'{"model":1,"model":2}',
                  b'\xff', b'[' * 2000)]
        cases += [(".codex/config.toml", b'model="unterminated secret'),
                  (".codex/config.toml", b'\xff')]
        for relative, data in cases:
            with self.subTest(format=relative):
                with tempfile.TemporaryDirectory(dir=self.parent) as directory:
                    home = Path(directory)
                    path = home / relative
                    path.parent.mkdir()
                    path.write_bytes(data)
                    # Expand the guard only to this synthetic test HOME.
                    original_home = self.home
                    self.home = home
                    try:
                        output = io.StringIO()
                        calls = []
                        def record(argv, **kwargs):
                            calls.append(argv)
                            return subprocess.CompletedProcess(argv, 0)
                        result = capture.run("claude", home=home, parent=self.parent, output=output,
                                             runner=record, environ={})
                        root = Path(output.getvalue().split("Capture directory: ")[1].splitlines()[0])
                        report = json.loads((root / "checksums.json").read_text())
                        self.assertNotEqual(result, 0)
                        self.assertEqual(calls, [])
                        self.assertIn("unreadable", report["status"][relative])
                        self.assertEqual(report.get("changes", {}).get(relative), "unreadable")
                        self.assertTrue("secret" not in output.getvalue() + json.dumps(report),
                                        "Parser diagnostic leaked")
                        self.assertEqual(report["before"][relative]["size"], len(data))
                    finally:
                        self.home = original_home

    def test_invalid_after_launch_has_hashes_but_no_fabricated_names(self):
        path = self.config(".claude/settings.json", b'{"model":"old"}')
        _, report, _ = self.run_capture(action=lambda: path.write_bytes(b'{invalid'))
        self.assertEqual(report["status"][".claude/settings.json"], "unreadable after launch")
        self.assertEqual(report.get("changes", {}).get(".claude/settings.json"), "unreadable")
        self.assertEqual(report["after"][".claude/settings.json"]["size"], 8)

    def test_symlink_unreadable_ownership_and_size_limit_refuse_launch_and_still_report_both(self):
        path = self.config(".claude/settings.json", b'{"model":"safe"}')
        target = self.home / "synthetic-secret-target"
        target.write_text(self.secret)
        path.unlink()
        path.symlink_to(target)
        result, report, _ = self.run_capture()
        self.assertNotEqual(result, 0)
        self.assertEqual(report["before"][".claude/settings.json"], "unreadable")
        self.assertEqual(report.get("changes", {}).get(".claude/settings.json"), "unreadable")
        self.assertIsNone(report["after"][".codex/config.toml"])
        path.unlink()
        path.write_bytes(b' ' * (16 * 1024 * 1024 + 1))
        before_keys = {}
        capture.snapshot(self.home, structures=before_keys)
        self.assertEqual(before_keys[".claude/settings.json"], "unreadable")
        path.write_bytes(b'{}')
        import private_io
        original = private_io.os.fstat
        def foreign(fd):
            info = original(fd)
            if stat.S_ISREG(info.st_mode):
                fields = list(info)
                fields[4] = os.getuid() + 1
                return os.stat_result(fields)
            return info
        with mock.patch.object(private_io.os, "fstat", side_effect=foreign):
            capture.snapshot(self.home, structures=before_keys)
        self.assertEqual(before_keys[".claude/settings.json"], "unreadable")
        with mock.patch.object(capture, "read_regular", side_effect=PermissionError(self.secret)):
            result, report, output = self.run_capture("codex")
        self.assertNotEqual(result, 0)
        self.assertEqual(report["before"], dict.fromkeys(capture.CONFIGS, "unreadable"))

    def test_generation_failure_still_compares_names_and_never_writes_fake_global_config(self):
        path = self.config(".claude/settings.json", b'{"model":"old"}')
        def failed(*args, **kwargs):
            path.write_bytes(b'{"model":"new"}')
            raise OSError(self.secret)
        with mock.patch.object(capture, "prepare", side_effect=failed):
            result, report, output = self.run_capture()
        self.assertNotEqual(result, 0)
        self.assertEqual(report.get("changes", {}).get(".claude/settings.json"),
                         {"added": [], "removed": [], "modified": ["model"]})
        self.assertTrue(path.read_bytes() == b'{"model":"new"}', "Global fixture unexpectedly rewritten")

    def test_trust_exception_is_claude_only_and_state_file_is_never_read_or_written(self):
        state = self.config(".claude.json", self.secret.encode())
        _, _, output = self.run_capture()
        self.assertIn("throwaway folder", output)
        self.assertIn("~/.claude.json", output)
        self.assertTrue(state.read_bytes() == self.secret.encode(), "Claude state was edited")
        _, _, output = self.run_capture("codex")
        self.assertIn("trust a directory", output)
        self.assertNotIn("may accept", output)
        class NoStreams:
            def __init__(self, *args):
                pass
            def start(self):
                pass
            def close(self):
                pass
        with mock.patch.object(capture, "Streams", NoStreams), mock.patch.object(capture, "free_port", return_value=12345):
            _, _, output = self.run_capture("opencode")
        self.assertIn("trust a directory", output)
        self.assertNotIn("may accept", output)
