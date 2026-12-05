"""Packaging regressions for the independent Host support app.

The archive test executes the production ``inspect_app`` traversal and plist/
receipt validation while doubling only the external Apple binary inspectors.
The signing-order test executes the production packaging script with an
explicitly fake tool bin (codesign, security, hdiutil, xcrun, ...); no real
Developer ID identity, keychain, notarization or service is reachable. The
assembly tests execute the production support-app assembler.
"""
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock


ROOT = Path(__file__).resolve().parents[3]
ARTIFACT_HELPER = ROOT / "scripts/release/artifact.py"
RELEASE_PACKAGE = ROOT / "scripts/release/package-dmg.sh"
ASSEMBLER = ROOT / "scripts/app/assemble-host-runtime.sh"
STAGER = ROOT / "scripts/app/stage-ingress-bundle.sh"
RELEASE_PROJECT = ROOT / "release/project.yml"
DESKTOP_INFO = ROOT / "scripts/app/Info.plist"
RUNTIME_INFO = ROOT / "scripts/app/HostRuntime-Info.plist"
LEGACY_TEMPLATE = ROOT / "scripts/app/MuxHavenHost.plist"
DISTRIBUTION_LEGACY_TEMPLATE = ROOT / "release/MuxHavenHost.plist"
DEVELOPMENT_NAMESPACE = "org.muxhaven.local.app.development"
PRODUCTION_NAMESPACE = "org.muxhaven.local.app"
RUNTIME_BUNDLE = "MuxHavenHostRuntime.app"
KEY = "a" * 64


def deployment_key():
    """The Info.plist key the owning service reads as its signed namespace."""
    source = (ROOT / "Apps/MuxHavenHostService/HostServiceCommand.swift").read_text()
    match = re.search(r'forInfoDictionaryKey: "([^"]+)"', source)
    if match is None:
        raise AssertionError("Host service has no deployment namespace lookup")
    return match.group(1)


DEPLOYMENT_KEY = deployment_key()


def load_artifact_helper():
    spec = importlib.util.spec_from_file_location("release_artifact", ARTIFACT_HELPER)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def build_env(commit):
    return {
        "GITHUB_ACTIONS": "true", "GITHUB_REPOSITORY": "bigtomcat6/muxhaven",
        "GITHUB_EVENT_NAME": "workflow_dispatch", "GITHUB_REF": "refs/heads/main",
        "GITHUB_RUN_ID": "12345", "GITHUB_RUN_ATTEMPT": "1",
        "MUXHAVEN_SOURCE_SHA": commit, "MUXHAVEN_RELEASE_TAG": "v0.1.21",
        "MUXHAVEN_RELEASE_VERSION": "0.1.21", "MUXHAVEN_BUILD_NUMBER": "60",
    }


def runtime_relative(*parts):
    return "/".join(("Contents/Helpers", RUNTIME_BUNDLE, *parts))


class PackagingFixture:
    """Assemble a support app through the production assembler."""

    def __init__(self, test, root, *, ingress_layout="native"):
        self.test = test
        self.root = Path(root)
        self.products = self.root / "products"
        self.products.mkdir()
        for name in ("muxhaven-host", "muxhaven-hook", "muxhaven-agent"):
            path = self.products / name
            path.write_bytes(b"synthetic release product; never executed\n")
            path.chmod(0o700)
        if ingress_layout == "flat":
            ingress = self.products / "MuxHaven_MuxHavenIngress.bundle"
            ingress.mkdir()
            (ingress / "ClaudeAgentOrchestrationPrompt.md").write_text("synthetic prompt\n")
        else:
            ingress = self.products / "MuxHaven_MuxHavenIngress.bundle/Contents/Resources"
            ingress.mkdir(parents=True)
            (ingress / "ClaudeAgentOrchestrationPrompt.md").write_text("synthetic prompt\n")
        self.manifest = self.root / "host-build.json"
        self.manifest.write_text(json.dumps(
            {"schema": 1, "inputsSchema": 1, "key": KEY}) + "\n")
        self.manifest.chmod(0o600)

    def assemble(self, output, namespace):
        output.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        result = subprocess.run(
            ["/bin/bash", str(ASSEMBLER),
             "--repository", str(ROOT), "--products", str(self.products),
             "--output", str(output), "--namespace", namespace,
             "--manifest", str(self.manifest)],
            capture_output=True, text=True, timeout=60)
        self.test.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return output


