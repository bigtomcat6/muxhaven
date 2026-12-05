#!/usr/bin/env python3
"""Validate the hosted build, sign metadata, and emit release assets.

This helper never contacts GitHub. The build job runs it without a GitHub
credential; publication is performed separately by release.py.
"""

import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import stat
import subprocess
import sys
import tempfile
import uuid


CANONICAL_REPOSITORY = "bigtomcat6/muxhaven"
TEAM = "XD63JV858G"
TAG = re.compile(r"v0\.1\.(0|[1-9][0-9]*)\Z")
SHA = re.compile(r"[0-9a-f]{40}\Z")
# The archived v0.1.20 DMG was measured as decimal CFBundleVersion "59".
VERSION_FLOOR = 20
ARCHIVED_BUILD = 59
SWIFTTERM_URL = "https://github.com/bigtomcat6/SwiftTerm"
PINNED_PLUGIN = {"packageIdentity": "swiftterm", "targetName": "SwiftTermBuildInfoPlugin",
                 "fingerprint": "2f757cbc0ead70a690fcf8c9776a32ed679314f1"}
PLUGIN_PIN_FILES = ("Package.resolved", "MuxHavenRelease.xcworkspace/xcshareddata/swiftpm/Package.resolved",
                    "release/MuxHaven.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved")
MAX_DMG = 2 * 1024 ** 3
INGRESS_BUNDLE = "MuxHaven_MuxHavenIngress.bundle"
INGRESS_PROMPT = "ClaudeAgentOrchestrationPrompt.md"
DESKTOP_PAYLOAD_MISSING = "Archive is missing a required app helper or resource"
SUPPORT_PAYLOAD_MISSING = "Host support app is missing its Host, hook, agent helper, or prompt"


class ReleaseError(Exception):
    """A release precondition was not satisfied."""


def require(condition, message):
    if not condition:
        raise ReleaseError(message)


def valid_uuid(value):
    try:
        return isinstance(value, str) and str(uuid.UUID(value)) == value.lower()
    except (ValueError, AttributeError):
        return False


def version_for_tag(tag):
    require(isinstance(tag, str) and TAG.fullmatch(tag), "Release tag must be canonical v0.1.x")
    return tag[1:]


def build_number(tag):
    version_for_tag(tag)
    patch = int(TAG.fullmatch(tag).group(1))
    require(patch >= VERSION_FLOOR, "Release version precedes the archived measured build")
    return ARCHIVED_BUILD + (patch - VERSION_FLOOR)


def validate_environment(env, head):
    require(env.get("GITHUB_ACTIONS") == "true", "Release helper runs only in GitHub Actions")
    require(env.get("GITHUB_REPOSITORY") == CANONICAL_REPOSITORY,
            "Release helper requires the canonical repository")
    require(env.get("GITHUB_EVENT_NAME") == "workflow_dispatch",
            "Release helper requires a manual workflow dispatch")
    require(env.get("GITHUB_REF") == "refs/heads/main",
            "Release helper requires the canonical default branch")
    source = env.get("MUXHAVEN_SOURCE_SHA", "")
    require(bool(SHA.fullmatch(source)), "MUXHAVEN_SOURCE_SHA must be a full lowercase commit SHA")
    require(bool(SHA.fullmatch(head or "")) and source == head,
            "Checked-out Git HEAD differs from the reserved source SHA")
    for field in ("GITHUB_RUN_ID", "GITHUB_RUN_ATTEMPT"):
        require(bool(re.fullmatch(r"[1-9][0-9]*", env.get(field, ""))),
                "Missing or invalid " + field)
    tag = env.get("MUXHAVEN_RELEASE_TAG", "")
    require(bool(TAG.fullmatch(tag)), "Release tag must be canonical v0.1.x")
    version = tag[1:]
    require(env.get("MUXHAVEN_RELEASE_VERSION") == version, "Release version differs from its tag")
    build = env.get("MUXHAVEN_BUILD_NUMBER", "")
    require(bool(re.fullmatch(r"[1-9][0-9]*", build))
            and int(build) == build_number(tag),
            "Release build number does not match the measured archive mapping")
    return {"repository": CANONICAL_REPOSITORY, "commit": head, "tag": tag,
            "version": version, "build": build,
            "run_id": int(env["GITHUB_RUN_ID"]),
            "run_attempt": int(env["GITHUB_RUN_ATTEMPT"]),
            "ref": "refs/heads/main"}


