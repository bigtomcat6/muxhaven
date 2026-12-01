#!/usr/bin/env python3
"""Packaging regressions for the pinned Rust observation helper."""
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
BUILD_HELPER = ROOT / "scripts/app/build-observe-helper.sh"
CHECK_HELPER = ROOT / "scripts/app/check-observe-helper.py"
EMBED_PHASE = ROOT / "release/embed-observe-helper.sh"
PROJECT = ROOT / "release/project.yml"
BUILD_APP = ROOT / "scripts/build-app.sh"
PREPARE_BUILD = ROOT / "scripts/release/prepare-build.sh"
SUPPORT_PHASE = ROOT / "release/assemble-support-app.sh"


class SourceContractTests(unittest.TestCase):
    def test_pinned_workspace_and_packagers_agree(self):
        toolchain = (ROOT / "rust/rust-toolchain.toml").read_text()
        self.assertIn('channel = "1.100.1"', toolchain)
        self.assertIn('targets = ["aarch64-apple-darwin"]', toolchain)

        build = BUILD_APP.read_text()
        self.assertNotIn("--product muxhaven-observe", build,
                         "local assembly still builds the obsolete Swift helper")
        self.assertIn("build-observe-helper.sh", build)
        self.assertIn("rust-observe/local/muxhaven-observe", build)
        embed_copies = re.findall(r'^cp "\$observe" "\$app/Contents/Helpers/muxhaven-observe"$',
                                  build, re.MULTILINE)
        self.assertEqual(len(embed_copies), 1)

        project = PROJECT.read_text()
        self.assertIn("embed-observe-helper.sh", project)
        self.assertIn("build/rust-observe/cloud/muxhaven-observe", project)
        self.assertNotIn("- target: muxhaven-observe", project,
                         "the Xcode desktop still embeds the obsolete Swift helper")
        self.assertNotIn("\n  muxhaven-observe:", project,
                         "the obsolete Swift observation target remains in the native project")
        package = (ROOT / "Package.swift").read_text()
        self.assertNotIn("MuxHavenObserve", package,
                         "the obsolete Swift observation target remains in SwiftPM")
        support_block = project.split("Assemble Host support app", 1)[1]
        support_block = support_block.split("Record verified Cloud archive source", 1)[0]
        self.assertIn("build/rust-observe/cloud/muxhaven-observe", support_block)
        self.assertIn("Helpers/muxhaven-observe", support_block)
        self.assertIn("embed-observe-helper.sh", support_block)

        support = SUPPORT_PHASE.read_text()
        assembly = support.index("assemble-host-runtime.sh")
        observation = support.index('/bin/bash "$repository/release/embed-observe-helper.sh"')
        self.assertLess(assembly, observation,
                        "observation helper must be embedded after the Host support app")
        self.assertNotIn("muxhaven-observe", (ROOT / "scripts/app/assemble-host-runtime.sh").read_text())
        self.assertNotIn("rust/", (ROOT / "scripts/app/host-build-manifest.py").read_text())
        self.assertNotIn("build/rust-observe",
                         (ROOT / "scripts/app/host-build-manifest.py").read_text())

        prepare = PREPARE_BUILD.read_text()
        self.assertIn('export RUSTUP_HOME="$rust_root/rustup"', prepare)
        self.assertIn('export CARGO_HOME="$rust_root/cargo"', prepare)
        self.assertIn("static.rust-lang.org/rustup/archive/1.29.3/", prepare)
        self.assertIn("63752a1919a3a4793173ec70f8f212621a7ce38ba6a246095984482f4de20f9f",
                      prepare)
        self.assertIn("shasum -a 256", prepare)
        self.assertIn('build-observe-helper.sh"', prepare)
        self.assertIn('--output "$rust_root/muxhaven-observe"', prepare)
        self.assertIn("--component rustfmt --component clippy", prepare)
        self.assertNotIn("source ./", prepare)
        self.assertNotIn("$HOME/.cargo/env", prepare)
        test_build = (ROOT / "scripts/app/test-build-app.sh").read_text()
        self.assertIn('rust_cargo_home="$scratch/cargo"', test_build)
        self.assertIn('export CARGO_HOME="$rust_cargo_home"', test_build)
        self.assertNotIn("CARGO_HOME:-$HOME/.cargo", test_build)