class IngressBundleStagingTests(unittest.TestCase):
    """The product staging step accepts both SwiftPM resource layouts."""

    PROMPT = "ClaudeAgentOrchestrationPrompt.md"

    def setUp(self):
        if sys.platform != "darwin":
            self.skipTest("Ingress bundle staging is macOS-only")

    def stage(self, source, destination=None, check=False):
        command = ["/bin/bash", str(STAGER), "--source", str(source)]
        if check:
            command.append("--check")
        else:
            command.extend(["--destination", str(destination)])
        return subprocess.run(command, capture_output=True, text=True, timeout=60)

    def test_flat_swiftpm_bundle_is_published_native(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            source = root / "MuxHaven_MuxHavenIngress.bundle"
            source.mkdir()
            (source / self.PROMPT).write_text("flat prompt\n")
            destination = root / "staged.bundle"
            result = self.stage(source, destination)
            self.assertEqual(result.returncode, 0, result.stderr)
            prompt = destination / "Contents/Resources" / self.PROMPT
            self.assertEqual(prompt.read_text(), "flat prompt\n")
            self.assertFalse((destination / self.PROMPT).exists())
            self.assertFalse((destination / "Contents/_CodeSignature").exists())
            self.assertFalse(any(path.is_symlink() for path in destination.rglob("*")))
            self.assertEqual(self.stage(source, check=True).returncode, 0)

    def test_native_bundle_remains_native(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            source = root / "MuxHaven_MuxHavenIngress.bundle"
            (source / "Contents/Resources").mkdir(parents=True)
            (source / "Contents/Resources" / self.PROMPT).write_text("native prompt\n")
            (source / "Contents/Info.plist").write_text("synthetic plist\n")
            (source / "Contents/_CodeSignature").mkdir()
            (source / "Contents/_CodeSignature/CodeResources").write_text("stale signature\n")
            destination = root / "staged.bundle"
            result = self.stage(source, destination)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(
                (destination / "Contents/Resources" / self.PROMPT).read_text(),
                "native prompt\n")
            self.assertEqual((destination / "Contents/Info.plist").read_text(),
                             "synthetic plist\n")
            self.assertFalse((destination / "Contents/_CodeSignature").exists())

    def test_symlinked_prompt_is_refused_without_writing(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            source = root / "MuxHaven_MuxHavenIngress.bundle"
            source.mkdir()
            target = root / "prompt-target.md"
            target.write_text("linked prompt\n")
            (source / self.PROMPT).symlink_to(target)
            destination = root / "staged.bundle"
            result = self.stage(source, destination)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("symlink", result.stderr)
            self.assertFalse(destination.exists())

    def test_missing_prompt_is_refused(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            source = root / "MuxHaven_MuxHavenIngress.bundle"
            source.mkdir()
            result = self.stage(source, check=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("orchestration prompt", result.stderr)


class ArchiveSupportAppTests(unittest.TestCase):
    def make_archive_app(self, root, *, include_runtime):
        app = Path(root) / "MuxHaven.app"
        app.mkdir(parents=True)
        executables = [
            "Contents/MacOS/MuxHavenMac",
            "Contents/MacOS/muxhaven-host",
            "Contents/Helpers/muxhaven-hook",
            "Contents/Helpers/muxhaven-agent",
            "Contents/Helpers/muxhaven-observe",
        ]
        runtime_executables = [
            runtime_relative("Contents/MacOS/muxhaven-host"),
            runtime_relative("Contents/Helpers/muxhaven-hook"),
            runtime_relative("Contents/Helpers/muxhaven-agent"),
        ]
        for relative in executables + (runtime_executables if include_runtime else []):
            path = app / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"Mach-O fixture inspected only through fake Apple tools\n")
        resources = app / "Contents/Resources"
        resources.mkdir(parents=True)
        prompt = (resources / "MuxHaven_MuxHavenIngress.bundle/Contents/Resources" /
                  "ClaudeAgentOrchestrationPrompt.md")
        prompt.parent.mkdir(parents=True)
        prompt.write_text("fixture prompt\n")
        (resources / "AppIcon.icns").write_bytes(b"icns fixture")
        (resources / "MuxHaven_MuxHavenMac.bundle").mkdir()
        receipt = {"schema": 2, "repository": "bigtomcat6/muxhaven",
                   "commit": "a" * 40, "tag": "v0.1.21", "version": "0.1.21",
                   "build": "60", "run_id": 12345, "run_attempt": 1,
                   "ref": "refs/heads/main"}
        (resources / "release-source.json").write_text(json.dumps(receipt))
        (app / "Contents/Info.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier": PRODUCTION_NAMESPACE,
            "CFBundleExecutable": "MuxHavenMac",
            "LSMinimumSystemVersion": "26.0",
            "CFBundleShortVersionString": "0.1.21",
            "CFBundleVersion": "60",
        }))
        agent = app / "Contents/Library/LaunchAgents/MuxHavenHost.plist"
        agent.parent.mkdir(parents=True)
        agent.write_bytes(plistlib.dumps({
            "Label": PRODUCTION_NAMESPACE + ".host",
            "ProcessType": "Interactive",
            "BundleProgram": "Contents/MacOS/muxhaven-host",
            "ProgramArguments": ["muxhaven-host", "--namespace", PRODUCTION_NAMESPACE],
        }))
        if include_runtime:
            runtime = app / "Contents/Helpers" / RUNTIME_BUNDLE
            (runtime / "Contents/Info.plist").write_bytes(plistlib.dumps({
                "CFBundleIdentifier": PRODUCTION_NAMESPACE + ".hostruntime." + KEY,
                "CFBundleExecutable": "muxhaven-host",
                "CFBundlePackageType": "APPL",
                "LSMinimumSystemVersion": "26.0",
                DEPLOYMENT_KEY: PRODUCTION_NAMESPACE,
            }))
            (runtime / "Contents/Resources").mkdir(parents=True)
            (runtime / "Contents/Resources/host-build.json").write_text(
                json.dumps({"schema": 1, "inputsSchema": 1, "key": KEY}))
            runtime_prompt = (runtime / "Contents/Resources/MuxHaven_MuxHavenIngress.bundle" /
                              "Contents/Resources/ClaudeAgentOrchestrationPrompt.md")
            runtime_prompt.parent.mkdir(parents=True)
            runtime_prompt.write_text("fixture prompt\n")
            runtime_agents = runtime / "Contents/Library/LaunchAgents"
            runtime_agents.mkdir(parents=True)
            (runtime_agents / (PRODUCTION_NAMESPACE + ".host." + KEY + ".plist")).write_bytes(
                plistlib.dumps({
                    "Label": PRODUCTION_NAMESPACE + ".host." + KEY,
                    "BundleProgram": "Contents/MacOS/muxhaven-host",
                    "ProgramArguments": ["muxhaven-host", "--namespace", PRODUCTION_NAMESPACE],
                }))
        return app

    def inspect(self, module, app):
        mux = ["Contents/MacOS/MuxHavenMac", "Contents/MacOS/muxhaven-host",
               "Contents/Helpers/muxhaven-hook",
               "Contents/Helpers/muxhaven-agent",
               "Contents/Helpers/muxhaven-observe"]
        runtime = [runtime_relative("Contents/MacOS/muxhaven-host"),
                   runtime_relative("Contents/Helpers/muxhaven-hook"),
                   runtime_relative("Contents/Helpers/muxhaven-agent")]
        expected = {str(app / relative) for relative in mux + runtime}

        def apple_tool(*arguments):
            if arguments[:2] == ("/usr/bin/file", "-b"):
                return ("Mach-O executable" if arguments[2] in expected else "data")
            if arguments[:2] == ("/usr/bin/lipo", "-archs"):
                return "arm64"
            if arguments[:2] == ("/usr/bin/otool", "-l"):
                return "platform MACOS\nminos 26.0\n"
            if arguments[:2] == ("/usr/bin/otool", "-L"):
                return ("fixture:\n\t/usr/lib/libSystem.B.dylib "
                        "(compatibility version 1.0.0)\n")
            raise AssertionError("Unexpected Apple inspection request: " + repr(arguments))

        with mock.patch.object(module, "run_tool", side_effect=apple_tool):
            module.inspect_app(app, build_env("a" * 40), "a" * 40,
                               distribution=True)

    def test_archive_contains_independent_host_app(self):
        module = load_artifact_helper()
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            # A desktop-only archive must not be accepted: the desktop's five
            # Mach-O members are not the complete distribution shape.
            desktop_only = self.make_archive_app(root / "desktop-only",
                                                 include_runtime=False)
            with self.assertRaises(module.ReleaseError,
                                   msg="desktop-only archive was accepted without a support app"):
                self.inspect(module, desktop_only)

            complete = self.make_archive_app(root / "complete", include_runtime=True)
            # The production validator must also accept the real nested support
            # app: eight Mach-O members, its own manifest and build-qualified IDs.
            try:
                self.inspect(module, complete)
            except module.ReleaseError as error:
                self.fail("production archive validator rejected the complete "
                          f"nested support app: {error}")
            # The production traversal must see a self-identifying support app
            # carrying its own manifest and no desktop receipt.
            runtime = complete / "Contents/Helpers" / RUNTIME_BUNDLE
            self.assertTrue((runtime / "Contents/Resources/host-build.json").is_file())
            self.assertFalse((runtime / "Contents/Resources/release-source.json").exists())
            self.assertFalse((runtime / "Contents/Resources/runtime-build.json").exists())
            self.assertEqual(json.loads(
                (runtime / "Contents/Resources/host-build.json").read_text())["key"], KEY)

    def test_archive_requires_observation_helper(self):
        module = load_artifact_helper()
        with tempfile.TemporaryDirectory() as temporary:
            app = self.make_archive_app(Path(temporary), include_runtime=True)
            (app / "Contents/Helpers/muxhaven-observe").unlink()
            with self.assertRaisesRegex(module.ReleaseError, "missing a required app helper"):
                self.inspect(module, app)

    def test_archive_requires_agent_helper_and_ingress_prompt(self):
        module = load_artifact_helper()
        for relative, message in (
            ("Contents/Helpers/muxhaven-agent",
             "missing a required app helper"),
            ("Contents/Resources/MuxHaven_MuxHavenIngress.bundle/Contents/Resources/"
             "ClaudeAgentOrchestrationPrompt.md", "missing a required app helper"),
            (runtime_relative("Contents/Helpers/muxhaven-agent"),
             "missing its Host, hook, agent helper, or prompt"),
            (runtime_relative("Contents/Resources/MuxHaven_MuxHavenIngress.bundle/"
                              "Contents/Resources/ClaudeAgentOrchestrationPrompt.md"),
             "missing its Host, hook, agent helper, or prompt"),
        ):
            with self.subTest(relative=relative), tempfile.TemporaryDirectory() as temporary:
                app = self.make_archive_app(Path(temporary), include_runtime=True)
                (app / relative).unlink()
                with self.assertRaisesRegex(module.ReleaseError, message):
                    self.inspect(module, app)


class HostManifestIndependenceTests(unittest.TestCase):
    def test_host_manifest_has_no_desktop_release_dependency(self):
        if sys.platform != "darwin":
            self.skipTest("support-app assembly is macOS-only")

        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fixture = PackagingFixture(self, root)
            output = fixture.assemble(
                root / "Runtimes" / KEY / RUNTIME_BUNDLE, PRODUCTION_NAMESPACE)
            manifest = output / "Contents/Resources/host-build.json"
            self.assertEqual(json.loads(manifest.read_text()),
                             {"schema": 1, "inputsSchema": 1, "key": KEY})
            for desktop_only in ("release-source.json", "runtime-build.json"):
                self.assertFalse((output / "Contents/Resources" / desktop_only).exists(),
                                 f"support app inherited desktop {desktop_only}")
            info = plistlib.loads((output / "Contents/Info.plist").read_bytes())
            self.assertEqual(info[DEPLOYMENT_KEY], PRODUCTION_NAMESPACE)
            self.assertEqual(info["CFBundleExecutable"], "muxhaven-host")
            self.assertEqual(info["CFBundleIdentifier"],
                             f"{PRODUCTION_NAMESPACE}.hostruntime.{KEY}")
            agents = list((output / "Contents/Library/LaunchAgents").iterdir())
            self.assertEqual([path.name for path in agents],
                             [f"{PRODUCTION_NAMESPACE}.host.{KEY}.plist"])

            desktop = root / "desktop"
            helpers = desktop / "Contents/Helpers"
            helpers.mkdir(parents=True)
            desktop_resources = desktop / "Contents/Resources"
            desktop_resources.mkdir()
            (desktop_resources / "release-source.json").write_text(
                json.dumps({"schema": 1, "commit": "b" * 40, "dirty": True}))
            shutil.copytree(output, helpers / RUNTIME_BUNDLE)
            staged = helpers / RUNTIME_BUNDLE
            self.assertEqual(json.loads(
                (staged / "Contents/Resources/host-build.json").read_text()),
                {"schema": 1, "inputsSchema": 1, "key": KEY})
            self.assertFalse((staged / "Contents/Resources/release-source.json").exists())
            self.assertFalse((staged / "Contents/Resources/runtime-build.json").exists())
            self.assertEqual(
                plistlib.loads((staged / "Contents/Info.plist").read_bytes())[DEPLOYMENT_KEY],
                PRODUCTION_NAMESPACE)

        # The release Xcode graph still must stage this independent app through
        # the owning build-phase script, which supplies normalized Host settings.
        project = RELEASE_PROJECT.read_text()
        self.assertIn("assemble-support-app.sh", project,
                      "release build graph does not assemble the support app")
        self.assertIn(RUNTIME_BUNDLE, project,
                      "release build graph does not embed the support app")
        phase = (ROOT / "release/assemble-support-app.sh").read_text()
        self.assertIn("assemble-host-runtime.sh", phase,
                      "release build phase does not use the owning support app assembler")
        self.assertIn("--settings", phase,
                      "release build phase does not pass normalized Host settings")
        self.assertIn("--namespace org.muxhaven.local.app", phase,
                      "release build phase does not bind the distribution namespace")

    def test_assembler_accepts_flat_swiftpm_ingress_bundle(self):
        if sys.platform != "darwin":
            self.skipTest("support-app assembly is macOS-only")

        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fixture = PackagingFixture(self, root, ingress_layout="flat")
            output = fixture.assemble(
                root / "Runtimes" / KEY / RUNTIME_BUNDLE, PRODUCTION_NAMESPACE)
            bundle = output / "Contents/Resources/MuxHaven_MuxHavenIngress.bundle"
            prompt = bundle / "Contents/Resources/ClaudeAgentOrchestrationPrompt.md"
            self.assertEqual(prompt.read_text(), "synthetic prompt\n")
            self.assertFalse((bundle / "ClaudeAgentOrchestrationPrompt.md").exists())
            self.assertEqual(prompt.stat().st_mode & 0o777, 0o600)
            self.assertEqual(bundle.stat().st_mode & 0o777, 0o700)


class SigningAndStagingTests(unittest.TestCase):
    def write_executable(self, path, body):
        path.write_text(body)
        path.chmod(0o755)
        return path

    def fake_environment(self, temporary, archive_app):
        """Production packaging script with explicitly fake external tools.

        Only the final Developer ID/keychain/notary/tool calls are doubles. The
        script's actual sign_code order, plist edits, staging and DMG path run.
        """
        temporary = Path(temporary)
        fakebin = temporary / "fakebin"
        fakebin.mkdir()
        log = temporary / "codesign-invocations"
        source_state = temporary / "hdiutil-source"
        bash_env = temporary / "bash-env.sh"
        bash_env.write_text(
            "export() {\n"
            "  local arg\n"
            "  for arg in \"$@\"; do\n"
            "    case \"$arg\" in PATH=*) return 0;; esac\n"
            "  done\n"
            "  if [ \"$#\" -gt 0 ]; then builtin export \"$@\"; fi\n"
            "}\n"
            "function /usr/libexec/PlistBuddy() { return 0; }\n")

        package_text = RELEASE_PACKAGE.read_text()
        team = re.search(r"grep -q '\^TeamIdentifier=(.*?)\$'", package_text)
        authority = re.search(r"grep -q '\^Authority=(.*?)\$'", package_text)
        self.assertIsNotNone(team, "package script has no team assertion")
        self.assertIsNotNone(authority, "package script has no identity assertion")
        team_literal = team.group(1)
        authority_literal = authority.group(1)

        self.write_executable(fakebin / "codesign", """#!/bin/bash
for arg in "$@"; do printf '%s\\t' "$arg"; done >> "$FAKE_CODESIGN_LOG"
printf '\\n' >> "$FAKE_CODESIGN_LOG"
case " $* " in
    *" --display "*)
        printf 'TeamIdentifier=%s\\n' "$FAKE_TEAM" >&2
        printf 'Authority=%s\\n' "$FAKE_AUTHORITY" >&2
        printf 'CodeDirectory fixture flags=0x10000(runtime)\\n' >&2
        printf 'Timestamp=Oct 30, 2026\\n' >&2
        ;;
esac
exit 0
""")
        self.write_executable(fakebin / "security", """#!/bin/bash
case "$1" in
    find-identity)
        printf 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA "%s"\\n' "$FAKE_AUTHORITY"
        ;;
    list-keychains)
        if [ "${2:-}" = "-d" ]; then printf '/Library/Keychains/System.keychain\\n'; fi
        ;;
esac
exit 0
""")
        self.write_executable(fakebin / "openssl", """#!/bin/bash
if [ "$1" = "rand" ]; then printf '%064d\\n' 0; exit 0; fi
exit 0
""")
        self.write_executable(fakebin / "ditto", """#!/bin/bash
if [ "$1" = "-c" ]; then printf 'zip fixture\\n' > "${@: -1}"; exit 0; fi
cp -R "$1" "$2"
""")
        self.write_executable(fakebin / "hdiutil", """#!/bin/bash
case "$1" in
    create)
        previous=
        for arg in "$@"; do
            if [ "$previous" = "-srcfolder" ]; then printf '%s\\n' "$arg" > "$FAKE_HDIUTIL_SOURCE"; fi
            previous=$arg
        done
        printf 'dmg fixture\\n' > "${@: -1}"
        ;;
    attach)
        previous=
        for arg in "$@"; do
            if [ "$previous" = "-mountpoint" ]; then mount=$arg; fi
            previous=$arg
        done
        source=$(<"$FAKE_HDIUTIL_SOURCE")
        mkdir -p "$mount"
        cp -R "$source/MuxHaven.app" "$mount/"
        ln -s /Applications "$mount/Applications"
        ;;
esac
exit 0
""")
        self.write_executable(fakebin / "xcrun", """#!/bin/bash
if [ "$1" = "notarytool" ]; then
    printf '{"id":"33333333-3333-4333-8333-333333333333","status":"Accepted"}\\n'
    exit 0
fi
exit 0
""")
        for name in ("plutil", "spctl"):
            self.write_executable(fakebin / name, "#!/bin/bash\nexit 0\n")
        # The helper boundary is doubled only for environment, secrets,
        # Apple-inspection, notary-result, manifest and asset validation
        # subcommands. The packaging script's own control flow, paths and
        # codesign order are real.
        self.write_executable(fakebin / "python3", """#!/bin/bash
if [ "${1:-}" = "-" ]; then
    case "${2:-}" in
        *identities) printf '%040d\\n' 0 ;;
        *search-list) printf '/Library/Keychains/System.keychain\\n' ;;
    esac
    exit 0
fi
case "${2:-}" in
    validate-env) printf '0.1.21\\n';;
    validate-toolchain) ;;
    prepare-secrets)
        mkdir -p "$3"
        printf 'p12 fixture\\n' > "$3/signing.p12"
        printf 'key fixture\\n' > "$3/AuthKey.p8"
        chmod 600 "$3/signing.p12" "$3/AuthKey.p8"
        ;;
    inspect-app) ;;
    notary-result) printf '33333333-3333-4333-8333-333333333333\\n';;
    write-manifest)
        printf '{"fixture":true}\\n' > "$3/release-manifest.json"
        printf '%s  %s\\n' 0 "MuxHaven-0.1.21-macOS-arm64.dmg" > "$3/SHA256SUMS"
        ;;
    validate-assets) ;;
esac
exit 0
""")
        env = {
            "PATH": f"{fakebin}:/usr/bin:/bin:/usr/sbin:/sbin",
            "BASH_ENV": str(bash_env),
            "HOME": os.environ["HOME"],
            "TMPDIR": str(temporary),
            "RUNNER_TEMP": str(temporary),
            "FAKE_CODESIGN_LOG": str(log),
            "FAKE_HDIUTIL_SOURCE": str(source_state),
            "FAKE_TEAM": team_literal,
            "FAKE_AUTHORITY": authority_literal,
            **{name: "fixture-secret" for name in (
                "DEVELOPER_ID_P12_BASE64",
                "DEVELOPER_ID_P12_PASSWORD", "ASC_KEY_ID", "ASC_ISSUER_ID",
                "ASC_PRIVATE_KEY")},
            **build_env("a" * 40),
        }
        archive_products = temporary / "archive/Products/Applications"
        archive_products.mkdir(parents=True)
        shutil.copytree(archive_app, archive_products / "MuxHaven.app")
        return env, log

    def make_distribution_archive(self, root):
        app = Path(root) / "MuxHaven.app"
        app.mkdir(parents=True)
        for relative in [
            "Contents/MacOS/MuxHavenMac",
            "Contents/MacOS/muxhaven-host",
            "Contents/Helpers/muxhaven-hook",
            "Contents/Helpers/muxhaven-agent",
            "Contents/Helpers/muxhaven-observe",
            runtime_relative("Contents/MacOS/muxhaven-host"),
            runtime_relative("Contents/Helpers/muxhaven-hook"),
            runtime_relative("Contents/Helpers/muxhaven-agent"),
        ]:
            path = app / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"fixture executable; fake codesign only\n")
        resources = app / "Contents/Resources"
        resources.mkdir(parents=True)
        desktop_prompt = (resources / "MuxHaven_MuxHavenIngress.bundle/Contents/Resources" /
                          "ClaudeAgentOrchestrationPrompt.md")
        desktop_prompt.parent.mkdir(parents=True)
        desktop_prompt.write_text("fixture prompt\n")
        runtime_resources = app / runtime_relative("Contents/Resources")
        runtime_prompt = (runtime_resources / "MuxHaven_MuxHavenIngress.bundle/Contents/Resources" /
                          "ClaudeAgentOrchestrationPrompt.md")
        runtime_prompt.parent.mkdir(parents=True)
        runtime_prompt.write_text("fixture prompt\n")
        (resources / "AppIcon.icns").write_bytes(b"icns fixture")
        (app / "Contents/Info.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier": PRODUCTION_NAMESPACE,
            "CFBundleExecutable": "MuxHavenMac",
            "LSMinimumSystemVersion": "26.0",
            "CFBundleShortVersionString": "0.1.21",
            "CFBundleVersion": "60",
        }))
        return app

    def test_signing_order_preserves_nested_host_signature(self):
        if sys.platform != "darwin":
            self.skipTest("production packaging invokes the macOS Developer ID toolchain")
        with tempfile.TemporaryDirectory() as temporary:
            archive_app = self.make_distribution_archive(temporary)
            env, log = self.fake_environment(temporary, archive_app)
            result = subprocess.run(
                ["/bin/bash", str(RELEASE_PACKAGE), str(Path(temporary) / "archive"),
                 str(Path(temporary) / "release-assets")],
                capture_output=True, text=True, timeout=120, env=env)
            self.assertEqual(result.returncode, 0,
                             result.stdout[-4000:] + result.stderr[-4000:])
            calls = [[part for part in line.split("\t") if part]
                     for line in log.read_text().splitlines() if line]

        signs = [call for call in calls if "--sign" in call]
        signed = [Path(call[-1]) for call in signs]
        apps = [path for path in signed
                if path.name == "MuxHaven.app" and path.parent.name == "disk"]
        self.assertEqual(len(apps), 1, f"desktop app was not signed exactly once: {signed}")
        app_root = apps[0]
        legacy_hook = app_root / "Contents/Helpers/muxhaven-hook"
        legacy_agent = app_root / "Contents/Helpers/muxhaven-agent"
        legacy_host = app_root / "Contents/MacOS/muxhaven-host"
        observer = app_root / "Contents/Helpers/muxhaven-observe"
        self.assertEqual(signed.count(observer), 1, "observation helper must be Developer ID signed exactly once")
        support = app_root / "Contents/Helpers" / RUNTIME_BUNDLE
        support_hook = support / "Contents/Helpers/muxhaven-hook"
        support_agent = support / "Contents/Helpers/muxhaven-agent"
        support_host = support / "Contents/MacOS/muxhaven-host"

        for path, label in ((support, "support app"),
                            (support_hook, "support hook"),
                            (support_agent, "support agent helper"),
                            (support_host, "support Host")):
            self.assertIn(path, signed, f"nested {label} was never signed")
        order = {path: index for index, path in enumerate(signed)}
        self.assertLess(order[observer], order[app_root])
        self.assertLess(order[legacy_hook], order[legacy_host])
        self.assertLess(order[legacy_agent], order[legacy_host])
        self.assertLess(order[support_hook], order[support_host])
        self.assertLess(order[support_agent], order[support_host])
        self.assertLess(order[support_host], order[support])
        self.assertLess(order[legacy_host], order[support])
        self.assertLess(order[support], order[app_root])

        verification = [call for call in calls if "--verify" in call]
        self.assertTrue(
            any(call[-1] == str(support) and "--strict" in call
                for call in verification),
            "support app was not verified as a standalone signed artifact")

    def test_helpers_resolve_after_host_staging(self):
        if sys.platform != "darwin":
            self.skipTest("support-app assembly is macOS-only")

        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fixture = PackagingFixture(self, root)
            staged = fixture.assemble(
                root / "Runtimes" / KEY / RUNTIME_BUNDLE, PRODUCTION_NAMESPACE)
            hook = staged / "Contents/Helpers/muxhaven-hook"
            agent = staged / "Contents/Helpers/muxhaven-agent"
            host = staged / "Contents/MacOS/muxhaven-host"
            self.assertTrue(hook.is_file())
            self.assertTrue(agent.is_file())
            self.assertTrue(host.is_file())
            self.assertEqual(hook.stat().st_mode & 0o777, 0o700)
            self.assertEqual(agent.stat().st_mode & 0o777, 0o700)
            self.assertEqual(host.stat().st_mode & 0o777, 0o700)
            self.assertTrue((staged / "Contents/Resources/MuxHaven_MuxHavenIngress.bundle/Contents/Resources/ClaudeAgentOrchestrationPrompt.md").is_file())
            # The helper layout is the same one HookExecutableLocator derives
            # for an executable under Contents/MacOS; helpers are never flattened.
            self.assertFalse((staged / "Contents/muxhaven-hook").exists())
            self.assertFalse((staged / "muxhaven-hook").exists())

            desktop = root / "desktop"
            legacy = desktop / "Contents/Helpers"
            legacy.mkdir(parents=True)
            (legacy / "muxhaven-hook").write_bytes(b"legacy desktop hook\n")
            (legacy / "muxhaven-hook").chmod(0o700)
            legacy_host = desktop / "Contents/MacOS"
            legacy_host.mkdir(parents=True)
            (legacy_host / "muxhaven-host").write_bytes(b"legacy desktop host\n")
            shutil.copytree(staged, legacy / RUNTIME_BUNDLE)
            support = legacy / RUNTIME_BUNDLE
            self.assertNotEqual((legacy / "muxhaven-hook").read_bytes(),
                                (support / "Contents/Helpers/muxhaven-hook").read_bytes(),
                                "staged support helper aliases the desktop legacy hook")
            self.assertTrue((support / "Contents/Resources/host-build.json").is_file())

        # The release build graph must carry the staged app into the archive.
        release_project = RELEASE_PROJECT.read_text()
        self.assertIn(RUNTIME_BUNDLE, release_project,
                      "release build graph does not embed the support app")
        self.assertIn("Contents/Helpers", release_project,
                      "release build graph does not preserve the support helper path")


