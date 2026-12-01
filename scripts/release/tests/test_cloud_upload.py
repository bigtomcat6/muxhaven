import importlib.util
import hashlib
import base64
import json
import io
import os
import plistlib
from pathlib import Path
import re
import select
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock


ROOT = Path(__file__).resolve().parents[3]
SCRIPT = ROOT / "scripts/release/cloud-upload.py"


def load_module():
    if not SCRIPT.is_file():
        raise AssertionError("Cloud release validation/uploader is not implemented")
    spec = importlib.util.spec_from_file_location("cloud_upload", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def cloud_env():
    return {
        "CI_XCODE_CLOUD": "TRUE", "CI": "TRUE", "CI_TEAM_ID": "1295ac53-300c-466c-9a88-829422a421c6",
        "CI_PRODUCT_PLATFORM": "macOS", "CI_XCODE_SCHEME": "MuxHavenRelease",
        "CI_START_CONDITION": "manual", "CI_TAG": "v0.1.0",
        "CI_GIT_REF": "refs/tags/v0.1.0", "CI_COMMIT": "a" * 40,
        "CI_BUILD_ID": "11111111-1111-4111-8111-111111111111",
        "CI_WORKFLOW_ID": "22222222-2222-4222-8222-222222222222",
        "CI_BUILD_NUMBER": "1", "CI_XCODEBUILD_ACTION": "archive",
        "CI_XCODEBUILD_EXIT_CODE": "0",
    }


class PreflightEnvironmentTests(unittest.TestCase):
    def test_candidate_build_requires_manual_preflight_scheme_and_actual_head(self):
        module = load_module()
        env = cloud_env()
        env.update(CI_XCODE_SCHEME='MuxHavenRelease', CI_TAG='',
                   CI_GIT_REF='refs/heads/release-candidates/123-1', CI_XCODEBUILD_ACTION='build')
        self.assertEqual(module.validate_environment(env, 'a' * 40, preflight=True)['commit'], 'a' * 40)
        for field, value in [('CI_GIT_REF', 'refs/heads/main'), ('CI_START_CONDITION', 'branch_changes'),
                             ('CI_TAG', 'v0.1.0'), ('CI_COMMIT', 'b' * 40), ('CI_XCODEBUILD_ACTION', 'archive')]:
            with self.subTest(field=field), self.assertRaises(module.ReleaseError):
                module.validate_environment(dict(env, **{field: value}), 'a' * 40, preflight=True)

    def test_candidate_cannot_enter_distribution_packaging(self):
        module = load_module()
        env = cloud_env()
        env.update(CI_XCODE_SCHEME='MuxHavenRelease', CI_TAG='', CI_GIT_REF='refs/heads/release-candidates/123-1')
        with self.assertRaises(module.ReleaseError): module.validate_environment(env, 'a' * 40, archive=True)

    def test_distribution_requires_owned_schema_two_proof_identity(self):
        module = load_module()
        github = ReservedDraft()
        state = dict(schema=2, repository='bigtomcat6/muxhaven', release_id=5, source_sha='a' * 40,
                     tag='v0.1.0', workflow_id=cloud_env()['CI_WORKFLOW_ID'], preflight_check_id=9,
                     preflight_workflow_id='44444444-4444-4444-8444-444444444444')
        def body(value):
            return '<!-- muxhaven-release-reservation:' + json.dumps(value) + ' -->'
        github.draft['body'] = body(state)
        self.assertEqual(module.distribution_reservation(cloud_env(), 'a' * 40, github)['preflight_check_id'], 9)
        for field, value in [('schema', 1), ('source_sha', 'b' * 40), ('release_id', 6),
                             ('preflight_check_id', None), ('workflow_id', 'foreign')]:
            github.draft['body'] = body(dict(state, **{field: value}))
            with self.subTest(field=field), self.assertRaises(module.ReleaseError):
                module.distribution_reservation(cloud_env(), 'a' * 40, github)
        self.assertEqual(github.uploaded_bytes, {})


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
                    if mutation == 'revision': value['pins'][0]['state']['revision'] = 'b' * 40
                    if mutation == 'url': value['pins'][0]['location'] = 'https://github.com/migueldeicaza/SwiftTerm.git'
                    if mutation == 'other_pin': value['pins'][1]['state']['revision'] = 'b' * 40
                    if mutation == 'duplicate': value['pins'].append(value['pins'][0])
                    if mutation == 'missing': value['pins'] = value['pins'][1:]
                    if mutation == 'schema': value['version'] = True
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
                    's=importlib.util.spec_from_file_location("cloud",sys.argv[1]);m=importlib.util.module_from_spec(s);s.loader.exec_module(m)\n'
                    'print("READY",flush=True)\n'
                    'if sys.stdin.buffer.read(1)!=b"G": raise SystemExit(2)\n'
                    'try: m.trust_pinned_plugin(Path(sys.argv[2]),Path(sys.argv[3]))\n'
                    'except m.ReleaseError: raise SystemExit(0)\n'
                    'raise SystemExit(1)\n')
            with subprocess.Popen([sys.executable, '-c', code, str(SCRIPT), str(repository), str(home)],
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as process:
                try:
                    # Bound interpreter/import setup separately; the FIFO refusal
                    # still has the original two-second operation deadline.
                    readable, _, _ = select.select([process.stdout], [], [], 10)
                    self.assertTrue(readable, 'FIFO fixture did not finish module initialization')
                    self.assertEqual(process.stdout.readline(), b'READY\n')
                    process.communicate(input=b'G', timeout=2)
                    self.assertEqual(process.returncode, 0)
                finally:
                    if process.poll() is None:
                        process.kill()
                        process.communicate()

    def test_cli_refuses_outside_cloud_before_writing_any_trust(self):
        with tempfile.TemporaryDirectory() as temporary:
            with mock.patch.dict(os.environ, {'CI_XCODE_CLOUD': 'FALSE'}), \
                    mock.patch.object(self.module, 'checked_head', return_value='a' * 40), \
                    mock.patch.object(self.module.Path, 'home', return_value=Path(temporary)), \
                    mock.patch.object(self.module, 'trust_pinned_plugin') as trusted, \
                    mock.patch.object(self.module.sys, 'argv', ['cloud-upload.py', 'trust-pinned-plugin']), \
                    mock.patch.object(self.module.sys, 'stderr', io.StringIO()) as error:
                self.assertNotEqual(self.module.main(), 0)
                self.assertIn('only in Xcode Cloud', error.getvalue())
                trusted.assert_not_called()
            self.assertEqual(list(Path(temporary).iterdir()), [])


class ArchivedHostPolicyTests(unittest.TestCase):
    def test_archive_refuses_a_background_or_unspecified_terminal_host_policy(self):
        module = load_module()
        env = cloud_env()
        with tempfile.TemporaryDirectory() as temporary:
            app = Path(temporary) / "MuxHaven.app"
            executables = ("Contents/MacOS/MuxHavenMac", "Contents/MacOS/muxhaven-host",
                           "Contents/Helpers/muxhaven-hook", "Contents/Helpers/muxhaven-observe")
            for relative in (*executables, "Contents/Resources/AppIcon.icns"):
                path = app / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(b"fixture")
            (app / "Contents/Resources/MuxHaven_MuxHavenMac.bundle").mkdir()
            receipt = {"schema": 1, "commit": "a" * 40, "tag": "v0.1.0",
                       "build_id": env["CI_BUILD_ID"], "workflow_id": env["CI_WORKFLOW_ID"]}
            (app / "Contents/Resources/release-source.json").write_text(json.dumps(receipt))
            info = {"CFBundleIdentifier": "org.muxhaven.local.app", "CFBundleExecutable": "MuxHavenMac",
                    "LSMinimumSystemVersion": "26.0", "CFBundleShortVersionString": "0.1.0", "CFBundleVersion": "1"}
            (app / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
            agent = app / "Contents/Library/LaunchAgents/MuxHavenHost.plist"
            agent.parent.mkdir(parents=True)
            configuration = {"Label": "org.muxhaven.local.app.host", "ProcessType": "Interactive",
                             "BundleProgram": "Contents/MacOS/muxhaven-host",
                             "ProgramArguments": ["muxhaven-host", "--namespace", "org.muxhaven.local.app"]}
            agent.write_bytes(plistlib.dumps(configuration))
            runtime = app / "Contents/Helpers/MuxHavenHostRuntime.app"
            runtime_executables = ("Contents/Helpers/MuxHavenHostRuntime.app/Contents/MacOS/muxhaven-host",
                                   "Contents/Helpers/MuxHavenHostRuntime.app/Contents/Helpers/muxhaven-hook")
            for relative in runtime_executables:
                path = app / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(b"fixture")
            runtime_info = {"CFBundleIdentifier": "org.muxhaven.local.app.hostruntime." + "a" * 64,
                            "CFBundleExecutable": "muxhaven-host", "CFBundlePackageType": "APPL",
                            "LSMinimumSystemVersion": "26.0",
                            "MuxHavenDeploymentNamespace": "org.muxhaven.local.app"}
            (runtime / "Contents/Info.plist").write_bytes(plistlib.dumps(runtime_info))
            (runtime / "Contents/Resources").mkdir(parents=True)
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

            def apple_tool(*arguments):
                if arguments[:2] == ("/usr/bin/file", "-b"):
                    return ("Mach-O executable"
                            if arguments[2] in {str(app / p) for p in executables + runtime_executables}
                            else "data")
                if arguments[:2] == ("/usr/bin/lipo", "-archs"):
                    return "arm64"
                if arguments[:2] == ("/usr/bin/otool", "-l"):
                    return "platform MACOS\nminos 26.0\n"
                if arguments[:2] == ("/usr/bin/otool", "-L"):
                    return "fixture:\n\t/usr/lib/libSystem.B.dylib (compatibility version 1.0.0)\n"
                raise AssertionError("Unexpected Apple inspection request")

            # Only external Apple binary inspectors are doubled; the archive
            # traversal and actual packaged plist reads execute unchanged.
            with mock.patch.object(module, "run_tool", side_effect=apple_tool):
                module.inspect_app(app, env, "a" * 40, distribution=True)
                for policy in ("Background", "Standard", None):
                    invalid = dict(configuration)
                    if policy is None:
                        invalid.pop("ProcessType")
                    else:
                        invalid["ProcessType"] = policy
                    agent.write_bytes(plistlib.dumps(invalid))
                    with self.subTest(policy=policy), self.assertRaisesRegex(module.ReleaseError, "interactive"):
                        module.inspect_app(app, env, "a" * 40, distribution=True)


class CloudInputTests(unittest.TestCase):
    def test_cloud_base64_key_is_decoded_into_private_p8_file(self):
        module = load_module()
        self.assertTrue(callable(getattr(module, "prepare_secrets", None)), "Cloud secret preparation is not implemented")
        pem = b"-----BEGIN PRIVATE KEY-----\nZml4dHVyZS1rZXk=\n-----END PRIVATE KEY-----\n"
        env = {"DEVELOPER_ID_P12_BASE64": "cDEyLWZpeHR1cmU=", "ASC_KEY_ID": "ABCDE12345",
               "ASC_ISSUER_ID": "11111111-1111-4111-8111-111111111111",
               "ASC_PRIVATE_KEY_BASE64": base64.b64encode(pem).decode("ascii")}
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            module.prepare_secrets(directory, env)
            self.assertEqual((directory / "AuthKey.p8").read_bytes(), pem)
            self.assertEqual((directory / "signing.p12").read_bytes(), b"p12-fixture")
            self.assertEqual((directory / "AuthKey.p8").stat().st_mode & 0o777, 0o600)

    def test_malformed_base64_or_non_pem_key_is_rejected_without_partial_files(self):
        module = load_module()
        self.assertTrue(callable(getattr(module, "prepare_secrets", None)), "Cloud secret preparation is not implemented")
        env = {"DEVELOPER_ID_P12_BASE64": "cDEyLWZpeHR1cmU=", "ASC_KEY_ID": "ABCDE12345",
               "ASC_ISSUER_ID": "11111111-1111-4111-8111-111111111111",
               "ASC_PRIVATE_KEY": "RAW-KEY-MUST-NOT-BE-A-FALLBACK"}
        for encoded in ("secret#not-base64", "c2VjcmV0LW5vdC1wZW0=", "", "c2VjcmV0\n"):
            with self.subTest(encoded=encoded), tempfile.TemporaryDirectory() as temporary:
                directory = Path(temporary)
                with self.assertRaises(module.ReleaseError):
                    module.prepare_secrets(directory, {**env, "ASC_PRIVATE_KEY_BASE64": encoded})
                self.assertEqual(list(directory.iterdir()), [])

    def test_secret_preparation_cli_never_prints_encoded_or_decoded_secret(self):
        pem = b"-----BEGIN PRIVATE KEY-----\nS0VZLVZBTFVFLU1VU1QtTkVWRVItTE9H\n-----END PRIVATE KEY-----\n"
        encoded = base64.b64encode(pem).decode("ascii")
        env = {**os.environ, "DEVELOPER_ID_P12_BASE64": "cDEyLWZpeHR1cmU=", "ASC_KEY_ID": "ABCDE12345",
               "ASC_ISSUER_ID": "11111111-1111-4111-8111-111111111111", "ASC_PRIVATE_KEY_BASE64": encoded}
        with tempfile.TemporaryDirectory() as temporary:
            result = subprocess.run(["python3", str(SCRIPT), "prepare-secrets", temporary],
                                    env=env, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertNotIn(encoded, result.stdout + result.stderr)
            self.assertNotIn(pem.decode("ascii"), result.stdout + result.stderr)
        with tempfile.TemporaryDirectory() as temporary:
            result = subprocess.run(["python3", str(SCRIPT), "prepare-secrets", temporary],
                                    env={**env, "ASC_PRIVATE_KEY_BASE64": encoded + "#SECRET-SENTINEL"},
                                    capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertNotIn(encoded, result.stdout + result.stderr)
            self.assertNotIn("SECRET-SENTINEL", result.stdout + result.stderr)

    def test_exact_source_tag_and_personal_team_are_required(self):
        module = load_module()
        env = cloud_env()
        self.assertEqual(module.validate_environment(env, "a" * 40, archive=True)["version"], "0.1.0")
        for key, value in [
            ("CI_XCODE_CLOUD", "FALSE"), ("CI_START_CONDITION", "push"),
            ("CI_TAG", "v0.2.0"), ("CI_TAG", "v0.1.01"),
            ("CI_GIT_REF", "refs/heads/main"), ("CI_COMMIT", "b" * 40),
            ("CI_TEAM_ID", "OTHERTEAM1"), ("CI_TEAM_ID", "XD63JV858G"),
            ("CI_TEAM_ID", "22222222-2222-4222-8222-222222222222"), ("CI_BUILD_NUMBER", "0"),
            ("CI_XCODEBUILD_EXIT_CODE", "65"), ("CI_XCODEBUILD_ACTION", "build"),
            ("CI_PRODUCT_PLATFORM", "iOS"), ("CI_XCODE_SCHEME", "Other"),
        ]:
            invalid = dict(env, **{key: value})
            with self.subTest(key=key, value=value), self.assertRaises(module.ReleaseError):
                module.validate_environment(invalid, "a" * 40, archive=True)

    def test_only_xcode_26_3_build_17c529_and_macos_26_are_allowed(self):
        module = load_module()
        module.validate_toolchain("Xcode 26.3\nBuild version 17C529\n", "26.0")
        for xcode, macos in [("Xcode 26.2\nBuild version 17C52\n", "26.0"),
                             ("Xcode 26.3\nBuild version 17C530\n", "26.0"),
                             ("Xcode 26.3\nBuild version 17C529\n", "15.7")]:
            with self.assertRaises(module.ReleaseError):
                module.validate_toolchain(xcode, macos)

    def test_archive_source_receipt_must_match_built_commit_and_cloud_run(self):
        module = load_module()
        with tempfile.TemporaryDirectory() as temporary:
            app = Path(temporary)
            resources = app / "Contents/Resources"
            resources.mkdir(parents=True)
            receipt = {"schema": 1, "commit": "a" * 40, "tag": "v0.1.0",
                       "build_id": cloud_env()["CI_BUILD_ID"], "workflow_id": cloud_env()["CI_WORKFLOW_ID"]}
            path = resources / "release-source.json"
            path.write_text(json.dumps(receipt))
            module.validate_source_receipt(app, cloud_env())
            for key in ("commit", "tag", "build_id", "workflow_id"):
                path.write_text(json.dumps({**receipt, key: "wrong-source"}))
                with self.subTest(key=key), self.assertRaises(module.ReleaseError):
                    module.validate_source_receipt(app, cloud_env())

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
            checkout = directory / 'repository with spaces'
            checkout.mkdir()
            subprocess.run(['/usr/bin/git', 'init', '--quiet', str(checkout)], check=True)
            subprocess.run(['/usr/bin/git', '-C', str(checkout), '-c', 'user.name=Release Test',
                            '-c', 'user.email=release-test@example.invalid', '-c', 'commit.gpgsign=false',
                            'commit', '--quiet', '--allow-empty', '-m', 'Source fixture'], check=True)
            head = subprocess.check_output(['/usr/bin/git', '-C', str(checkout), 'rev-parse', 'HEAD'], text=True).strip()
            source_root = checkout / 'release source with spaces'
            source_root.mkdir()
            shutil.copyfile(ROOT / 'release/write-source-provenance.py', source_root / 'write-source-provenance.py')
            products, cwd = directory / 'archive products', directory / 'unrelated working directory'
            cwd.mkdir()
            env = {'PATH': os.defpath, **cloud_env(), 'SRCROOT': str(source_root),
                   'CI_PRIMARY_REPOSITORY_PATH': str(checkout), 'CI_COMMIT': head,
                   'TARGET_BUILD_DIR': str(products),
                   'UNLOCALIZED_RESOURCES_FOLDER_PATH': 'MuxHaven.app/Contents/Resources'}
            result = subprocess.run(['/bin/sh', '-c', command], cwd=cwd, env=env,
                                    capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stderr)
            receipt = products / 'MuxHaven.app/Contents/Resources/release-source.json'
            self.assertEqual(json.loads(receipt.read_text()), {
                'schema': 1, 'commit': head, 'tag': 'v0.1.0',
                'build_id': '11111111-1111-4111-8111-111111111111',
                'workflow_id': '22222222-2222-4222-8222-222222222222',
            })

    def test_macho_rejects_extra_architecture_old_os_or_external_library(self):
        module = load_module()
        commands = "    cmd LC_BUILD_VERSION\n platform 1\n minos 26.0\n"
        libraries = "MuxHavenMac:\n\t/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit (compatibility version 1.0.0)\n"
        module.validate_macho_metadata("arm64", commands, libraries)
        for architecture, load_commands, dependencies in [
            ("arm64 x86_64", commands, libraries),
            ("arm64", commands.replace("26.0", "14.0"), libraries),
            ("arm64", commands, libraries + "\t/opt/homebrew/lib/libbad.dylib (compatibility version 1.0.0)\n"),
        ]:
            with self.assertRaises(module.ReleaseError):
                module.validate_macho_metadata(architecture, load_commands, dependencies)

    def test_distribution_info_requires_version_build_and_minimum_os(self):
        module = load_module()
        info = {"CFBundleIdentifier": "org.muxhaven.local.app", "CFBundleExecutable": "MuxHavenMac",
                "LSMinimumSystemVersion": "26.0", "CFBundleShortVersionString": "0.1.0", "CFBundleVersion": "1"}
        module.validate_bundle_info(info, cloud_env(), distribution=True)
        for key, value in [("CFBundleShortVersionString", "0.1.1"), ("CFBundleVersion", "2"),
                           ("LSMinimumSystemVersion", "14.0"), ("CFBundleIdentifier", "com.other.app")]:
            with self.subTest(key=key), self.assertRaises(module.ReleaseError):
                module.validate_bundle_info({**info, key: value}, cloud_env(), distribution=True)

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


class AssetUploadTests(unittest.TestCase):
    def make_assets(self, directory):
        (directory / "MuxHaven-0.1.0-macOS-arm64.dmg").write_bytes(b"signed dmg fixture\n")
        module = load_module()
        manifest = module.write_manifest(directory, cloud_env(), "a" * 40,
                                         "33333333-3333-4333-8333-333333333333",
                                         "44444444-4444-4444-8444-444444444444")
        return module, manifest

    def test_manifest_binds_cloud_identity_and_final_bytes(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            module, manifest = self.make_assets(directory)
            self.assertEqual(manifest["tag"], "v0.1.0")
            self.assertEqual(manifest["version"], "0.1.0")
            self.assertEqual(manifest["team_id"], "XD63JV858G")
            self.assertEqual(manifest["min_macos"], "26.0")
            self.assertEqual(manifest["architecture"], "arm64")
            self.assertEqual(manifest["dmg"]["size"], 19)
            self.assertEqual((directory / "SHA256SUMS").read_text(),
                             manifest["dmg"]["sha256"] + "  MuxHaven-0.1.0-macOS-arm64.dmg\n")
            (directory / "MuxHaven-0.1.0-macOS-arm64.dmg").write_bytes(b"changed after approval")
            with self.assertRaises(module.ReleaseError):
                module.validate_assets(directory, cloud_env(), "a" * 40)

    def test_extra_files_or_forged_cloud_build_id_refuse_upload(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            module, manifest = self.make_assets(directory)
            (directory / "signing.p12").write_bytes(b"must not upload")
            with self.assertRaises(module.ReleaseError):
                module.validate_assets(directory, cloud_env(), "a" * 40)
            (directory / "signing.p12").unlink()
            manifest["build_id"] = "55555555-5555-4555-8555-555555555555"
            (directory / "release-manifest.json").write_text(json.dumps(manifest))
            with self.assertRaises(module.ReleaseError):
                module.validate_assets(directory, cloud_env(), "a" * 40)

    def test_draft_and_tag_must_both_point_to_source(self):
        module = load_module()
        draft = {"id": 5, "draft": True, "prerelease": False,
                 "target_commitish": "a" * 40, "tag_name": "v0.1.0"}
        module.validate_draft(draft, "v0.1.0", "a" * 40, "a" * 40)
        for mutate in [{"draft": False}, {"prerelease": True},
                       {"target_commitish": "main"}, {"tag_name": "v0.1.1"}]:
            with self.assertRaises(module.ReleaseError):
                module.validate_draft(dict(draft, **mutate), "v0.1.0", "a" * 40, "a" * 40)
        with self.assertRaises(module.ReleaseError):
            module.validate_draft(draft, "v0.1.0", "a" * 40, "b" * 40)

    def test_existing_asset_must_have_identical_immutable_bytes(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            module, manifest = self.make_assets(directory)
            path = directory / manifest["dmg"]["name"]
            identical = {"name": path.name, "size": 19, "state": "uploaded",
                         "digest": "sha256:" + manifest["dmg"]["sha256"]}
            self.assertTrue(module.identical_asset(identical, path))
            self.assertFalse(module.identical_asset(dict(identical, digest="sha256:" + "0" * 64), path))
            self.assertFalse(module.identical_asset(dict(identical, size=20), path))

    def test_upload_verifies_all_three_assets_and_keeps_release_draft(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            module, manifest = self.make_assets(directory)
            github = ReservedDraft()
            module.upload_assets(directory, cloud_env(), "a" * 40, github)
            self.assertTrue(github.draft["draft"])
            self.assertEqual({asset["name"] for asset in github.assets},
                             {"MuxHaven-0.1.0-macOS-arm64.dmg", "SHA256SUMS", "release-manifest.json"})
            self.assertEqual(github.uploaded_bytes["MuxHaven-0.1.0-macOS-arm64.dmg"], b"signed dmg fixture\n")

    def test_published_release_and_conflicting_asset_are_never_mutated(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            module, manifest = self.make_assets(directory)
            github = ReservedDraft()
            github.draft["draft"] = False
            with self.assertRaises(module.ReleaseError):
                module.upload_assets(directory, cloud_env(), "a" * 40, github)
            self.assertEqual(github.uploaded_bytes, {})
            github.draft["draft"] = True
            github.assets = [{"name": "SHA256SUMS", "size": 1, "digest": "sha256:" + "0" * 64, "state": "uploaded"}]
            with self.assertRaises(module.ReleaseError):
                module.upload_assets(directory, cloud_env(), "a" * 40, github)
            self.assertEqual(github.uploaded_bytes, {})


class ReservedDraft:
    """The external REST boundary; real validation and bytes stay in production."""

    def __init__(self):
        self.draft = {"id": 5, "draft": True, "prerelease": False,
                      "target_commitish": "a" * 40, "tag_name": "v0.1.0"}
        self.assets = []
        self.uploaded_bytes = {}

    def pages(self, path):
        if path == "/repos/bigtomcat6/muxhaven/releases":
            return [dict(self.draft)]
        if path == "/repos/bigtomcat6/muxhaven/releases/5/assets":
            return list(self.assets)
        raise AssertionError("Unexpected paginated REST request: " + path)

    def tag_commit(self, tag):
        assert tag == "v0.1.0"
        return "a" * 40

    def request(self, path, *, data=None, content_type=None, upload=False, content_length=None):
        if data is None and path == "/repos/bigtomcat6/muxhaven/releases/5":
            return dict(self.draft)
        prefix = "/repos/bigtomcat6/muxhaven/releases/5/assets?name="
        if upload and path.startswith(prefix):
            name = path[len(prefix):]
            payload = data.read()
            assert content_length == len(payload)
            self.uploaded_bytes[name] = payload
            asset = {"id": 100 + len(self.assets), "name": name, "size": len(payload),
                     "digest": "sha256:" + hashlib.sha256(payload).hexdigest(), "state": "uploaded"}
            self.assets.append(asset)
            return asset
        raise AssertionError("Unexpected mutation or REST request: " + path)


class NativeRefusalTests(unittest.TestCase):
    def test_package_refuses_outside_cloud_before_native_work(self):
        script = ROOT / "scripts/release/package-dmg.sh"
        self.assertTrue(script.is_file(), "DMG packaging is not implemented")
        env = {"PATH": os.environ.get("PATH", ""), "HOME": os.environ["HOME"]}
        result = subprocess.run(["/bin/bash", str(script)], env=env, capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Xcode Cloud", result.stderr)

    def test_failed_archive_never_packages_or_uploads(self):
        script = ROOT / "ci_scripts/ci_post_xcodebuild.sh"
        self.assertTrue(script.is_file(), "Cloud archive hook is not implemented")
        env = {**os.environ, **cloud_env(), "CI_XCODEBUILD_EXIT_CODE": "65"}
        env["CI_COMMIT"] = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip()
        result = subprocess.run(["/bin/bash", str(script)], env=env, capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("archive", result.stderr.lower())


if __name__ == "__main__":
    unittest.main()