class HostedRustBuildTests(unittest.TestCase):
    """The hosted step builds the locked helper without repeating Cargo tests.

    Release preparation runs once per dispatch on a clean runner. The reviewed
    build entry is the only Cargo build path and CI already gates the Rust
    suite, so preparation must not start a second Cargo test run.
    """

    def test_hosted_prep_invokes_the_locked_build_without_cargo_tests(self):
        prepare = PREPARE_BUILD.read_text()
        helper = BUILD_HELPER.read_text()
        self.assertIn('/bin/bash "$root/scripts/app/build-observe-helper.sh" \\\n'
                      '    --repository "$root" --output "$rust_root/muxhaven-observe"',
                      prepare)
        self.assertIn('"$cargo" build --locked --release --target', helper)
        self.assertNotIn("cargo test", helper + prepare,
                         "release preparation repeated the Rust test suite")
        self.assertNotIn("pinned_tool", prepare)
        self.assertNotIn("RUSTDOC", prepare)
        self.assertNotIn("RUSTC=", prepare)


class BuildEntryTests(unittest.TestCase):
    def make_repository(self, root):
        (root / "rust").mkdir(parents=True)
        (root / "rust/rust-toolchain.toml").write_text(
            '[toolchain]\nchannel = "1.100.1"\nprofile = "minimal"\n'
            'components = ["rustfmt", "clippy"]\n'
            'targets = ["aarch64-apple-darwin"]\n')
        (root / "rust/Cargo.lock").write_text("version = 4\n")
        return root

    def fake_toolchain(self, root, version):
        toolchain = root / "toolchain"
        (toolchain / "bin").mkdir(parents=True)
        (toolchain / "bin/rustc").write_text(
            "#!/bin/sh\n"
            "if [ \"$1\" = \"--version\" ]; then printf 'rustc %s (fixture)\\n'; exit 0; fi\n"
            "if [ \"$1\" = \"-vV\" ]; then printf 'host: aarch64-apple-darwin\\n'; exit 0; fi\n"
            "exit 1\n" % version)
        (toolchain / "bin/cargo").write_text("#!/bin/sh\nexit 1\n")
        (toolchain / "bin/rustc").chmod(0o755)
        (toolchain / "bin/cargo").chmod(0o755)
        return toolchain

    def run_build(self, repository, toolchain):
        return subprocess.run(
            ["/bin/bash", str(BUILD_HELPER), "--repository", str(repository),
             "--output", str(repository / "build/rust-observe/local/muxhaven-observe")],
            capture_output=True, text=True, timeout=60,
            env={**os.environ, "MUXHAVEN_RUST_TOOLCHAIN": str(toolchain),
                 "HOME": str(repository)})

    def test_build_entry_rejects_a_wrong_or_missing_pinned_toolchain(self):
        with tempfile.TemporaryDirectory() as temporary:
            repository = self.make_repository(Path(temporary) / "repository")
            wrong = self.fake_toolchain(Path(temporary), "1.99.0")
            result = self.run_build(repository, wrong)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("unexpected Rust compiler version", result.stderr)
            self.assertFalse((repository / "build/rust-observe/local/muxhaven-observe").exists())
            missing = Path(temporary) / "missing-toolchain"
            result = self.run_build(repository, missing)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("pinned Rust toolchain is not installed", result.stderr)