class XcodeSupportPhaseTests(unittest.TestCase):
    """Execute the checked-in post-build phase with Xcode's distinct roots.

    The toolchain/SwiftPM metadata readers, observer binary inspection and
    Apple ``codesign`` boundary are doubled. Both assembly scripts and the
    desktop embed run against synthetic products without a Rust workspace.
    """

    PHASE = ROOT / "release/assemble-support-app.sh"

    def write(self, path, text, mode=0o644):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")
        path.chmod(mode)
        return path

    def make_fixture(self, root, *, signing_allowed, identity, refuse_sign=False,
                     hardened_runtime="YES", archive_symlinks=False):
        # The production phase canonicalizes Xcode roots with `pwd -P`; keep the
        # fixture's own expectations on the same resolved paths.
        root = Path(root).resolve()
        checkout = root / "checkout"
        release = checkout / "release"
        scripts = checkout / "scripts/app"
        release.mkdir(parents=True)
        scripts.mkdir(parents=True)
        shutil.copy2(self.PHASE, release / "assemble-support-app.sh")
        shutil.copy2(ROOT / "release/embed-observe-helper.sh", release)
        artifact = self.write(checkout / "build/rust-observe/cloud/muxhaven-observe",
                              "synthetic staged observer\n", 0o755)
        self.write(scripts / "check-observe-helper.py", '''\
import pathlib
import sys
assert sys.argv[2:] == ["--minimum-os", "26.0"]
assert pathlib.Path(sys.argv[1]).read_bytes() == b"synthetic staged observer\\n"
''')
        for name in ("assemble-host-runtime.sh", "stage-ingress-bundle.sh",
                     "HostRuntime-Info.plist", "MuxHavenHost.plist"):
            shutil.copy2(ROOT / "scripts/app" / name, scripts / name)
        # These two readers normally evaluate the real toolchain and SwiftPM
        # graph. Fixture copies keep those external build-system queries out
        # while the owning phase and assembler checks remain the production
        # scripts.
        self.write(scripts / "write-host-settings.py", '''\
import json
import pathlib
import sys
output = pathlib.Path(sys.argv[1])
output.parent.mkdir(parents=True, exist_ok=True)
settings = {
    "platform": "macos", "configuration": "release", "architecture": "arm64",
    "minimumOS": "26.0", "swiftLanguageVersion": "6",
    "toolchain": "Apple Swift fixture",
    "compilerFlags": ["-parse-as-library"],
    "linkerFlags": [], "generatedInputs": [],
}
output.write_text(json.dumps(settings, sort_keys=True) + "\\n", encoding="utf-8")
''', 0o755)
        self.write(scripts / "host-build-manifest.py", '''\
import json
import pathlib
import sys
output = pathlib.Path(sys.argv[sys.argv.index("--output") + 1])
output.write_text(json.dumps(
    {"schema": 1, "inputsSchema": 1, "key": "a" * 64}) + "\\n", encoding="utf-8")
''', 0o755)

        # Archive SKIP_INSTALL products can be symlinks to UninstalledProducts,
        # away from the desktop app's installation root. Xcode's earlier copy
        # phases have already embedded regular copies before this phase runs.
        products = root / "built-products"
        products.mkdir()
        uninstalled = root / "UninstalledProducts/macosx"
        uninstalled.mkdir(parents=True)
        host_product = b"#!/bin/sh\n# built Host product\nexit 0\n"
        hook_product = b"#!/bin/sh\n# built hook product\nexit 0\n"
        agent_product = b"#!/bin/sh\n# built agent helper product\nexit 0\n"
        for name, body in (("muxhaven-host", host_product),
                           ("muxhaven-hook", hook_product),
                           ("muxhaven-agent", agent_product)):
            path = (uninstalled if archive_symlinks else products) / name
            path.write_bytes(body)
            path.chmod(0o755)
            if archive_symlinks:
                (products / name).symlink_to(path)

        install = root / "install-root"
        contents = install / "MuxHaven.app/Contents"
        (contents / "MacOS").mkdir(parents=True)
        (contents / "Helpers").mkdir()
        embedded_host = contents / "MacOS/muxhaven-host"
        embedded_hook = contents / "Helpers/muxhaven-hook"
        embedded_agent = contents / "Helpers/muxhaven-agent"
        embedded_host.write_bytes(
            b"#!/bin/sh\n# embedded desktop Host copy\nexit 0\n")
        embedded_hook.write_bytes(
            b"#!/bin/sh\n# embedded desktop hook copy\nexit 0\n")
        embedded_agent.write_bytes(
            b"#!/bin/sh\n# embedded desktop agent helper copy\nexit 0\n")
        embedded_host.chmod(0o755)
        embedded_hook.chmod(0o755)
        embedded_agent.chmod(0o755)
        ingress_bundle = contents / "Resources/MuxHaven_MuxHavenIngress.bundle/Contents/Resources"
        ingress_bundle.mkdir(parents=True)
        (ingress_bundle / "ClaudeAgentOrchestrationPrompt.md").write_text("fixture prompt\n")

        temporary = root / "target-temp"
        temporary.mkdir()
        # A neighboring input directory is not owned by this phase's mktemp.
        foreign_inputs = temporary / "host-support-inputs.foreign"
        foreign_inputs.mkdir()
        (foreign_inputs / "keep").write_bytes(b"unrelated temporary input\n")
        log = root / "codesign-log"
        bash_env = root / "bash-env.sh"
        bash_env.write_text('''\
function /usr/bin/codesign() {
    local arg last= deep=0 sign=0 verify=0
    for arg in "$@"; do printf '%s\\t' "$arg"; done >> "$FAKE_CODESIGN_LOG"
    printf '\\n' >> "$FAKE_CODESIGN_LOG"
    for arg in "$@"; do
        case "$arg" in
            --deep) deep=1 ;;
            --sign) sign=1 ;;
            --verify) verify=1 ;;
        esac
        last=$arg
    done
    if [ "$sign" = 1 ]; then
        if [ "${FAKE_CODESIGN_REFUSE:-0}" = 1 ]; then return 42; fi
        if [ -d "$last" ]; then
            mkdir -p "$last/Contents/_CodeSignature" || return 1
            : > "$last/Contents/_CodeSignature/CodeResources" || return 1
        else
            : > "$last.sealed" || return 1
        fi
    elif [ "$verify" = 1 ]; then
        if [ -d "$last" ]; then
            test -d "$last/Contents/_CodeSignature" || return 1
            if [ "$deep" = 1 ]; then
                test -f "$last/Contents/MacOS/muxhaven-host.sealed" || return 1
                test -f "$last/Contents/Helpers/muxhaven-hook.sealed" || return 1
                test -f "$last/Contents/Helpers/muxhaven-agent.sealed" || return 1
            fi
        else
            test -f "$last.sealed" || return 1
        fi
    fi
    return 0
}
''')
        env = {
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "BASH_ENV": str(bash_env),
            "SRCROOT": str(release),
            "TARGET_BUILD_DIR": str(install),
            "BUILT_PRODUCTS_DIR": str(products),
            "CONTENTS_FOLDER_PATH":
                "MuxHaven.app/Contents",
            "TARGET_TEMP_DIR": str(temporary),
            "CONFIGURATION": "Release",
            "MACOSX_DEPLOYMENT_TARGET": "26.0",
            "SWIFT_VERSION": "6.0",
            "ARCHS": "arm64",
            "CODE_SIGNING_ALLOWED": signing_allowed,
            "EXPANDED_CODE_SIGN_IDENTITY": identity,
            "ENABLE_HARDENED_RUNTIME": hardened_runtime,
            "FAKE_CODESIGN_LOG": str(log),
            "FAKE_CODESIGN_REFUSE": "1" if refuse_sign else "0",
        }
        return {
            "env": env,
            "log": log,
            "support": contents / "Helpers/MuxHavenHostRuntime.app",
            "desktop": install / "MuxHaven.app",
            "observer": contents / "Helpers/muxhaven-observe",
            "artifact": artifact,
            "host": embedded_host.read_bytes(),
            "hook": embedded_hook.read_bytes(),
            "agent": embedded_agent.read_bytes(),
            "products": products,
            "temporary": temporary,
        }

    def run_phase(self, root, **fixture_options):
        fixture = self.make_fixture(root, **fixture_options)
        return fixture, self.run_fixture(fixture)

    def run_fixture(self, fixture):
        project = self.PHASE.parent / "MuxHaven.xcodeproj/project.pbxproj"
        xml = subprocess.check_output(
            ["/usr/bin/plutil", "-convert", "xml1", "-o", "-", str(project)], timeout=10)
        objects = plistlib.loads(xml)["objects"]
        app, = (target for target in objects.values()
                if target["isa"] == "PBXNativeTarget" and target["name"] == "MuxHaven")
        phase, = (objects[identity] for identity in app["buildPhases"]
                  if objects[identity].get("name") == "Assemble Host support app and pinned observation helper")
        return subprocess.run(
            [phase["shellPath"], "-c", phase["shellScript"]],
            capture_output=True, text=True, timeout=120, env=fixture["env"])

    def codesign_calls(self, fixture):
        log = fixture["log"]
        if not log.exists():
            return []
        return [[part for part in line.split("\t") if part]
                for line in log.read_text().splitlines() if line]

    def file_state(self, path):
        # Reads can update atime; track identity, permissions, writes and content.
        info = path.lstat()
        return (info.st_dev, info.st_ino, info.st_mode, info.st_uid, info.st_gid,
                info.st_size, info.st_mtime_ns, info.st_ctime_ns,
                path.readlink() if path.is_symlink() else path.read_bytes())

    def seal_desktop(self, fixture):
        result = subprocess.run(
            ["/bin/bash", "-c",
             '/usr/bin/codesign --force --sign "$IDENTITY" --options runtime "$APP"'],
            capture_output=True, text=True, timeout=60,
            env={**fixture["env"], "IDENTITY": "FAKE-CODE-SIGN-IDENTITY",
                 "APP": str(fixture["desktop"])})
        self.assertEqual(result.returncode, 0,
                         result.stdout[-4000:] + result.stderr[-4000:])

    def test_xcode_phase_uses_embedded_tool_copies(self):
        if sys.platform != "darwin":
            self.skipTest("the production Xcode phase runs on macOS")
        with tempfile.TemporaryDirectory() as temporary:
            fixture, result = self.run_phase(
                Path(temporary), signing_allowed="NO", identity="")
            self.assertEqual(result.returncode, 0,
                             result.stdout[-4000:] + result.stderr[-4000:])
            support = fixture["support"]
            host = support / "Contents/MacOS/muxhaven-host"
            hook = support / "Contents/Helpers/muxhaven-hook"
            agent = support / "Contents/Helpers/muxhaven-agent"
            self.assertEqual(host.read_bytes(), fixture["host"],
                             "support Host did not come from the embedded copy")
            self.assertEqual(hook.read_bytes(), fixture["hook"],
                             "support hook did not come from the embedded copy")
            self.assertEqual(agent.read_bytes(), fixture["agent"],
                             "support agent helper did not come from the embedded copy")
            self.assertNotEqual(
                host.read_bytes(), (fixture["products"] / "muxhaven-host").read_bytes(),
                "support Host was sourced from the unembedded product")
            self.assertEqual(host.stat().st_mode & 0o777, 0o700)
            self.assertEqual(hook.stat().st_mode & 0o777, 0o700)
            self.assertEqual(agent.stat().st_mode & 0o777, 0o700)
            self.assertTrue((support / "Contents/Resources/MuxHaven_MuxHavenIngress.bundle/Contents/Resources/ClaudeAgentOrchestrationPrompt.md").is_file())
            self.assertEqual(fixture["observer"].read_bytes(), fixture["artifact"].read_bytes())
            self.assertFalse((support / "Contents/Helpers/muxhaven-observe").exists())
            self.assertIn("Assembled %s" % support, result.stdout)
            self.assertFalse(fixture["log"].exists()
                              and fixture["log"].read_text(),
                              "an unsigned build context invoked codesign")

    def test_xcode_phase_accepts_archive_product_symlinks_via_embedded_copies(self):
        if sys.platform != "darwin":
            self.skipTest("the production Xcode phase runs on macOS")
        with tempfile.TemporaryDirectory() as temporary:
            fixture = self.make_fixture(
                Path(temporary), signing_allowed="YES",
                identity="FAKE-CODE-SIGN-IDENTITY", archive_symlinks=True)
            products = [fixture["products"] / name
                        for name in ("muxhaven-host", "muxhaven-hook", "muxhaven-agent")]
            before = [(self.file_state(path), self.file_state(path.resolve()))
                      for path in products]
            result = self.run_fixture(fixture)
            self.assertEqual(result.returncode, 0,
                             result.stdout[-4000:] + result.stderr[-4000:])
            support = fixture["support"]
            host = support / "Contents/MacOS/muxhaven-host"
            hook = support / "Contents/Helpers/muxhaven-hook"
            agent = support / "Contents/Helpers/muxhaven-agent"
            self.assertEqual(host.read_bytes(), fixture["host"])
            self.assertEqual(hook.read_bytes(), fixture["hook"])
            self.assertEqual(agent.read_bytes(), fixture["agent"])
            for path, snapshot in zip(products, before):
                self.assertTrue(path.is_symlink())
                self.assertEqual(
                    (self.file_state(path), self.file_state(path.resolve())),
                    snapshot, "Archive product link or original target was modified")
                self.assertNotEqual(path.read_bytes(), fixture[
                    "host" if path.name == "muxhaven-host" else
                    "hook" if path.name == "muxhaven-hook" else "agent"])
            calls = self.codesign_calls(fixture)
            signs = [call for call in calls if "--sign" in call]
            self.assertEqual([Path(call[-1]) for call in signs],
                             [hook, agent, host, support, fixture["observer"]])
            for call in signs:
                self.assertEqual(call[call.index("--sign") + 1],
                                 "FAKE-CODE-SIGN-IDENTITY")
            self.assertTrue(any("--deep" in call and "--verify" in call
                                and call[-1] == str(support) for call in calls))
            self.assertIn("Assembled %s" % support, result.stdout.splitlines())
            self.assertEqual(
                sorted(path.name for path in fixture["temporary"].iterdir()),
                ["host-settings.json", "host-support-inputs.foreign"],
                "phase leaked its private products stage or removed foreign inputs")
            self.assertEqual(
                (fixture["temporary"] / "host-support-inputs.foreign/keep").read_bytes(),
                b"unrelated temporary input\n")

    def test_xcode_phase_refuses_symlinked_embedded_inputs_without_effects(self):
        if sys.platform != "darwin":
            self.skipTest("the production Xcode phase runs on macOS")
        with tempfile.TemporaryDirectory() as temporary:
            for relative in ("Contents/MacOS/muxhaven-host",
                             "Contents/Helpers/muxhaven-hook",
                             "Contents/Helpers/muxhaven-agent"):
                with self.subTest(embedded=relative):
                    fixture = self.make_fixture(
                        Path(temporary) / Path(relative).name,
                        signing_allowed="YES", identity="FAKE-CODE-SIGN-IDENTITY")
                    embedded = fixture["desktop"] / relative
                    target = fixture["products"] / embedded.name
                    embedded.unlink()
                    embedded.symlink_to(target)
                    before = (self.file_state(target), self.file_state(embedded))
                    # Validation must precede removal of a published incremental
                    # runtime, writing settings, staging inputs or signing.
                    support = fixture["support"]
                    support.mkdir()
                    marker = support / "keep"
                    marker.write_bytes(b"existing published runtime\n")
                    result = self.run_fixture(fixture)
                    self.assertNotEqual(result.returncode, 0,
                                        "a symlinked embedded input was accepted")
                    self.assertIn("embedded", result.stderr)
                    self.assertEqual(marker.read_bytes(), b"existing published runtime\n")
                    self.assertEqual((self.file_state(target), self.file_state(embedded)),
                                     before, "refusal mutated the embedded input or target")
                    self.assertFalse(fixture["log"].exists())
                    self.assertEqual(
                        [path.name for path in fixture["temporary"].iterdir()],
                        ["host-support-inputs.foreign"])

    def test_xcode_phase_refuses_symlinked_ingress_contents_before_removing_signature(self):
        if sys.platform != "darwin":
            self.skipTest("the production Xcode phase runs on macOS")
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fixture = self.make_fixture(root, signing_allowed="NO", identity="")
            bundle = (fixture["desktop"] /
                      "Contents/Resources/MuxHaven_MuxHavenIngress.bundle")
            outside = root / "outside-ingress" / "Contents"
            (outside / "Resources").mkdir(parents=True)
            (outside / "Resources/ClaudeAgentOrchestrationPrompt.md").write_text(
                "outside prompt\n")
            signature = outside / "_CodeSignature/CodeResources"
            signature.parent.mkdir()
            signature.write_text("synthetic outside signature\n")
            before = self.file_state(signature)
            shutil.rmtree(bundle / "Contents")
            (bundle / "Contents").symlink_to(outside)
            result = self.run_fixture(fixture)
            self.assertNotEqual(result.returncode, 0,
                                "a symlinked Ingress Contents was accepted")
            self.assertIn("symlink", result.stderr)
            self.assertTrue(signature.is_file(),
                            "refusal removed the outside signature")
            self.assertEqual(self.file_state(signature), before,
                             "refusal modified the outside signature")
            self.assertFalse(fixture["support"].exists())
            self.assertFalse(fixture["log"].exists() and fixture["log"].read_text())
            self.assertEqual(
                [path.name for path in fixture["temporary"].iterdir()],
                ["host-support-inputs.foreign"])

    def test_xcode_phase_refuses_symlinked_built_ingress_before_desktop_stage(self):
        if sys.platform != "darwin":
            self.skipTest("the production Xcode phase runs on macOS")
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fixture = self.make_fixture(root, signing_allowed="NO", identity="")
            bundle = (fixture["desktop"] /
                      "Contents/Resources/MuxHaven_MuxHavenIngress.bundle")
            shutil.rmtree(bundle)
            outside = root / "outside-built-ingress" / "Contents"
            (outside / "Resources").mkdir(parents=True)
            (outside / "Resources/ClaudeAgentOrchestrationPrompt.md").write_text(
                "outside prompt\n")
            signature = outside / "_CodeSignature/CodeResources"
            signature.parent.mkdir()
            signature.write_text("synthetic outside signature\n")
            before = self.file_state(signature)
            built = (Path(fixture["env"]["BUILT_PRODUCTS_DIR"]) /
                     "MuxHaven_MuxHavenIngress.bundle")
            built.mkdir()
            (built / "Contents").symlink_to(outside)
            result = self.run_fixture(fixture)
            self.assertNotEqual(result.returncode, 0,
                                "a symlinked built Ingress bundle was accepted")
            self.assertIn("symlink", result.stderr)
            self.assertTrue(signature.is_file(),
                            "refusal removed the outside signature")
            self.assertEqual(self.file_state(signature), before,
                             "refusal modified the outside signature")
            self.assertFalse(bundle.exists() or bundle.is_symlink())
            self.assertFalse(fixture["support"].exists())
            self.assertFalse(fixture["log"].exists() and fixture["log"].read_text())
            self.assertEqual(
                [path.name for path in fixture["temporary"].iterdir()],
                ["host-support-inputs.foreign"])

    def test_xcode_phase_fails_without_staged_observer_even_with_a_stale_copy(self):
        if sys.platform != "darwin":
            self.skipTest("the production Xcode phase runs on macOS")
        with tempfile.TemporaryDirectory() as temporary:
            for stale in (False, True):
                with self.subTest(stale=stale):
                    fixture = self.make_fixture(
                        Path(temporary) / str(stale), signing_allowed="NO", identity="")
                    fixture["artifact"].unlink()
                    if stale:
                        self.write(fixture["observer"], "stale desktop observer\n", 0o755)
                    result = self.run_fixture(fixture)
                    self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                    self.assertIn("Cloud-staged Rust observation helper is missing", result.stderr)
                    self.assertNotIn(f"Assembled {fixture['support']}", result.stdout.splitlines())

    def test_xcode_phase_signs_nested_support_in_current_xcode_context(self):
        if sys.platform != "darwin":
            self.skipTest("the production Xcode phase runs on macOS")
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fixture, result = self.run_phase(
                root / "signed", signing_allowed="YES",
                identity="FAKE-CODE-SIGN-IDENTITY")
            self.assertEqual(result.returncode, 0,
                             result.stdout[-4000:] + result.stderr[-4000:])
            support = fixture["support"]
            hook = support / "Contents/Helpers/muxhaven-hook"
            agent = support / "Contents/Helpers/muxhaven-agent"
            host = support / "Contents/MacOS/muxhaven-host"
            calls = self.codesign_calls(fixture)
            signs = [call for call in calls if "--sign" in call]
            signed = [Path(call[-1]) for call in signs]
            self.assertEqual(
                [path for path in signed if path in (hook, agent, host, support)],
                [hook, agent, host, support],
                f"nested signing order is not hook -> agent helper -> Host -> support: {signed}")
            self.assertTrue((hook.parent / (hook.name + ".sealed")).is_file())
            self.assertTrue((agent.parent / (agent.name + ".sealed")).is_file())
            self.assertTrue((host.parent / (host.name + ".sealed")).is_file())
            self.assertTrue(
                (support / "Contents/_CodeSignature/CodeResources").is_file())
            verification = [call for call in calls if "--verify" in call]
            self.assertTrue(
                any(call[-1] == str(support) and "--deep" in call
                    for call in verification),
                "support app was not verified as a sealed artifact")

            self.seal_desktop(fixture)
            calls = self.codesign_calls(fixture)
            outer = [index for index, call in enumerate(calls)
                     if "--sign" in call and call[-1] == str(fixture["desktop"])]
            self.assertEqual(len(outer), 1, f"outer desktop seal count: {outer}")
            outer_index = outer[0]
            for path in (hook, agent, host, support):
                index = next(index for index, call in enumerate(calls)
                             if "--sign" in call and call[-1] == str(path))
                self.assertLess(index, outer_index)
            self.assertTrue(
                any("--verify" in call and call[-1] == str(support)
                    and index < outer_index
                    for index, call in enumerate(calls)),
                "support app verification did not precede the desktop seal")

            missing, missing_result = self.run_phase(
                root / "missing-context", signing_allowed="YES", identity="")
            self.assertNotEqual(
                missing_result.returncode, 0,
                "a signed Xcode context without a resolved identity was accepted")
            self.assertIn("Refusing", missing_result.stderr)
            self.assertFalse(missing["log"].exists()
                             and missing["log"].read_text())

            refused, refused_result = self.run_phase(
                root / "refused-sign", signing_allowed="YES",
                identity="FAKE-CODE-SIGN-IDENTITY", refuse_sign=True)
            self.assertNotEqual(refused_result.returncode, 0,
                                "a refused codesign was reported as success")
            # The assembler prints its own `Assembled <path> key=...` line; only
            # the phase's exact success line proves the signing step completed.
            self.assertNotIn("Assembled %s" % refused["support"],
                             refused_result.stdout.splitlines(),
                             "a refused codesign printed the phase success line")
            self.assertTrue([call for call in self.codesign_calls(refused)
                             if "--sign" in call])
            self.assertFalse(
                (refused["support"] / "Contents/_CodeSignature/CodeResources").exists(),
                "a refused codesign still sealed the support app")

            plain, plain_result = self.run_phase(
                root / "no-hardened-runtime", signing_allowed="YES",
                identity="FAKE-CODE-SIGN-IDENTITY", hardened_runtime="NO")
            self.assertEqual(plain_result.returncode, 0,
                             plain_result.stdout[-4000:] + plain_result.stderr[-4000:])
            self.assertFalse(
                any("--options" in call for call in self.codesign_calls(plain)),
                "a build without hardened runtime passed --options")


