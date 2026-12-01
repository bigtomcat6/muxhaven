#!/usr/bin/env python3
"""Exercise publication only, with owned temporary directories and rename faults."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class PublicationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.scratch = tempfile.TemporaryDirectory(prefix="muxhaven-publication-")
        cls.base = Path(cls.scratch.name).resolve()
        cls.library = ROOT / "scripts/app/publication.sh"
        cls.native = cls.base / "exact-rename"
        subprocess.run(["/usr/bin/xcrun", "swiftc", "-swift-version", "6", str(ROOT / "scripts/app/exact-rename.swift"),
                        "-o", str(cls.native)], check=True)
        cls.source = cls.library.read_text()

    @classmethod
    def tearDownClass(cls):
        cls.scratch.cleanup()

    def run_publication(self, fault="", race=""):
        case = Path(tempfile.mkdtemp(dir=self.base, prefix="case a'b 雪-"))
        stage, output = case / "stage", case / "MuxHaven.app"
        stage.mkdir()
        output.mkdir()
        (output / "old").write_text("old bytes")
        app = stage / "new.app"
        app.mkdir()
        (app / "new").write_text("new bytes")
        lock = case / "lock"
        lock.mkdir()
        outside = case / "outside"
        outside.mkdir()
        (outside / "sentinel").write_text("untouched")
        helper = case / "fault-rename"
        helper.write_text('''#!/bin/bash
set -eu
if [ "$1" = "$NEW" ]; then
  case "$RACE" in
    directory) mkdir "$2"; printf occupied > "$2/sentinel";;
    symlink) ln -s "$OUTSIDE" "$2";;
    dangling) ln -s "$OUTSIDE/missing" "$2";;
  esac
  if [ -n "$FAULT" ]; then exit 71; fi
fi
if [ "$1" = "$BACKUP" ] && [ "$FAULT" = restore ]; then exit 72; fi
exec "$NATIVE" "$@"
''')
        helper.chmod(0o700)
        environment = dict(os.environ, NEW=str(app), BACKUP=str(stage / "previous.app"),
                           NATIVE=str(self.native), FAULT=fault, RACE=race, OUTSIDE=str(outside))
        script = self.source + '''
fail() { printf 'Refusing %s\n' "$*" >&2; exit 1; }
owned_app() { :; }
stage=$1; output=$2; app=$3; lock=$4; rename_helper=$5
previous=; install_stage=; published=false
trap cleanup EXIT
publish_built_app
'''
        result = subprocess.run(["/bin/bash", "-euc", script, "publication", str(stage), str(output),
                                 str(app), str(lock), str(helper)], env=environment, capture_output=True, text=True)
        self.assertFalse(lock.exists(), result.stderr)
        self.assertEqual((outside / "sentinel").read_text(), "untouched")
        return stage, output, outside, result

    def test_failed_restore_retains_only_old_backup_and_reports_recovery_path(self):
        stage, output, _, result = self.run_publication(fault="restore")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(output.exists())
        self.assertTrue((stage / "previous.app/old").exists(), result.stderr)
        self.assertEqual((stage / "previous.app/old").read_text(), "old bytes")
        self.assertIn(str(stage / "previous.app"), result.stderr)

    def test_failed_publication_restores_old_app_before_removing_stage(self):
        stage, output, _, result = self.run_publication(fault="publish")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((output / "old").read_text(), "old bytes")
        self.assertFalse(stage.exists())

    def test_occupied_destination_never_nests_or_escapes_and_retains_backup(self):
        for race in ["directory", "symlink", "dangling"]:
            with self.subTest(race=race):
                stage, output, outside, result = self.run_publication(race=race)
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertTrue((stage / "previous.app/old").exists(), result.stderr)
                self.assertIn(str(stage / "previous.app"), result.stderr)
                self.assertFalse((outside / "new.app").exists())
                if race == "directory":
                    self.assertEqual(sorted(p.name for p in output.iterdir()), ["sentinel"])
                else:
                    self.assertTrue(output.is_symlink())

    def test_successful_publication_removes_old_backup_only_after_exact_rename(self):
        stage, output, _, result = self.run_publication()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(sorted(p.name for p in output.iterdir()), ["new"])
        self.assertFalse(stage.exists())

    def test_native_exact_rename_refuses_all_occupied_destinations(self):
        for kind in ["directory", "file", "symlink", "dangling"]:
            with self.subTest(kind=kind):
                case = Path(tempfile.mkdtemp(dir=self.base))
                source, target, outside = case / "new.app", case / "MuxHaven.app", case / "outside"
                source.mkdir()
                (source / "new").write_bytes(b"new bytes")
                outside.mkdir()
                if kind == "directory":
                    target.mkdir()
                elif kind == "file":
                    target.write_bytes(b"keep")
                else:
                    target.symlink_to(outside if kind == "symlink" else outside / "missing")
                result = subprocess.run([str(self.native), str(source), str(target)], capture_output=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual((source / "new").read_bytes(), b"new bytes")
                self.assertEqual(list(outside.iterdir()), [])
                if kind == "directory":
                    self.assertEqual(list(target.iterdir()), [])
                elif kind == "file":
                    self.assertEqual(target.read_bytes(), b"keep")
                else:
                    self.assertTrue(target.is_symlink())

    def test_native_exact_rename_refuses_symlink_ancestors(self):
        case = Path(tempfile.mkdtemp(dir=self.base))
        actual, alias = case / "actual", case / "alias"
        actual.mkdir()
        alias.symlink_to(actual)
        source = actual / "new.app"
        source.mkdir()
        for from_path, to_path in [(alias / "new.app", actual / "target"), (source, alias / "target")]:
            result = subprocess.run([str(self.native), str(from_path), str(to_path)], capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertTrue(source.is_dir())
            self.assertFalse((actual / "target").exists())

    def test_native_exact_rename_success_preserves_inode_without_nesting(self):
        case = Path(tempfile.mkdtemp(dir=self.base))
        source, target = case / "new.app", case / "MuxHaven.app"
        source.mkdir()
        inode = source.stat().st_ino
        result = subprocess.run([str(self.native), str(source), str(target)], capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(source.exists())
        self.assertEqual(target.stat().st_ino, inode)


if __name__ == "__main__":
    unittest.main(verbosity=2)