class EmbedPhaseTests(unittest.TestCase):
    def compile_fixture(self, directory, minimum_os="26.0"):
        source = directory / "fixture.c"
        source.write_text("int main(void) { return 0; }\n")
        output = directory / "fixture"
        subprocess.run(
            ["/usr/bin/xcrun", "clang", "-arch", "arm64",
             "-mmacosx-version-min=26.0", "-o", str(output), str(source)],
            check=True, capture_output=True, text=True, timeout=60)
        if minimum_os != "26.0":
            wrong = directory / "fixture-wrong"
            subprocess.run(
                ["/usr/bin/xcrun", "vtool", "-set-build-version", "macos",
                 minimum_os, "27.2", "-replace", "-output", str(wrong), str(output)],
                check=True, capture_output=True, text=True, timeout=60)
            wrong.chmod(0o755)
            output = wrong
        return output

    def make_layout(self, root, artifact, *, signing_allowed="NO", identity="",
                    hardened_runtime="YES"):
        repository = root / "repository"
        release = repository / "release"
        scripts = repository / "scripts/app"
        release.mkdir(parents=True)
        scripts.mkdir(parents=True)
        shutil.copy2(EMBED_PHASE, release / "embed-observe-helper.sh")
        shutil.copy2(CHECK_HELPER, scripts / "check-observe-helper.py")
        (repository / "build/rust-observe/cloud").mkdir(parents=True)
        if artifact is not None:
            shutil.copy2(artifact, repository / "build/rust-observe/cloud/muxhaven-observe")
        install = root / "install"
        contents = install / "MuxHaven.app/Contents"
        (contents / "Helpers").mkdir(parents=True)
        log = root / "codesign-log"
        bash_env = root / "bash-env.sh"
        bash_env.write_text(
            "function /usr/bin/codesign() {\n"
            "  printf '%s\\t' \"$@\" >> \"$FAKE_CODESIGN_LOG\"\n"
            "  printf '\\n' >> \"$FAKE_CODESIGN_LOG\"\n"
            "  return 0\n"
            "}\n")
        env = {
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "BASH_ENV": str(bash_env),
            "SRCROOT": str(release),
            "TARGET_BUILD_DIR": str(install),
            "CONTENTS_FOLDER_PATH": "MuxHaven.app/Contents",
            "ARCHS": "arm64",
            "CODE_SIGNING_ALLOWED": signing_allowed,
            "EXPANDED_CODE_SIGN_IDENTITY": identity,
            "ENABLE_HARDENED_RUNTIME": hardened_runtime,
            "FAKE_CODESIGN_LOG": str(log),
        }
        output = contents / "Helpers/muxhaven-observe"
        return env, output, log

    def run_phase(self, env):
        return subprocess.run(
            ["/bin/bash", str(Path(env["SRCROOT"]) / "embed-observe-helper.sh")],
            capture_output=True, text=True, timeout=60, env=env)

    def test_embed_copies_a_valid_unsigned_helper(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            artifact = self.compile_fixture(root)
            env, output, log = self.make_layout(root, artifact)
            result = self.run_phase(env)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertEqual(output.read_bytes(), artifact.read_bytes())
            self.assertEqual(stat.S_IMODE(output.stat().st_mode), 0o755)
            self.assertFalse(log.exists() and log.read_text(),
                             "an unsigned embed invented a signature")

    def test_embed_signs_with_the_current_xcode_identity(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            artifact = self.compile_fixture(root)
            env, output, log = self.make_layout(
                root, artifact, signing_allowed="YES", identity="FAKE-CODE-SIGN-IDENTITY")
            result = self.run_phase(env)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            calls = [[part for part in line.split("\t") if part]
                     for line in log.read_text().splitlines() if line]
            signs = [call for call in calls if "--sign" in call]
            self.assertEqual(len(signs), 1)
            self.assertEqual(signs[0][signs[0].index("--sign") + 1],
                             "FAKE-CODE-SIGN-IDENTITY")
            self.assertIn("--options", signs[0])
            self.assertIn("runtime", signs[0])
            self.assertEqual(signs[0][-1], str(output.resolve()))
            self.assertTrue(any("--verify" in call and call[-1] == str(output.resolve())
                                for call in calls))

    def test_embed_rejects_missing_or_wrong_minimum_artifact_without_effects(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            env, output, log = self.make_layout(root, None)
            result = self.run_phase(env)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("Cloud-staged Rust observation helper is missing", result.stderr)
            self.assertFalse(output.exists())

        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            artifact = self.compile_fixture(root, minimum_os="25.0")
            env, output, log = self.make_layout(root, artifact)
            result = self.run_phase(env)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("must target macOS 26.0", result.stderr)
            self.assertFalse(output.exists())

    def test_helper_check_requires_an_executable_not_a_shared_library(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            source = root / "library.c"
            source.write_text("int fixture(void) { return 0; }\n")
            library = root / "libfixture.dylib"
            subprocess.run(
                ["/usr/bin/xcrun", "clang", "-dynamiclib", "-arch", "arm64",
                 "-mmacosx-version-min=26.0", "-o", str(library), str(source)],
                check=True, capture_output=True, text=True, timeout=60)
            result = subprocess.run(
                ["/usr/bin/python3", str(CHECK_HELPER), str(library)],
                capture_output=True, text=True, timeout=60)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("not a Mach-O executable", result.stderr)


class SupportPhaseIntegrationTests(unittest.TestCase):
    def write(self, path, text, mode=0o644):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
        path.chmod(mode)
        return path

    def make_fixture(self, root):
        root = Path(root).resolve()
        repository = root / "repository"
        (repository / "rust").mkdir(parents=True)
        (repository / "rust/Cargo.toml").write_text("[workspace]\n")
        release = repository / "release"
        scripts = repository / "scripts/app"
        release.mkdir(parents=True)
        scripts.mkdir(parents=True)
        shutil.copy2(SUPPORT_PHASE, release / "assemble-support-app.sh")
        shutil.copy2(EMBED_PHASE, release / "embed-observe-helper.sh")
        for name in ("assemble-host-runtime.sh", "stage-ingress-bundle.sh",
                     "HostRuntime-Info.plist", "MuxHavenHost.plist"):
            shutil.copy2(ROOT / "scripts/app" / name, scripts / name)
        shutil.copy2(CHECK_HELPER, scripts / "check-observe-helper.py")
        self.write(scripts / "write-host-settings.py", '''\
import json
import pathlib
import sys
output = pathlib.Path(sys.argv[1])
output.write_text(json.dumps({
    "platform": "macos", "configuration": "release", "architecture": "arm64",
    "minimumOS": "26.0", "swiftLanguageVersion": "6",
    "toolchain": "Apple Swift fixture", "compilerFlags": [],
    "linkerFlags": [], "generatedInputs": [],
}) + "\\n")
''', 0o755)
        self.write(scripts / "host-build-manifest.py", '''\
import json
import pathlib
import sys
output = pathlib.Path(sys.argv[sys.argv.index("--output") + 1])
output.write_text(json.dumps({"schema": 1, "inputsSchema": 1, "key": "a" * 64}) + "\\n")
''', 0o755)
        artifact = SupportPhaseIntegrationTests.compile_helper(self, root)
        (repository / "build/rust-observe/cloud").mkdir(parents=True)
        shutil.copy2(artifact, repository / "build/rust-observe/cloud/muxhaven-observe")
        temporary = root / "target-temp"
        temporary.mkdir()
        install = root / "install-root"
        contents = install / "MuxHaven.app/Contents"
        (contents / "MacOS").mkdir(parents=True)
        (contents / "Helpers").mkdir()
        for relative in ("Contents/MacOS/muxhaven-host",
                         "Contents/Helpers/muxhaven-hook",
                         "Contents/Helpers/muxhaven-agent"):
            path = install / "MuxHaven.app" / relative
            path.write_bytes(b"#!/bin/sh\nexit 0\n")
            path.chmod(0o755)
        ingress = install / "MuxHaven.app/Contents/Resources/MuxHaven_MuxHavenIngress.bundle/Contents/Resources"
        ingress.mkdir(parents=True)
        (ingress / "ClaudeAgentOrchestrationPrompt.md").write_text("fixture prompt\n")
        env = {
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "SRCROOT": str(release),
            "TARGET_BUILD_DIR": str(install),
            "CONTENTS_FOLDER_PATH": "MuxHaven.app/Contents",
            "TARGET_TEMP_DIR": str(temporary),
            "CONFIGURATION": "Release",
            "MACOSX_DEPLOYMENT_TARGET": "26.0",
            "SWIFT_VERSION": "6.0",
            "ARCHS": "arm64",
            "CODE_SIGNING_ALLOWED": "NO",
            "EXPANDED_CODE_SIGN_IDENTITY": "",
            "ENABLE_HARDENED_RUNTIME": "YES",
        }
        return env, contents, artifact

    def compile_helper(self, directory):
        source = directory / "helper.c"
        source.write_text("int main(void) { return 0; }\n")
        helper = directory / "helper"
        subprocess.run(
            ["/usr/bin/xcrun", "clang", "-arch", "arm64",
             "-mmacosx-version-min=26.0", "-o", str(helper), str(source)],
            check=True, capture_output=True, text=True, timeout=60)
        return helper

    def test_support_phase_embeds_desktop_helper_after_support_app(self):
        with tempfile.TemporaryDirectory() as temporary:
            env, contents, artifact = self.make_fixture(temporary)
            result = subprocess.run(
                ["/bin/bash", str(Path(env["SRCROOT"]) / "assemble-support-app.sh")],
                capture_output=True, text=True, timeout=120, env=env)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            observer = contents / "Helpers/muxhaven-observe"
            self.assertEqual(observer.read_bytes(), artifact.read_bytes())
            support = contents / "Helpers/MuxHavenHostRuntime.app"
            self.assertTrue((support / "Contents/Resources/host-build.json").is_file())
            self.assertFalse((support / "Contents/Helpers/muxhaven-observe").exists(),
                             "the desktop observer entered the nested Host runtime")
            self.assertIn("Embedded %s" % observer, result.stdout)
            self.assertIn("Assembled %s" % support, result.stdout)


if __name__ == "__main__":
    unittest.main()