class LocalIdentityTests(unittest.TestCase):
    def test_local_desktop_identity_matches_development_runtime_namespace(self):
        desktop = plistlib.loads(DESKTOP_INFO.read_bytes())
        runtime = plistlib.loads(RUNTIME_INFO.read_bytes())
        legacy = plistlib.loads(LEGACY_TEMPLATE.read_bytes())
        distribution = plistlib.loads(DISTRIBUTION_LEGACY_TEMPLATE.read_bytes())
        desktop_id = desktop.get("CFBundleIdentifier")
        runtime_namespace = runtime.get(DEPLOYMENT_KEY)
        self.assertEqual(desktop_id, DEVELOPMENT_NAMESPACE,
                         "local desktop must not claim the production bundle identity")
        self.assertEqual(runtime_namespace, DEVELOPMENT_NAMESPACE)
        self.assertEqual(desktop_id, runtime_namespace)
        self.assertNotEqual(desktop_id, PRODUCTION_NAMESPACE)
        self.assertNotEqual(runtime_namespace, PRODUCTION_NAMESPACE)
        self.assertEqual(legacy.get("Label"), DEVELOPMENT_NAMESPACE + ".host")
        self.assertEqual(legacy.get("ProgramArguments"),
                         ["muxhaven-host", "--namespace", DEVELOPMENT_NAMESPACE])
        self.assertEqual(distribution.get("Label"), PRODUCTION_NAMESPACE + ".host")
        self.assertEqual(distribution.get("ProgramArguments"),
                         ["muxhaven-host", "--namespace", PRODUCTION_NAMESPACE])
        build_script = (ROOT / "scripts/build-app.sh").read_text()
        namespaces = re.findall(r"--namespace\s+(\S+)", build_script)
        self.assertEqual(namespaces, [DEVELOPMENT_NAMESPACE],
                         "local assembly must request exactly the development namespace")