def validate_toolchain(xcode, macos):
    # The release runs on the official GitHub-hosted xcode-27 image (macOS 27.0.1),
    # which preinstalls Xcode 27.2 at this exact build and needs no provisioning.
    require(xcode.strip() == "Xcode 27.2\nBuild version 27B52",
            "Release requires Xcode 27.2 build 27B52")
    require(bool(re.fullmatch(r"[0-9]+(?:\.[0-9]+){0,2}", macos.strip()))
            and int(macos.strip().split(".")[0]) >= 27,
            "Release requires macOS 27 or newer")


def regular_json(path, base):
    """Read bounded regular JSON without following any in-scope symlink."""
    current = base
    require(base.is_dir() and not base.is_symlink(), "Invalid plugin trust or package pin directory")
    for part in path.relative_to(base).parts:
        current = current / part
        require(not current.is_symlink(), "Plugin trust and package pins must not use symlinks")
    def unique_keys(pairs):
        value = {}
        for key, item in pairs:
            require(key not in value, "Duplicate JSON keys in plugin trust or package pins")
            value[key] = item
        return value
    try:
        require(stat.S_ISREG(path.lstat().st_mode), "Plugin trust and package pins must be regular files")
        descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(descriptor, "rb") as stream:
            require(stat.S_ISREG(os.fstat(stream.fileno()).st_mode),
                    "Plugin trust and package pins must be regular files")
            raw = stream.read(1024 * 1024 + 1)
        require(len(raw) <= 1024 * 1024, "Plugin trust or package pins exceed the byte limit")
        return json.loads(raw, object_pairs_hook=unique_keys)
    except (OSError, ValueError) as error:
        raise ReleaseError("Invalid plugin trust or package pin JSON") from error


def trust_pinned_plugin(repository, home):
    """Approve one reviewed plugin revision while retaining fingerprint checks."""
    baseline = None
    for relative in PLUGIN_PIN_FILES:
        value = regular_json(repository / relative, repository)
        require(isinstance(value, dict) and type(value.get("version")) is int and value["version"] == 3
                and isinstance(value.get("pins"), list), "Invalid package pin schema for plugin trust")
        pins = value["pins"]
        require(all(isinstance(pin, dict) and isinstance(pin.get("identity"), str)
                    and bool(pin["identity"]) and pin.get("kind") == "remoteSourceControl"
                    and isinstance(pin.get("location"), str) and bool(pin["location"])
                    and isinstance(pin.get("state"), dict) and isinstance(pin["state"].get("revision"), str)
                    and SHA.fullmatch(pin["state"]["revision"]) for pin in pins),
                "Invalid package pin entries for plugin trust")
        require(len({pin["identity"] for pin in pins}) == len(pins), "Duplicate package pin identities")
        selected = [pin for pin in pins if pin["identity"] == PINNED_PLUGIN["packageIdentity"]]
        require(len(selected) == 1 and selected[0]["location"] == SWIFTTERM_URL
                and selected[0]["state"]["revision"] == PINNED_PLUGIN["fingerprint"],
                "SwiftTerm plugin trust requires the exact reviewed remote and revision")
        pins = sorted(pins, key=lambda pin: pin["identity"])
        require(baseline is None or pins == baseline, "Root, workspace and project package pins disagree")
        baseline = pins

    require(home.is_dir() and not home.is_symlink(), "Invalid hosted build home directory for plugin trust")
    security = home / "Library/org.swift.swiftpm/security"
    current = home
    for part in security.relative_to(home).parts:
        current = current / part
        require(not current.is_symlink() and (not current.exists() or current.is_dir()),
                "Plugin trust directory must not be a symlink or non-directory")
    path = security / "plugins.json"
    require(not path.is_symlink(), "Plugin trust file must not be a symlink")
    entries = regular_json(path, home) if path.exists() else []
    require(isinstance(entries, list) and all(isinstance(entry, dict)
            and set(entry) == set(PINNED_PLUGIN) and all(isinstance(item, str) and item
            for item in entry.values()) for entry in entries), "Malformed existing plugin trust entries")
    matches = [entry for entry in entries if entry["packageIdentity"] == PINNED_PLUGIN["packageIdentity"]
               and entry["targetName"] == PINNED_PLUGIN["targetName"]]
    require(len(matches) <= 1 and (not matches or matches[0] == PINNED_PLUGIN),
            "Existing SwiftTerm plugin trust conflicts with the reviewed fingerprint")
    if matches:
        return path
    entries.append(dict(PINNED_PLUGIN))
    security.mkdir(parents=True, exist_ok=True, mode=0o700)
    descriptor, temporary = tempfile.mkstemp(prefix=".plugins-", suffix=".json", dir=security)
    try:
        with os.fdopen(descriptor, "w") as stream:
            json.dump(entries, stream, indent=2, sort_keys=True)
            stream.write("\n")
        require(not path.is_symlink(), "Plugin trust file became a symlink")
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)
    return path


