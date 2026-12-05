import base64
import importlib.util
import io
import json
import os
from pathlib import Path
import plistlib
import re
import select
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock


ROOT = Path(__file__).resolve().parents[3]
SCRIPT = ROOT / "scripts/release/artifact.py"


def load_module():
    if not SCRIPT.is_file():
        raise AssertionError("Hosted release artifact helper is not implemented")
    spec = importlib.util.spec_from_file_location("release_artifact", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def build_env(commit="a" * 40):
    return {
        "GITHUB_ACTIONS": "true", "GITHUB_REPOSITORY": "bigtomcat6/muxhaven",
        "GITHUB_EVENT_NAME": "workflow_dispatch", "GITHUB_REF": "refs/heads/main",
        "GITHUB_RUN_ID": "12345", "GITHUB_RUN_ATTEMPT": "1",
        "MUXHAVEN_SOURCE_SHA": commit, "MUXHAVEN_RELEASE_TAG": "v0.1.21",
        "MUXHAVEN_RELEASE_VERSION": "0.1.21", "MUXHAVEN_BUILD_NUMBER": "60",
    }


def pem_key():
    begin = "-" * 5 + "BEGIN PRIVATE KEY" + "-" * 5
    end = "-" * 5 + "END PRIVATE KEY" + "-" * 5
    body = base64.b64encode(b"fixture private key bytes").decode("ascii")
    return (begin + "\n" + body + "\n" + end + "\n").encode("ascii")


class PinnedPluginTrustTests(unittest.TestCase):
    PIN_PATHS = ('Package.resolved', 'MuxHavenRelease.xcworkspace/xcshareddata/swiftpm/Package.resolved',
                 'release/MuxHaven.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved')
    EXPECTED = {'packageIdentity': 'swiftterm', 'targetName': 'SwiftTermBuildInfoPlugin',
                'fingerprint': '2f757cbc0ead70a690fcf8c9776a32ed679314f1'}

    def setUp(self):
        self.module = load_module()
        self.assertTrue(callable(getattr(self.module, 'trust_pinned_plugin', None)),
                        'Pinned plugin trust has not been implemented')

    def fixture(self, directory):
        repository, home = directory / 'repository', directory / 'home'
        home.mkdir()
        pins = {'version': 3, 'originHash': 'root-hash', 'pins': [
            {'identity': 'swiftterm', 'kind': 'remoteSourceControl',
             'location': 'https://github.com/bigtomcat6/SwiftTerm',
             'state': {'revision': self.EXPECTED['fingerprint']}},
            {'identity': 'other', 'kind': 'remoteSourceControl', 'location': 'https://github.com/example/other',
             'state': {'revision': 'a' * 40, 'version': '1.0.0'}}]}
        for relative in self.PIN_PATHS:
            path = repository / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(json.dumps(pins))
        return repository, home

    def trust_file(self, home):
        return home / 'Library/org.swift.swiftpm/security/plugins.json'

    def test_trusts_only_the_reviewed_plugin_and_keeps_fingerprint_validation_enabled(self):
        with tempfile.TemporaryDirectory() as temporary:
            repository, home = self.fixture(Path(temporary))
            self.module.trust_pinned_plugin(repository, home)
            path = self.trust_file(home)
            self.assertEqual(json.loads(path.read_text()), [self.EXPECTED])
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
            self.assertEqual({file.name for file in path.parent.iterdir()}, {'plugins.json'})

    def test_preserves_other_entries_and_is_idempotent_for_matching_fingerprint(self):
        with tempfile.TemporaryDirectory() as temporary:
            repository, home = self.fixture(Path(temporary))
            path = self.trust_file(home)
            path.parent.mkdir(parents=True)
            other = {'packageIdentity': 'other', 'targetName': 'OtherPlugin', 'fingerprint': 'a' * 40}
            path.write_text(json.dumps([other]))
            self.module.trust_pinned_plugin(repository, home)
            self.assertEqual(json.loads(path.read_text()), [other, self.EXPECTED])
            before, inode = path.read_bytes(), path.stat().st_ino
            self.module.trust_pinned_plugin(repository, home)
            self.assertEqual(path.read_bytes(), before)
            self.assertEqual(path.stat().st_ino, inode)

    def test_actual_committed_pins_are_accepted_with_a_temporary_home(self):
        with tempfile.TemporaryDirectory() as temporary:
            home = Path(temporary)
            self.module.trust_pinned_plugin(ROOT, home)
            self.assertEqual(json.loads(self.trust_file(home).read_text()), [self.EXPECTED])

    def test_root_workspace_and_project_pins_must_match_exact_remote_and_revision(self):
        for relative in self.PIN_PATHS:
            for mutation in ('revision', 'url', 'other_pin', 'duplicate', 'missing', 'schema', 'malformed'):
                with self.subTest(relative=relative, mutation=mutation), tempfile.TemporaryDirectory() as temporary:
                    repository, home = self.fixture(Path(temporary))
                    path = repository / relative
                    value = json.loads(path.read_text())
                    if mutation == 'revision':
                        value['pins'][0]['state']['revision'] = 'b' * 40
                    if mutation == 'url':
                        value['pins'][0]['location'] = 'https://github.com/migueldeicaza/SwiftTerm.git'
                    if mutation == 'other_pin':
                        value['pins'][1]['state']['revision'] = 'b' * 40
                    if mutation == 'duplicate':
                        value['pins'].append(value['pins'][0])
                    if mutation == 'missing':
                        value['pins'] = value['pins'][1:]
                    if mutation == 'schema':
                        value['version'] = True
                    path.write_text('{not-json' if mutation == 'malformed' else json.dumps(value))
                    with self.assertRaises(self.module.ReleaseError):
                        self.module.trust_pinned_plugin(repository, home)
                    self.assertEqual(list(home.iterdir()), [])

    def test_matching_pins_ignore_origin_hash_and_pin_order(self):
        with tempfile.TemporaryDirectory() as temporary:
            repository, home = self.fixture(Path(temporary))
            path = repository / self.PIN_PATHS[1]
            value = json.loads(path.read_text())
            value['originHash'] = 'different-workspace-origin'
            value['pins'].reverse()
            path.write_text(json.dumps(value))
            self.module.trust_pinned_plugin(repository, home)
            self.assertEqual(json.loads(self.trust_file(home).read_text()), [self.EXPECTED])

    def test_malformed_duplicate_or_conflicting_existing_trust_is_never_overwritten(self):
        conflicting = {**self.EXPECTED, 'fingerprint': 'b' * 40}
        for raw in ('{not-json', '{}', '[{}]', '[null]', json.dumps([conflicting]),
                    json.dumps([self.EXPECTED, self.EXPECTED])):
            with self.subTest(raw=raw), tempfile.TemporaryDirectory() as temporary:
                repository, home = self.fixture(Path(temporary))
                path = self.trust_file(home)
                path.parent.mkdir(parents=True)
                path.write_text(raw)
                with self.assertRaises(self.module.ReleaseError):
                    self.module.trust_pinned_plugin(repository, home)
                self.assertEqual(path.read_text(), raw)

    def test_trust_file_or_parent_symlink_is_refused_without_modifying_target(self):
        for component in ('Library', 'Library/org.swift.swiftpm', 'Library/org.swift.swiftpm/security',
                          'Library/org.swift.swiftpm/security/plugins.json'):
            with self.subTest(component=component), tempfile.TemporaryDirectory() as temporary:
                directory = Path(temporary)
                repository, home = self.fixture(directory)
                outside = directory / 'outside'
                if component.endswith('.json'):
                    outside.write_text('[]')
                else:
                    outside.mkdir()
                link = home / component
                link.parent.mkdir(parents=True, exist_ok=True)
                link.symlink_to(outside, target_is_directory=not component.endswith('.json'))
                with self.assertRaises(self.module.ReleaseError):
                    self.module.trust_pinned_plugin(repository, home)
                self.assertTrue(link.is_symlink())
                self.assertEqual(outside.read_text() if outside.is_file() else list(outside.iterdir()),
                                 '[]' if outside.is_file() else [])

    def test_symlink_or_missing_pin_is_refused_before_creating_trust_directories(self):
        for relative in self.PIN_PATHS:
            with self.subTest(relative=relative), tempfile.TemporaryDirectory() as temporary:
                directory = Path(temporary)
                repository, home = self.fixture(directory)
                path = repository / relative
                outside = directory / 'pins.json'
                path.rename(outside)
                with self.assertRaises(self.module.ReleaseError):
                    self.module.trust_pinned_plugin(repository, home)
                path.symlink_to(outside)
                with self.assertRaises(self.module.ReleaseError):
                    self.module.trust_pinned_plugin(repository, home)
                self.assertEqual(list(home.iterdir()), [])

    def test_nonregular_trust_file_is_refused_without_blocking(self):
        with tempfile.TemporaryDirectory() as temporary:
            repository, home = self.fixture(Path(temporary))
            path = self.trust_file(home)
            path.parent.mkdir(parents=True)
            os.mkfifo(path)
            code = ('import importlib.util,sys\n'
                    'from pathlib import Path\n'
                    's=importlib.util.spec_from_file_location("artifact",sys.argv[1]);m=importlib.util.module_from_spec(s);s.loader.exec_module(m)\n'
                    'print("READY",flush=True)\n'
                    'if sys.stdin.buffer.read(1)!=b"G": raise SystemExit(2)\n'
                    'try: m.trust_pinned_plugin(Path(sys.argv[2]),Path(sys.argv[3]))\n'
                    'except m.ReleaseError: raise SystemExit(0)\n'
                    'raise SystemExit(1)\n')
            with subprocess.Popen([sys.executable, '-c', code, str(SCRIPT), str(repository), str(home)],
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as process:
                try:
                    readable, _, _ = select.select([process.stdout], [], [], 10)
                    self.assertTrue(readable, 'FIFO fixture did not finish module initialization')
                    self.assertEqual(process.stdout.readline(), b'READY\n')
                    process.communicate(input=b'G', timeout=2)
                    self.assertEqual(process.returncode, 0)
                finally:
                    if process.poll() is None:
                        process.kill()
                        process.communicate()

    def test_cli_refuses_outside_github_before_writing_any_trust(self):
        with tempfile.TemporaryDirectory() as temporary:
            with mock.patch.dict(os.environ, {'GITHUB_ACTIONS': 'false'}), \
                    mock.patch.object(self.module.Path, 'home', return_value=Path(temporary)), \
                    mock.patch.object(self.module, 'trust_pinned_plugin') as trusted, \
                    mock.patch.object(self.module.sys, 'argv', ['artifact.py', 'trust-pinned-plugin']), \
                    mock.patch.object(self.module.sys, 'stderr', io.StringIO()) as error:
                self.assertNotEqual(self.module.main(), 0)
                self.assertIn('canonical hosted build', error.getvalue())
                trusted.assert_not_called()
            self.assertEqual(list(Path(temporary).iterdir()), [])


class SecretPreparationTests(unittest.TestCase):
    def test_raw_team_key_and_p12_are_written_as_private_files(self):
        module = load_module()
        pem = pem_key()
        env = {"DEVELOPER_ID_P12_BASE64": base64.b64encode(b"p12-fixture").decode("ascii"),
               "ASC_KEY_ID": "ABCDE12345",
               "ASC_ISSUER_ID": "11111111-1111-4111-8111-111111111111",
               "ASC_PRIVATE_KEY": pem.decode("ascii")}
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            module.prepare_secrets(directory, env)
            self.assertEqual((directory / "AuthKey.p8").read_bytes(), pem)
            self.assertEqual((directory / "signing.p12").read_bytes(), b"p12-fixture")
            self.assertEqual((directory / "AuthKey.p8").stat().st_mode & 0o777, 0o600)
            self.assertEqual((directory / "signing.p12").stat().st_mode & 0o777, 0o600)

    def test_malformed_base64_or_non_pem_key_is_rejected_without_partial_files(self):
        module = load_module()
        pem = pem_key().decode("ascii")
        env = {"DEVELOPER_ID_P12_BASE64": "cDEyLWZpeHR1cmU=", "ASC_KEY_ID": "ABCDE12345",
               "ASC_ISSUER_ID": "11111111-1111-4111-8111-111111111111",
               "ASC_PRIVATE_KEY": pem}
        for replacement in ("secret#not-base64", "", "not a pem", pem.replace("PRIVATE", "PRIVATF")):
            with self.subTest(replacement=replacement), tempfile.TemporaryDirectory() as temporary:
                directory = Path(temporary)
                with self.assertRaises(module.ReleaseError):
                    module.prepare_secrets(directory, {**env, "ASC_PRIVATE_KEY": replacement})
                self.assertEqual(list(directory.iterdir()), [])
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            with self.assertRaises(module.ReleaseError):
                module.prepare_secrets(directory, {**env, "DEVELOPER_ID_P12_BASE64": "secret#not-base64"})
            self.assertEqual(list(directory.iterdir()), [])

    def test_secret_preparation_cli_never_prints_encoded_or_decoded_secret(self):
        pem = pem_key()
        env = {**os.environ, "DEVELOPER_ID_P12_BASE64": "cDEyLWZpeHR1cmU=", "ASC_KEY_ID": "ABCDE12345",
               "ASC_ISSUER_ID": "11111111-1111-4111-8111-111111111111",
               "ASC_PRIVATE_KEY": pem.decode("ascii")}
        with tempfile.TemporaryDirectory() as temporary:
            result = subprocess.run(["python3", str(SCRIPT), "prepare-secrets", temporary],
                                    env=env, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertNotIn(pem.decode("ascii"), result.stdout + result.stderr)
        with tempfile.TemporaryDirectory() as temporary:
            result = subprocess.run(["python3", str(SCRIPT), "prepare-secrets", temporary],
                                    env={**env, "ASC_PRIVATE_KEY": pem.decode("ascii") + "SECRET-SENTINEL"},
                                    capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertNotIn("SECRET-SENTINEL", result.stdout + result.stderr)


class ArchivedHostPolicyTests(unittest.TestCase):
    def make_app(self, root):
        app = root / "MuxHaven.app"
        executables = ("Contents/MacOS/MuxHavenMac", "Contents/MacOS/muxhaven-host",
                       "Contents/Helpers/muxhaven-hook",
                       "Contents/Helpers/muxhaven-agent",
                       "Contents/Helpers/muxhaven-observe")
        for relative in (*executables, "Contents/Resources/AppIcon.icns"):
            path = app / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"fixture")
        (app / "Contents/Resources/MuxHaven_MuxHavenMac.bundle").mkdir()
        prompt = (app / "Contents/Resources/MuxHaven_MuxHavenIngress.bundle" /
                  "Contents/Resources/ClaudeAgentOrchestrationPrompt.md")
        prompt.parent.mkdir(parents=True)
        prompt.write_text("fixture prompt\n")
        receipt = {"schema": 2, "repository": "bigtomcat6/muxhaven", "commit": "a" * 40,
                   "tag": "v0.1.21", "version": "0.1.21", "build": "60",
                   "run_id": 12345, "run_attempt": 1, "ref": "refs/heads/main"}
        (app / "Contents/Resources/release-source.json").write_text(json.dumps(receipt))
        info = {"CFBundleIdentifier": "org.muxhaven.local.app", "CFBundleExecutable": "MuxHavenMac",
                "LSMinimumSystemVersion": "26.0", "CFBundleShortVersionString": "0.1.21",
                "CFBundleVersion": "60"}
        (app / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
        agent = app / "Contents/Library/LaunchAgents/MuxHavenHost.plist"
        agent.parent.mkdir(parents=True)
        configuration = {"Label": "org.muxhaven.local.app.host", "ProcessType": "Interactive",
                         "BundleProgram": "Contents/MacOS/muxhaven-host",
                         "ProgramArguments": ["muxhaven-host", "--namespace", "org.muxhaven.local.app"]}
        agent.write_bytes(plistlib.dumps(configuration))
        runtime = app / "Contents/Helpers/MuxHavenHostRuntime.app"
        runtime_executables = ("Contents/Helpers/MuxHavenHostRuntime.app/Contents/MacOS/muxhaven-host",
                               "Contents/Helpers/MuxHavenHostRuntime.app/Contents/Helpers/muxhaven-hook",
                               "Contents/Helpers/MuxHavenHostRuntime.app/Contents/Helpers/muxhaven-agent")
        for relative in runtime_executables:
            path = app / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"fixture")
        runtime_prompt = (runtime / "Contents/Resources/MuxHaven_MuxHavenIngress.bundle" /
                          "Contents/Resources/ClaudeAgentOrchestrationPrompt.md")
        runtime_prompt.parent.mkdir(parents=True)
        runtime_prompt.write_text("fixture prompt\n")
        runtime_info = {"CFBundleIdentifier": "org.muxhaven.local.app.hostruntime." + "a" * 64,
                        "CFBundleExecutable": "muxhaven-host", "CFBundlePackageType": "APPL",
                        "LSMinimumSystemVersion": "26.0",
                        "MuxHavenDeploymentNamespace": "org.muxhaven.local.app"}
        (runtime / "Contents/Info.plist").write_bytes(plistlib.dumps(runtime_info))
        (runtime / "Contents/Resources").mkdir(parents=True, exist_ok=True)
        (runtime / "Contents/Resources/host-build.json").write_text(json.dumps(
            {"schema": 1, "inputsSchema": 1, "key": "a" * 64}))
        runtime_agent_dir = runtime / "Contents/Library/LaunchAgents"
        runtime_agent_dir.mkdir(parents=True)
        runtime_agent = runtime_agent_dir / ("org.muxhaven.local.app.host." + "a" * 64 + ".plist")
        runtime_agent.write_bytes(plistlib.dumps({
            "Label": "org.muxhaven.local.app.host." + "a" * 64,
            "BundleProgram": "Contents/MacOS/muxhaven-host",
            "ProgramArguments": ["muxhaven-host", "--namespace", "org.muxhaven.local.app"],
        }))
        return app, executables + runtime_executables

    def inspect(self, module, app, executables):
        expected = {str(app / relative) for relative in executables}

        def apple_tool(*arguments):
            if arguments[:2] == ("/usr/bin/file", "-b"):
                return ("Mach-O executable" if arguments[2] in expected else "data")
            if arguments[:2] == ("/usr/bin/lipo", "-archs"):
                return "arm64"
            if arguments[:2] == ("/usr/bin/otool", "-l"):
                return "platform MACOS\nminos 26.0\n"
            if arguments[:2] == ("/usr/bin/otool", "-L"):
                return "fixture:\n\t/usr/lib/libSystem.B.dylib (compatibility version 1.0.0)\n"
            raise AssertionError("Unexpected Apple inspection request")

        with mock.patch.object(module, "run_tool", side_effect=apple_tool):
            module.inspect_app(app, build_env(), "a" * 40, distribution=True)

    def test_archive_refuses_linked_app_ancestors_before_probing_the_ingress_prompt(self):
        module = load_module()
        support = "Contents/Helpers/MuxHavenHostRuntime.app"
        for owner, prefix, relative in (
            ("MuxHaven.app", "", "Contents"),
            ("MuxHaven.app", "", "Contents/Resources"),
            ("Host support app", support, "Contents/Helpers"),
            ("Host support app", support, support),
            ("Host support app", support, support + "/Contents"),
            ("Host support app", support, support + "/Contents/Resources"),
        ):
            with self.subTest(relative=relative), tempfile.TemporaryDirectory() as temporary:
                app, executables = self.make_app(Path(temporary))
                subject = app / relative
                target = subject.with_name(subject.name + ".symlink-target")
                subject.rename(target)
                subject.symlink_to(target.name)
                prompt = (app / prefix / "Contents/Resources/MuxHaven_MuxHavenIngress.bundle" /
                          "Contents/Resources/ClaudeAgentOrchestrationPrompt.md")
                original_stat = Path.stat
                probes = []

                def record_stat(path, *args, **kwargs):
                    if path == prompt:
                        probes.append(kwargs.get("follow_symlinks", True))
                    return original_stat(path, *args, **kwargs)

                diagnostic = rf"{re.escape(owner)} Ingress.*{re.escape(relative)}"
                with mock.patch.object(Path, "stat", record_stat), \
                        self.assertRaisesRegex(module.ReleaseError, diagnostic):
                    self.inspect(module, app, executables)
                self.assertEqual(probes, [], "Ingress prompt was probed through a linked directory")

    def test_archive_reports_the_missing_prompt_in_each_ingress_bundle(self):
        module = load_module()
        for owner, prefix in (("MuxHaven.app", ""),
                              ("Host support app", "Contents/Helpers/MuxHavenHostRuntime.app")):
            with self.subTest(owner=owner), tempfile.TemporaryDirectory() as temporary:
                app, executables = self.make_app(Path(temporary))
                (app / prefix / "Contents/Resources/MuxHaven_MuxHavenIngress.bundle" /
                 "Contents/Resources/ClaudeAgentOrchestrationPrompt.md").unlink()
                with self.assertRaisesRegex(module.ReleaseError, "Ingress requires a regular orchestration prompt"):
                    self.inspect(module, app, executables)

    def test_archive_refuses_symlinks_inside_both_ingress_bundles(self):
        module = load_module()
        bundles = {
            "desktop": "Contents/Resources/MuxHaven_MuxHavenIngress.bundle",
            "support": ("Contents/Helpers/MuxHavenHostRuntime.app/Contents/Resources/"
                        "MuxHaven_MuxHavenIngress.bundle"),
        }
        entries = {
            "bundle": "",
            "Contents": "Contents",
            "Resources": "Contents/Resources",
            "prompt": "Contents/Resources/ClaudeAgentOrchestrationPrompt.md",
        }
        for owner, relative in bundles.items():
            for entry, suffix in entries.items():
                with self.subTest(owner=owner, entry=entry), \
                        tempfile.TemporaryDirectory() as temporary:
                    app, executables = self.make_app(Path(temporary))
                    bundle = app / relative
                    subject = bundle / suffix if suffix else bundle
                    target = subject.with_name(subject.name + ".symlink-target")
                    subject.rename(target)
                    subject.symlink_to(target)
                    with self.assertRaisesRegex(module.ReleaseError, "Ingress"):
                        self.inspect(module, app, executables)

    def test_archive_refuses_other_symlinks_inside_both_ingress_bundles(self):
        module = load_module()
        for relative in ("Contents/Resources/MuxHaven_MuxHavenIngress.bundle",
                         "Contents/Helpers/MuxHavenHostRuntime.app/Contents/Resources/"
                         "MuxHaven_MuxHavenIngress.bundle"):
            with self.subTest(relative=relative), tempfile.TemporaryDirectory() as temporary:
                app, executables = self.make_app(Path(temporary))
                alias = app / relative / "Contents/Resources/prompt-alias.md"
                alias.symlink_to("ClaudeAgentOrchestrationPrompt.md")
                with self.assertRaisesRegex(module.ReleaseError, "Ingress"):
                    self.inspect(module, app, executables)

    def test_archive_refuses_an_ambiguous_flat_prompt_in_both_ingress_bundles(self):
        module = load_module()
        for relative in ("Contents/Resources/MuxHaven_MuxHavenIngress.bundle",
                         "Contents/Helpers/MuxHavenHostRuntime.app/Contents/Resources/"
                         "MuxHaven_MuxHavenIngress.bundle"):
            with self.subTest(relative=relative), tempfile.TemporaryDirectory() as temporary:
                app, executables = self.make_app(Path(temporary))
                (app / relative / "ClaudeAgentOrchestrationPrompt.md").write_text("flat prompt\n")
                with self.assertRaisesRegex(module.ReleaseError, "Ingress"):
                    self.inspect(module, app, executables)

    def test_archive_still_allows_an_unrelated_internal_app_symlink(self):
        module = load_module()
        with tempfile.TemporaryDirectory() as temporary:
            app, executables = self.make_app(Path(temporary))
            (app / "Contents/Resources/AppIcon-alias.icns").symlink_to("AppIcon.icns")
            self.inspect(module, app, executables)

    def test_archive_refuses_an_unsupported_ingress_entry(self):
        module = load_module()
        for relative in ("Contents/Resources/MuxHaven_MuxHavenIngress.bundle",
                         "Contents/Helpers/MuxHavenHostRuntime.app/Contents/Resources/"
                         "MuxHaven_MuxHavenIngress.bundle"):
            with self.subTest(relative=relative), tempfile.TemporaryDirectory() as temporary:
                app, executables = self.make_app(Path(temporary))
                os.mkfifo(app / relative / "Contents/Resources/unexpected-entry")
                with self.assertRaisesRegex(module.ReleaseError, "unsupported"):
                    self.inspect(module, app, executables)

    def test_archive_refuses_a_background_or_unspecified_terminal_host_policy(self):
        module = load_module()
        with tempfile.TemporaryDirectory() as temporary:
            app, executables = self.make_app(Path(temporary))
            agent = app / "Contents/Library/LaunchAgents/MuxHavenHost.plist"
            configuration = plistlib.loads(agent.read_bytes())

            self.inspect(module, app, executables)
            for policy in ("Background", "Standard", None):
                invalid = dict(configuration)
                if policy is None:
                    invalid.pop("ProcessType")
                else:
                    invalid["ProcessType"] = policy
                agent.write_bytes(plistlib.dumps(invalid))
                with self.subTest(policy=policy), self.assertRaisesRegex(module.ReleaseError, "interactive"):
                    self.inspect(module, app, executables)


class HostedInputTests(unittest.TestCase):
    def test_only_xcode_27_2_build_27b52_and_macos_27_are_allowed(self):
        module = load_module()
        module.validate_toolchain("Xcode 27.2\nBuild version 27B52\n", "27.0.1")
        for xcode, macos in [("Xcode 26.3\nBuild version 17C529\n", "27.0.1"),
                             ("Xcode 27.1\nBuild version 27A9275\n", "27.0.1"),
                             ("Xcode 27.2\nBuild version 27B53\n", "27.0.1"),
                             ("Xcode 27.2\nBuild version 27B52\n", "26.7.2"),
                             ("Xcode 27.2\nBuild version 27B52\n", "15.7")]:
            with self.assertRaises(module.ReleaseError):
                module.validate_toolchain(xcode, macos)

    def test_hosted_environment_requires_canonical_repo_main_run_and_versions(self):
        module = load_module()
        identity = module.validate_environment(build_env(), "a" * 40)
        self.assertEqual((identity["version"], identity["build"]), ("0.1.21", "60"))
        for key, value in [
            ("GITHUB_ACTIONS", "false"), ("GITHUB_REPOSITORY", "fork/muxhaven"),
            ("GITHUB_EVENT_NAME", "push"), ("GITHUB_REF", "refs/heads/feature"),
            ("GITHUB_RUN_ID", "0"), ("GITHUB_RUN_ATTEMPT", ""),
            ("MUXHAVEN_SOURCE_SHA", "b" * 40), ("MUXHAVEN_SOURCE_SHA", "main"),
            ("MUXHAVEN_RELEASE_TAG", "v0.2.0"), ("MUXHAVEN_RELEASE_TAG", "v0.1.01"),
            ("MUXHAVEN_RELEASE_VERSION", "0.1.20"), ("MUXHAVEN_BUILD_NUMBER", "59"),
            ("MUXHAVEN_BUILD_NUMBER", "060"),
        ]:
            with self.subTest(key=key, value=value), self.assertRaises(module.ReleaseError):
                module.validate_environment({**build_env(), key: value}, "a" * 40)
        with self.assertRaises(module.ReleaseError):
            module.validate_environment(build_env(), "b" * 40)

    def test_source_receipt_must_match_hosted_source_and_run(self):
        module = load_module()
        with tempfile.TemporaryDirectory() as temporary:
            app = Path(temporary)
            resources = app / "Contents/Resources"
            resources.mkdir(parents=True)
            receipt = {"schema": 2, "repository": "bigtomcat6/muxhaven", "commit": "a" * 40,
                       "tag": "v0.1.21", "version": "0.1.21", "build": "60",
                       "run_id": 12345, "run_attempt": 1, "ref": "refs/heads/main"}
            path = resources / "release-source.json"
            path.write_text(json.dumps(receipt))
            module.validate_source_receipt(app, build_env(), "a" * 40)
            for key in receipt:
                if key == "schema":
                    continue
                path.write_text(json.dumps({**receipt, key: "wrong-source"}))
                with self.subTest(key=key), self.assertRaises(module.ReleaseError):
                    module.validate_source_receipt(app, build_env(), "a" * 40)

    def test_archive_build_phase_runs_real_source_verification_from_unrelated_directory(self):
        project = (ROOT / 'release/MuxHaven.xcodeproj/project.pbxproj').read_text()
        phase = re.search(r'name = "Record verified Cloud archive source";(.*?)^\t\t\};',
                          project, re.DOTALL | re.MULTILINE)
        self.assertIsNotNone(phase)
        command = json.loads(re.search(r'shellScript = ("(?:\\.|[^"\\])*");', phase[1])[1])
        source = (ROOT / 'release/project.yml').read_text()
        yaml_command = re.search(r'- name: Record verified Cloud archive source\n\s+script: (.+)', source)[1]
        self.assertEqual(command, yaml_command)
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            repository = directory / 'repository with spaces'
            repository.mkdir()
            subprocess.run(['/usr/bin/git', 'init', '--quiet', str(repository)], check=True)
            subprocess.run(['/usr/bin/git', '-C', str(repository), '-c', 'user.name=Release Test',
                            '-c', 'user.email=release-test@example.invalid', '-c', 'commit.gpgsign=false',
                            'commit', '--quiet', '--allow-empty', '-m', 'test(source): source fixture'], check=True)
            head = subprocess.check_output(['/usr/bin/git', '-C', str(repository), 'rev-parse', 'HEAD'], text=True).strip()
            source_root = repository / 'release source with spaces'
            source_root.mkdir()
            shutil.copyfile(ROOT / 'release/write-source-provenance.py', source_root / 'write-source-provenance.py')
            products, cwd = directory / 'archive products', directory / 'unrelated working directory'
            cwd.mkdir()
            env = {'PATH': os.defpath, **build_env(head), 'GITHUB_WORKSPACE': str(repository),
                   'SRCROOT': str(source_root),
                   'TARGET_BUILD_DIR': str(products),
                   'UNLOCALIZED_RESOURCES_FOLDER_PATH': 'MuxHaven.app/Contents/Resources'}
            result = subprocess.run(['/bin/sh', '-c', command], cwd=cwd, env=env,
                                    capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stderr)
            receipt = products / 'MuxHaven.app/Contents/Resources/release-source.json'
            self.assertEqual(json.loads(receipt.read_text()), {
                'schema': 2, 'repository': 'bigtomcat6/muxhaven', 'commit': head,
                'tag': 'v0.1.21', 'version': '0.1.21', 'build': '60',
                'run_id': 12345, 'run_attempt': 1, 'ref': 'refs/heads/main',
            })

    def test_macho_rejects_extra_architecture_old_os_or_external_library(self):
        module = load_module()
        commands = "    cmd LC_BUILD_VERSION\n platform 1\n minos 26.0\n"
        libraries = ("MuxHavenMac:\n\t/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit "
                     "(compatibility version 1.0.0)\n")
        module.validate_macho_metadata("arm64", commands, libraries)
        for architecture, load_commands, dependencies in [
            ("arm64 x86_64", commands, libraries),
            ("arm64", commands.replace("26.0", "14.0"), libraries),
            ("arm64", commands, libraries + "\t/opt/homebrew/lib/libbad.dylib (compatibility version 1.0.0)\n"),
        ]:
            with self.assertRaises(module.ReleaseError):
                module.validate_macho_metadata(architecture, load_commands, dependencies)

    def test_distribution_info_requires_decimal_version_build_and_minimum_os(self):
        module = load_module()
        info = {"CFBundleIdentifier": "org.muxhaven.local.app", "CFBundleExecutable": "MuxHavenMac",
                "LSMinimumSystemVersion": "26.0", "CFBundleShortVersionString": "0.1.21",
                "CFBundleVersion": "60"}
        module.validate_bundle_info(info, module.validate_environment(build_env(), "a" * 40),
                                    distribution=True)
        for key, value in [("CFBundleShortVersionString", "0.1.22"),
                           ("CFBundleVersion", "59"), ("CFBundleVersion", 60),
                           ("LSMinimumSystemVersion", "14.0"),
                           ("CFBundleIdentifier", "com.other.app")]:
            with self.subTest(key=key), self.assertRaises(module.ReleaseError):
                module.validate_bundle_info({**info, key: value},
                                            module.validate_environment(build_env(), "a" * 40),
                                            distribution=True)

    def test_notarization_requires_explicit_accepted_status_and_submission_id(self):
        module = load_module()
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "notary-result.json"
            path.write_text('{"id":"33333333-3333-4333-8333-333333333333","status":"Accepted"}')
            self.assertEqual(module.accepted_notary_result(path), "33333333-3333-4333-8333-333333333333")
            for value in [{"id": "33333333-3333-4333-8333-333333333333", "status": "Invalid"},
                          {"id": "33333333-3333-4333-8333-333333333333", "status": "In Progress"},
                          {"status": "Accepted"}, {"id": "bad", "status": "Accepted"}]:
                path.write_text(json.dumps(value))
                with self.assertRaises(module.ReleaseError):
                    module.accepted_notary_result(path)

    def test_manifest_binds_hosted_run_ref_versions_and_final_bytes(self):
        module = load_module()
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            (directory / "MuxHaven-0.1.21-macOS-arm64.dmg").write_bytes(b"signed dmg fixture\n")
            manifest = module.write_manifest(
                directory, build_env(), "a" * 40,
                "33333333-3333-4333-8333-333333333333",
                "44444444-4444-4444-8444-444444444444")
            self.assertEqual(manifest["tag"], "v0.1.21")
            self.assertEqual(manifest["version"], "0.1.21")
            self.assertEqual(manifest["build"], "60")
            self.assertEqual(manifest["run_id"], 12345)
            self.assertEqual(manifest["run_attempt"], 1)
            self.assertEqual(manifest["ref"], "refs/heads/main")
            self.assertEqual(manifest["team_id"], "XD63JV858G")
            self.assertEqual(manifest["min_macos"], "26.0")
            self.assertEqual(manifest["architecture"], "arm64")
            self.assertEqual(manifest["dmg"]["size"], 19)
            self.assertEqual((directory / "SHA256SUMS").read_text(),
                             manifest["dmg"]["sha256"] + "  MuxHaven-0.1.21-macOS-arm64.dmg\n")
            (directory / "MuxHaven-0.1.21-macOS-arm64.dmg").write_bytes(b"changed after approval")
            with self.assertRaises(module.ReleaseError):
                module.validate_assets(directory, build_env(), "a" * 40)


if __name__ == '__main__':
    unittest.main()