class HostedBuildPrepTests(unittest.TestCase):
    def test_reviewed_toolchain_plugin_and_rust_are_prepared_in_the_build_job(self):
        script = (ROOT / "scripts/release/prepare-build.sh").read_text()
        for token in ("artifact.py\" validate-toolchain",
                      "artifact.py\" trust-pinned-plugin",
                      "static.rust-lang.org/rustup/archive/1.29.3/",
                      "63752a1919a3a4793173ec70f8f212621a7ce38ba6a246095984482f4de20f9f",
                      "shasum -a 256",
                      "--component rustfmt --component clippy",
                      "target add aarch64-apple-darwin",
                      "build-observe-helper.sh",
                      '--output "$rust_root/muxhaven-observe"',
                      "MACOSX_DEPLOYMENT_TARGET=26.0"):
            self.assertIn(token, script)
        self.assertNotIn("cargo test", script,
                         "release preparation must not repeat the Rust test suite")
        self.assertNotIn("pinned_tool", script)
        self.assertFalse((ROOT / "ci_scripts").exists(),
                         "Cloud ci_scripts must not remain in the hosted release tree")


class PackagingInventoryTests(unittest.TestCase):
    def test_package_script_consumes_the_hosted_archive_and_known_output(self):
        text = RELEASE_PACKAGE.read_text()
        self.assertIn('archive_root=${1:-}', text)
        self.assertIn('output_dir=${2:-}', text)
        self.assertIn('Products/Applications/MuxHaven.app', text)
        self.assertIn('MUXHAVEN_BUILD_NUMBER', text)
        self.assertIn('prepare-secrets', text)
        self.assertIn('write-manifest', text)
        self.assertIn('validate-assets', text)
        for token in ('CI_ARCHIVE_PATH', 'CI_XCODE_CLOUD', 'RELEASE_GITHUB_TOKEN',
                      'ASC_PRIVATE_KEY_BASE64', 'cloud-upload.py'):
            self.assertNotIn(token, text)

    def test_package_script_refuses_missing_paths_before_native_work(self):
        env = {"PATH": os.environ.get("PATH", ""), "HOME": os.environ["HOME"]}
        result = subprocess.run(["/bin/bash", str(RELEASE_PACKAGE)], env=env,
                                capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("archive", result.stderr.lower())

    def test_release_source_list_includes_all_new_app_swift(self):
        project = (ROOT / "release/MuxHaven.xcodeproj/project.pbxproj").read_text()
        for directory in ("Apps/MuxHavenMac", "Apps/MuxHavenHostService",
                          "Apps/MuxHavenHook"):
            for source in sorted((ROOT / directory).rglob("*.swift")):
                name = source.name
                with self.subTest(source=source.relative_to(ROOT).as_posix()):
                    self.assertIn(f"/* {name} in Sources */", project,
                                  f"{name} is missing from the native source inventory")


class LocalNetworkPurposeTests(unittest.TestCase):
    """Static packaging check for the LAN-local-network opt-in purpose.

    The responsible bundles are: the development app (local assembly through
    scripts/build-app.sh), the distribution app (release project via
    release/project.yml), and the staged Host support template (shared by both
    assembly paths through scripts/app/assemble-host-runtime.sh).
    """

    RECIPES = {
        "development app": ROOT / "scripts/app/Info.plist",
        "distribution app": ROOT / "release/Info.plist",
        "staged Host support template": ROOT / "scripts/app/HostRuntime-Info.plist",
    }

    def test_package_recipes_declare_opt_in_local_network_purpose_without_wildcards(self):
        purposes = {}
        for label, path in self.RECIPES.items():
            with self.subTest(recipe=label):
                info = plistlib.loads(path.read_bytes())
                self.assertIn("NSLocalNetworkUsageDescription", info)
                purpose = info.get("NSLocalNetworkUsageDescription")
                self.assertIsInstance(purpose, str)
                self.assertTrue(purpose.strip())
                # No wildcard/Bonjour declaration: pairing uses an explicitly
                # chosen address and mutual TLS, never auto-discovery.
                self.assertNotIn("NSBonjourServices", info)
                self.assertNotIn("NSIncludesSubdomains", info)
                purposes[label] = purpose.strip()
        self.assertEqual(len(set(purposes.values())), 1,
                         "all staged app bundles must share one local network purpose")

    def test_packaging_paths_use_checked_in_recipes(self):
        build_script = (ROOT / "scripts/build-app.sh").read_text()
        self.assertIn('cp "$root/scripts/app/Info.plist" "$app/Contents/Info.plist"', build_script)
        project = RELEASE_PROJECT.read_text()
        self.assertIn('INFOPLIST_FILE: Info.plist', project)
        assembler = (ROOT / "scripts/app/assemble-host-runtime.sh").read_text()
        self.assertIn('template_info="$root/scripts/app/HostRuntime-Info.plist"', assembler)
        support_phase = (ROOT / "release/assemble-support-app.sh").read_text()
        self.assertIn("scripts/app/assemble-host-runtime.sh", support_phase)


if __name__ == "__main__":
    unittest.main()