def prepare_secrets(directory, env):
    """Decode the P12 and raw Team API key into private files without logging."""
    try:
        require(directory.is_dir() and not directory.is_symlink(), "Invalid private signing directory")
        p12 = base64.b64decode(env["DEVELOPER_ID_P12_BASE64"], validate=True)
        require(0 < len(p12) <= 1024 * 1024, "Invalid signing or notarization secret")
        require(valid_uuid(env["ASC_ISSUER_ID"]) and bool(re.fullmatch(r"[A-Z0-9]{10}", env["ASC_KEY_ID"])),
                "Invalid signing or notarization secret")
        key = env["ASC_PRIVATE_KEY"]
        require(isinstance(key, str) and len(key) <= 16384, "Invalid signing or notarization secret")
        try:
            key.encode("ascii")
        except UnicodeEncodeError:
            raise ReleaseError("Invalid signing or notarization secret") from None
        begin = "-" * 5 + "BEGIN PRIVATE KEY" + "-" * 5
        end = "-" * 5 + "END PRIVATE KEY" + "-" * 5
        lines = key.replace("\r\n", "\n").strip("\n").splitlines()
        require(len(lines) >= 3 and lines[0] == begin and lines[-1] == end
                and key.rstrip("\n").endswith(end),
                "Invalid signing or notarization secret")
        try:
            base64.b64decode("".join(lines[1:-1]), validate=True)
        except ValueError:
            raise ReleaseError("Invalid signing or notarization secret") from None
        auth_key = ("\n".join(lines) + "\n").encode("ascii")
        # Validate both inputs before writing either file. The staging directory
        # is private; exclusive creation also refuses preexisting secret files.
        for name, value in (("signing.p12", p12), ("AuthKey.p8", auth_key)):
            descriptor = os.open(directory / name, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(descriptor, "wb") as stream:
                stream.write(value)
    except KeyError as error:
        raise ReleaseError("Invalid signing or notarization secret") from error
    except (ValueError, OSError) as error:
        raise ReleaseError("Invalid signing or notarization secret") from error


def accepted_notary_result(path):
    try:
        raw = path.read_bytes()
        require(len(raw) <= 16384, "Oversized notarization response")
        value = json.loads(raw)
    except (OSError, ValueError) as error:
        raise ReleaseError("Invalid notarization response") from error
    require(isinstance(value, dict) and value.get("status") == "Accepted" and valid_uuid(value.get("id")),
            "Notarization did not return an Accepted submission")
    return str(uuid.UUID(value["id"]))


def digest_file(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def manifest_for(directory, env, head, app_id, dmg_id):
    identity = validate_environment(env, head)
    require(valid_uuid(app_id) and valid_uuid(dmg_id), "Invalid notarization submission ID")
    name = "MuxHaven-" + identity["version"] + "-macOS-arm64.dmg"
    path = directory / name
    require(path.is_file() and not path.is_symlink() and path.stat().st_size > 0, "Missing final DMG")
    return {"schema": 1, **identity, "team_id": TEAM, "min_macos": "26.0",
            "architecture": "arm64", "notary_app_id": app_id, "notary_dmg_id": dmg_id,
            "dmg": {"name": name, "size": path.stat().st_size, "sha256": digest_file(path)}}


def write_manifest(directory, env, head, app_id, dmg_id):
    manifest = manifest_for(directory, env, head, app_id, dmg_id)
    (directory / "release-manifest.json").write_text(
        json.dumps(manifest, indent=2, sort_keys=True) + "\n")
    (directory / "SHA256SUMS").write_text(
        manifest["dmg"]["sha256"] + "  " + manifest["dmg"]["name"] + "\n")
    return manifest


def validate_assets(directory, env, head):
    require(directory.is_dir() and not directory.is_symlink(), "Missing release artifact directory")
    try:
        raw = (directory / "release-manifest.json").read_bytes()
        require(len(raw) <= 16384, "Oversized release manifest")
        manifest = json.loads(raw)
        require(isinstance(manifest, dict), "Invalid release manifest")
        require(isinstance(manifest.get("dmg"), dict), "Invalid release DMG metadata")
        expected = manifest_for(directory, env, head, manifest.get("notary_app_id"),
                                manifest.get("notary_dmg_id"))
    except (OSError, ValueError, TypeError) as error:
        raise ReleaseError("Unable to read release manifest") from error
    require(type(manifest.get("schema")) is int and type(manifest.get("dmg", {}).get("size")) is int
            and manifest == expected, "Release manifest does not match the hosted identity and final DMG bytes")
    names = {manifest["dmg"]["name"], "SHA256SUMS", "release-manifest.json"}
    require({path.name for path in directory.iterdir()} == names,
            "Release must contain exactly the three distribution assets")
    require(all((directory / name).is_file() and not (directory / name).is_symlink() for name in names),
            "Distribution assets must be regular files")
    require((directory / "SHA256SUMS").read_text()
            == manifest["dmg"]["sha256"] + "  " + manifest["dmg"]["name"] + "\n",
            "SHA256SUMS does not match the final DMG")
    return manifest


def validate_source_receipt(app, env, head):
    path = app / "Contents/Resources/release-source.json"
    require(path.is_file() and not path.is_symlink(), "Archive is missing its source receipt")
    try:
        raw = path.read_bytes()
        require(len(raw) <= 4096, "Oversized archive source receipt")
        receipt = json.loads(raw)
    except (OSError, ValueError) as error:
        raise ReleaseError("Invalid archive source receipt") from error
    expected = {"schema": 2, **validate_environment(env, head)}
    require(isinstance(receipt, dict) and type(receipt.get("schema")) is int and receipt == expected,
            "Archive source receipt does not match the reserved hosted source and run")


def validate_bundle_info(info, identity, *, distribution=False):
    require(info.get("CFBundleIdentifier") == "org.muxhaven.local.app"
            and info.get("CFBundleExecutable") == "MuxHavenMac",
            "Unexpected app bundle identity")
    require(info.get("LSMinimumSystemVersion") == "26.0", "App bundle must require macOS 26.0")
    version = info.get("CFBundleVersion")
    require(isinstance(version, str) and bool(re.fullmatch(r"[1-9][0-9]*", version)),
            "CFBundleVersion must be a positive decimal string")
    if distribution:
        require(info.get("CFBundleShortVersionString") == identity["version"]
                and version == identity["build"],
                "Distribution version or build number does not match the hosted build")


def require_lstat(path, type_check, message):
    try:
        mode = path.lstat().st_mode
    except OSError as error:
        raise ReleaseError(message) from error
    require(type_check(mode), message)


def validate_ingress_bundle(app, resources, owner, missing_payload):
    """Check each ancestor from the app root before probing the native prompt."""
    directory = app
    for part in resources.relative_to(app).parts:
        directory /= part
        require_lstat(directory, stat.S_ISDIR,
                      f"{owner} Ingress path requires a directory without symlinks: "
                      f"{directory.relative_to(app)}")
    bundle = resources / INGRESS_BUNDLE
    require_lstat(bundle, stat.S_ISDIR, f"{owner} is missing a regular Ingress resource bundle")
    contents = bundle / "Contents"
    native = contents / "Resources"
    for directory in (contents, native):
        require_lstat(directory, stat.S_ISDIR,
                      f"{owner} Ingress resource bundle does not use the native layout: "
                      f"{directory.relative_to(app)}")
    prompt = native / INGRESS_PROMPT
    require_lstat(prompt, stat.S_ISREG,
                  f"{missing_payload}: Ingress requires a regular orchestration prompt at "
                  f"{prompt.relative_to(app)}")
    flat = bundle / INGRESS_PROMPT
    require(not flat.is_symlink() and not flat.exists(),
            f"{owner} Ingress resource bundle has an ambiguous flat prompt")
    for root, directories, files in os.walk(bundle, followlinks=False):
        for name in (*directories, *files):
            path = Path(root) / name
            require(not path.is_symlink(),
                    f"{owner} Ingress resource bundle contains a symlink")
            require(path.is_dir() or path.is_file(),
                    f"{owner} Ingress resource bundle contains an unsupported entry")


def validate_host_support(app):
    """Validate the nested, independent Host support app and its own identity."""
    runtime = app / "Contents/Helpers/MuxHavenHostRuntime.app"
    resources = runtime / "Contents/Resources"
    validate_ingress_bundle(app, resources, "Host support app", SUPPORT_PAYLOAD_MISSING)
    info_path = runtime / "Contents/Info.plist"
    require(info_path.is_file() and not info_path.is_symlink(),
            "Host support app is missing its Info.plist")
    with info_path.open("rb") as stream:
        info = plistlib.load(stream)
    namespace = info.get("MuxHavenDeploymentNamespace")
    require(namespace == "org.muxhaven.local.app",
            "Host support app has a non-distribution deployment namespace")
    require(info.get("CFBundleExecutable") == "muxhaven-host"
            and info.get("CFBundlePackageType") == "APPL"
            and info.get("LSMinimumSystemVersion") == "26.0",
            "Host support app has invalid bundle metadata")
    manifest_path = resources / "host-build.json"
    require(manifest_path.is_file() and not manifest_path.is_symlink(),
            "Host support app is missing its own build manifest")
    require(manifest_path.stat().st_size <= 1_048_576,
            "Host support manifest is oversized")
    try:
        manifest = json.loads(manifest_path.read_text())
    except (OSError, ValueError) as error:
        raise ReleaseError("Invalid Host support manifest") from error
    require(isinstance(manifest, dict)
            and type(manifest.get("schema")) is int and manifest["schema"] == 1
            and type(manifest.get("inputsSchema")) is int and manifest["inputsSchema"] == 1
            and isinstance(manifest.get("key"), str) and re.fullmatch(r"[0-9a-f]{64}", manifest["key"]),
            "Host support manifest has an invalid schema or key")
    key = manifest["key"]
    require(info.get("CFBundleIdentifier") == f"{namespace}.hostruntime.{key}",
            "Host support app identity does not match its own build manifest")
    require((runtime / "Contents/MacOS/muxhaven-host").is_file()
            and (runtime / "Contents/Helpers/muxhaven-hook").is_file()
            and (runtime / "Contents/Helpers/muxhaven-agent").is_file(),
            f"{SUPPORT_PAYLOAD_MISSING}: missing executable")
    for relative in ("release-source.json", "runtime-build.json"):
        require(not (resources / relative).exists(),
                "Host support app inherited desktop release provenance")
    agents = runtime / "Contents/Library/LaunchAgents"
    require(agents.is_dir() and not agents.is_symlink(),
            "Host support app is missing its launch agent")
    entries = sorted(path.name for path in agents.iterdir())
    label = f"{namespace}.host.{key}"
    require(entries == [label + ".plist"],
            "Host support app must contain exactly its build-qualified launch agent")
    with (agents / (label + ".plist")).open("rb") as stream:
        agent = plistlib.load(stream)
    require(agent.get("Label") == label
            and agent.get("BundleProgram") == "Contents/MacOS/muxhaven-host"
            and agent.get("ProgramArguments") == ["muxhaven-host", "--namespace", namespace],
            "Host support launch agent does not bind its build and namespace")


def inspect_app(app, env, head, *, distribution=False):
    identity = validate_environment(env, head)
    require_lstat(app, stat.S_ISDIR, "Archive is missing MuxHaven.app")
    validate_ingress_bundle(app, app / "Contents/Resources", "MuxHaven.app", DESKTOP_PAYLOAD_MISSING)
    validate_source_receipt(app, env, head)
    with (app / "Contents/Info.plist").open("rb") as stream:
        info = plistlib.load(stream)
    validate_bundle_info(info, identity, distribution=distribution)
    required = ["Contents/MacOS/MuxHavenMac", "Contents/MacOS/muxhaven-host", "Contents/Helpers/muxhaven-hook",
                "Contents/Helpers/muxhaven-agent",
                "Contents/Helpers/muxhaven-observe",
                "Contents/Library/LaunchAgents/MuxHavenHost.plist", "Contents/Resources/AppIcon.icns",
                "Contents/Resources/MuxHaven_MuxHavenMac.bundle"]
    require(all((app / path).exists() for path in required), DESKTOP_PAYLOAD_MISSING)
    with (app / "Contents/Library/LaunchAgents/MuxHavenHost.plist").open("rb") as stream:
        agent = plistlib.load(stream)
    require(agent.get("ProcessType") == "Interactive", "Terminal Host requires interactive scheduling")
    require(agent.get("Label") == "org.muxhaven.local.app.host"
            and agent.get("BundleProgram") == "Contents/MacOS/muxhaven-host"
            and agent.get("ProgramArguments") == ["muxhaven-host", "--namespace", "org.muxhaven.local.app"],
            "Terminal Host launch agent does not match the distribution namespace")
    validate_host_support(app)
    # The package has no third-party dynamic frameworks. Inspect every Mach-O
    # against the exact expected inventory, not just the legacy entry points,
    # so extra or replaced code cannot escape the checks.
    runtime = "Contents/Helpers/MuxHavenHostRuntime.app"
    expected_macho = {
        "Contents/MacOS/MuxHavenMac",
        "Contents/MacOS/muxhaven-host",
        "Contents/Helpers/muxhaven-hook",
        "Contents/Helpers/muxhaven-agent",
        "Contents/Helpers/muxhaven-observe",
        runtime + "/Contents/MacOS/muxhaven-host",
        runtime + "/Contents/Helpers/muxhaven-hook",
        runtime + "/Contents/Helpers/muxhaven-agent",
    }
    macho_paths = set()
    for path in app.rglob("*"):
        if path.is_symlink():
            require(path.resolve().is_relative_to(app.resolve()), "App contains an external symlink")
        if not path.is_file() or path.is_symlink():
            continue
        relative = path.relative_to(app).as_posix()
        if "Mach-O" not in run_tool("/usr/bin/file", "-b", str(path)):
            continue
        macho_paths.add(relative)
        validate_macho_metadata(run_tool("/usr/bin/lipo", "-archs", str(path)),
                                run_tool("/usr/bin/otool", "-l", str(path)),
                                run_tool("/usr/bin/otool", "-L", str(path)))
    require(macho_paths == expected_macho,
            "Expected exactly the app, Host, Hook, agent helper, observation helper and nested support Mach-O executables")
    return identity


def run_tool(*arguments):
    try:
        return subprocess.run(arguments, check=True, capture_output=True, text=True).stdout
    except (OSError, subprocess.CalledProcessError) as error:
        raise ReleaseError("A required Apple inspection tool failed") from error


def validate_macho_metadata(architectures, commands, libraries):
    require(architectures.split() == ["arm64"], "Every bundled Mach-O must contain arm64 only")
    versions = re.findall(r"^\s*minos\s+([0-9.]+)\s*$", commands, re.MULTILINE)
    platforms = re.findall(r"^\s*platform\s+(\S+)\s*$", commands, re.MULTILINE)
    require(versions == ["26.0"] and len(platforms) == 1 and platforms[0] in ("1", "MACOS", "macos"),
            "Every bundled Mach-O must target macOS 26.0")
    rpaths = re.findall(r"cmd LC_RPATH\n\s*cmdsize \d+\n\s*path (.+?) \(offset \d+\)", commands)
    for line in libraries.splitlines()[1:]:
        dependency = line.strip().split(" (", 1)[0]
        if not dependency:
            continue
        system = dependency.startswith(("/System/Library/", "/usr/lib/"))
        system_swift = bool(re.fullmatch(r"@rpath/libswift[A-Za-z0-9_]+\.dylib", dependency)) and "/usr/lib/swift" in rpaths
        require(system or system_swift, "Bundled code links a non-system external dynamic library")
    require(all(path in ("/usr/lib/swift", "@executable_path/../Frameworks", "@loader_path/../Frameworks")
                for path in rpaths), "Bundled code contains an external library search path")


def checked_head():
    repository = os.environ.get("GITHUB_WORKSPACE")
    require(bool(repository), "GitHub workspace is required for source verification")
    return subprocess.run(["/usr/bin/git", "-C", repository, "rev-parse", "HEAD"],
                          check=True, capture_output=True, text=True).stdout.strip()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("validate-env")
    commands.add_parser("validate-toolchain")
    commands.add_parser("trust-pinned-plugin")
    secrets = commands.add_parser("prepare-secrets")
    secrets.add_argument("directory", type=Path)
    notary = commands.add_parser("notary-result")
    notary.add_argument("path", type=Path)
    inspect = commands.add_parser("inspect-app")
    inspect.add_argument("app", type=Path)
    inspect.add_argument("--distribution", action="store_true")
    manifest = commands.add_parser("write-manifest")
    manifest.add_argument("directory", type=Path)
    manifest.add_argument("app_id")
    manifest.add_argument("dmg_id")
    assets = commands.add_parser("validate-assets")
    assets.add_argument("directory", type=Path)
    args = parser.parse_args()
    try:
        if args.command == "validate-env":
            print(validate_environment(os.environ, checked_head())["version"])
        elif args.command == "validate-toolchain":
            validate_toolchain(run_tool("/usr/bin/xcodebuild", "-version"),
                               run_tool("/usr/bin/sw_vers", "-productVersion"))
        elif args.command == "trust-pinned-plugin":
            require(os.environ.get("GITHUB_ACTIONS") == "true"
                    and os.environ.get("GITHUB_REPOSITORY") == CANONICAL_REPOSITORY
                    and os.environ.get("GITHUB_REF") == "refs/heads/main",
                    "Plugin trust runs only in the canonical hosted build")
            require(bool(os.environ.get("GITHUB_WORKSPACE")),
                    "GitHub workspace is required for plugin trust")
            trust_pinned_plugin(Path(os.environ["GITHUB_WORKSPACE"]), Path.home())
            print("Trusted only the reviewed SwiftTermBuildInfoPlugin fingerprint")
        elif args.command == "prepare-secrets":
            prepare_secrets(args.directory, os.environ)
        elif args.command == "notary-result":
            print(accepted_notary_result(args.path))
        elif args.command == "inspect-app":
            inspect_app(args.app, os.environ, checked_head(), distribution=args.distribution)
        elif args.command == "write-manifest":
            write_manifest(args.directory, os.environ, checked_head(), args.app_id, args.dmg_id)
        elif args.command == "validate-assets":
            validate_assets(args.directory, os.environ, checked_head())
    except (ReleaseError, OSError, subprocess.CalledProcessError, ValueError) as error:
        message = (str(error) if isinstance(error, ReleaseError)
                   else "Release metadata or inspection operation failed")
        print("Release refused: " + message, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
