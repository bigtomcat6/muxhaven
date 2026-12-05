#!/usr/bin/env python3
"""Refuse publication over a live app without changing its signed bundle."""
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[2]


def app_name():
    with (ROOT / "scripts/app/Info.plist").open("rb") as plist:
        return plistlib.load(plist)["CFBundleName"] + ".app"


class RunningAppTests(unittest.TestCase):
    def test_build_refuses_running_executable_before_building(self):
        for relative in ["Contents/MacOS/MuxHavenMac",
                         "Contents/MacOS/muxhaven-host",
                         "Contents/Helpers/muxhaven-hook",
                         "Contents/Helpers/muxhaven-agent",
                         "Contents/Helpers/muxhaven-observe",
                         "Contents/Helpers/MuxHavenHostRuntime.app/Contents/MacOS/muxhaven-host",
                         "Contents/Helpers/MuxHavenHostRuntime.app/Contents/Helpers/muxhaven-hook",
                         "Contents/Helpers/MuxHavenHostRuntime.app/Contents/Helpers/muxhaven-agent"]:
            with self.subTest(executable=relative):
                self.exercise_running_executable("muxhaven-host", relative=relative)
        self.exercise_running_executable("muxhaven-host", short_argv=True)

    def test_external_managed_host_does_not_block_stopped_desktop_rebuild(self):
        with tempfile.TemporaryDirectory(prefix="muxhaven-live-app-") as temporary:
            root, scripts = self.make_checkout(Path(temporary).resolve())
            app, executable = self.make_owned_app(root)
            before = executable.read_bytes()

            managed = root.parent / "managed Runtimes a'b 雪/key/MuxHavenHostRuntime.app/Contents/MacOS/muxhaven-host"
            managed.parent.mkdir(parents=True)
            shutil.copy2(self.compile_fixture(root), managed)
            managed.chmod(0o700)
            child = subprocess.Popen([str(managed)], executable=str(managed))
            try:
                self.wait_visible(str(managed), child)
                result = subprocess.run(["/bin/bash", str(scripts / "build-app.sh")],
                                        capture_output=True, text=True, timeout=60)
                self.assertNotEqual(result.returncode, 0)
                self.assertNotIn("Refusing to replace a running", result.stdout + result.stderr)
                self.assertIsNone(child.poll(), "Builder terminated an external managed Host")
                self.assertEqual(before, executable.read_bytes())
                self.assertFalse((root / "build/.muxhaven-app-lock").exists())
            finally:
                child.terminate()
                child.wait(timeout=5)

    def make_checkout(self, base):
        root = base / "checkout a'b 雪"
        scripts = root / "scripts"
        (scripts / "app").mkdir(parents=True)
        for name in ["build-app.sh", "app/publication.sh", "app/exact-rename.swift"]:
            shutil.copy2(ROOT / "scripts" / name, scripts / name)
        return root, scripts

    def compile_fixture(self, root):
        source = root / "wait.c"
        source.write_text("#include <unistd.h>\nint main(void) { for (;;) pause(); }\n")
        executable = source.with_suffix("")
        subprocess.run(["/usr/bin/xcrun", "clang", str(source), "-o", str(executable)], check=True)
        return executable

    def sign(self, path):
        subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", str(path)],
                       check=True, capture_output=True)

    def make_owned_app(self, root):
        app = root / "build" / app_name()
        main = app / "Contents/MacOS/MuxHavenMac"
        main.parent.mkdir(parents=True)
        resources = app / "Contents/Resources"
        resources.mkdir()
        (resources / "build-app-origin").write_text(str(root) + "\n")
        (app / "Contents/Info.plist").write_text('''<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>org.muxhaven.packaging-test</string>
<key>CFBundleExecutable</key><string>MuxHavenMac</string></dict></plist>''')
        shutil.copy2(self.compile_fixture(root), main)
        main.chmod(0o700)
        self.sign(main)
        self.sign(app)
        return app, main

    def exercise_running_executable(self, program, relative=None, short_argv=False):
        with tempfile.TemporaryDirectory(prefix="muxhaven-live-app-") as temporary:
            root, scripts = self.make_checkout(Path(temporary).resolve())
            app, _ = self.make_owned_app(root)
            relative = relative or ("Contents/MacOS/" + program)
            executable = app / relative
            executable.parent.mkdir(parents=True, exist_ok=True)
            if not executable.exists():
                shutil.copy2(self.compile_fixture(root), executable)
                executable.chmod(0o700)
            support = app / "Contents/Helpers/MuxHavenHostRuntime.app"
            if executable.is_relative_to(support):
                info = support / "Contents/Info.plist"
                info.write_text('''<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>org.muxhaven.packaging-test.runtime</string>
<key>CFBundleExecutable</key><string>muxhaven-host</string></dict></plist>''')
            self.sign(executable)
            if executable.is_relative_to(support):
                self.sign(support)
            self.sign(app)
            before = executable.read_bytes()
            child = subprocess.Popen([program if short_argv else str(executable)], executable=str(executable))
            try:
                self.wait_visible(program if short_argv else str(executable), child)
                result = subprocess.run(["/bin/bash", str(scripts / "build-app.sh")],
                                        capture_output=True, text=True, timeout=30)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(f"Refusing to replace a running {app_name()[:-4]}", result.stdout + result.stderr)
                self.assertIsNone(child.poll(), "Builder terminated the running executable")
                self.assertEqual(before, executable.read_bytes())
                self.assertFalse((root / "build/.muxhaven-app-lock").exists())
                subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(app)], check=True)
            finally:
                child.terminate()
                child.wait(timeout=5)

    def wait_visible(self, identifier, child):
        for _ in range(100):
            commands = subprocess.run(["/bin/ps", "-axww", "-o", "comm="], check=True,
                                      capture_output=True, text=True).stdout.splitlines()
            if identifier in commands:
                return
            time.sleep(0.01)
        child.terminate()
        child.wait(timeout=5)
        self.fail("Owned fixture executable did not become visible")


if __name__ == "__main__":
    unittest.main()
