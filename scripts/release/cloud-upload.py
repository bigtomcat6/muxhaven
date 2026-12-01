#!/usr/bin/env python3
"""Validate and upload Cloud-built distribution files to a reserved draft only."""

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
import urllib.error
import urllib.parse
import urllib.request
import uuid


REPOSITORY = "bigtomcat6/muxhaven"
# Xcode Cloud reports the App Store Connect account UUID in CI_TEAM_ID.
# Code signing and distribution metadata use the separate Developer ID team.
CLOUD_TEAM = "1295ac53-300c-466c-9a88-829422a421c6"
TEAM = "XD63JV858G"
TAG = re.compile(r"v0\.1\.(0|[1-9][0-9]*)\Z")
SHA = re.compile(r"[0-9a-f]{40}\Z")
SWIFTTERM_URL = "https://github.com/bigtomcat6/SwiftTerm"
PINNED_PLUGIN = {"packageIdentity": "swiftterm", "targetName": "SwiftTermBuildInfoPlugin",
                 "fingerprint": "2f757cbc0ead70a690fcf8c9776a32ed679314f1"}
PLUGIN_PIN_FILES = ("Package.resolved", "MuxHavenRelease.xcworkspace/xcshareddata/swiftpm/Package.resolved",
                    "release/MuxHaven.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved")


class ReleaseError(Exception):
    """A release precondition was not satisfied."""


def require(condition, message):
    if not condition:
        raise ReleaseError(message)


def valid_uuid(value):
    try:
        return str(uuid.UUID(value)).lower() == value.lower()
    except (ValueError, AttributeError, TypeError):
        return False


def validate_environment(env, head, *, archive=False, preflight=False):
    require(env.get("CI_XCODE_CLOUD") == "TRUE" and env.get("CI") == "TRUE",
            "Release scripts run only in Xcode Cloud")
    require(env.get("CI_START_CONDITION") in ("manual", "manual_rebuild"),
            "Release requires a manually requested Xcode Cloud build")
    require(env.get("CI_TEAM_ID") == CLOUD_TEAM, "Release must use the personal Xcode Cloud account")
    require(env.get("CI_PRODUCT_PLATFORM") == "macOS", "Release requires the macOS platform")
    require(env.get("CI_XCODE_SCHEME") == "MuxHavenRelease", "Unexpected release scheme")
    tag = env.get("CI_TAG", "")
    if preflight:
        require(not archive and not tag and bool(re.fullmatch(r"refs/heads/release-candidates/[1-9][0-9]*-[1-9][0-9]*", env.get("CI_GIT_REF", "")))
                and env.get("CI_XCODEBUILD_ACTION") in (None, "", "build"), "Preflight requires a manual candidate BUILD")
    else:
        require(bool(TAG.fullmatch(tag)), "Release tag must be canonical v0.1.x")
        require(env.get("CI_GIT_REF") == "refs/tags/" + tag, "Cloud must build the reserved source tag")
    commit = env.get("CI_COMMIT", "")
    require(bool(SHA.fullmatch(commit)) and commit == head,
            "Cloud source commit does not match the checked-out source")
    for field in ("CI_BUILD_ID", "CI_WORKFLOW_ID"):
        require(valid_uuid(env.get(field, "")), "Missing or invalid " + field)
    require(bool(re.fullmatch(r"[1-9][0-9]*", env.get("CI_BUILD_NUMBER", ""))),
            "CI_BUILD_NUMBER must be a positive integer")
    if archive:
        require(env.get("CI_XCODEBUILD_ACTION") == "archive", "Only an archive action may package a release")
        require(env.get("CI_XCODEBUILD_EXIT_CODE") == "0", "Cloud archive did not succeed")
    return {"version": tag[1:], "tag": tag, "commit": commit,
            "build_id": env["CI_BUILD_ID"], "workflow_id": env["CI_WORKFLOW_ID"]}


def distribution_reservation(env, head, github):
    """Archive may omit duplicate tests only for the new gated reservation.

    The orchestrator independently re-reads Actions/Cloud before starting and
    publishing. Cloud's Contents-only credential checks the draft association.
    """
    identity = validate_environment(env, head)
    matches = [item for item in github.pages('/repos/' + REPOSITORY + '/releases')
               if item.get('tag_name') == identity['tag']]
    require(len(matches) == 1, 'Distribution requires exactly one owned draft')
    draft = matches[0]
    validate_draft(draft, identity['tag'], head, github.tag_commit(identity['tag']))
    marker = '<!-- muxhaven-release-reservation:'
    body = draft.get('body') or ''
    require(isinstance(body, str) and len(body) <= 16384 and body.count(marker) == 1, 'Missing gated release reservation')
    try:
        state = json.loads(body.split(marker, 1)[1].split(' -->', 1)[0])
    except (ValueError, TypeError):
        raise ReleaseError('Invalid gated release reservation') from None
    require(isinstance(state, dict) and type(state.get('schema')) is int and state['schema'] == 2
            and state.get('repository') == REPOSITORY and state.get('release_id') == draft['id']
            and state.get('source_sha') == head and state.get('tag') == identity['tag']
            and state.get('workflow_id') == env.get('CI_WORKFLOW_ID')
            and type(state.get('preflight_check_id')) is int and state['preflight_check_id'] > 0
            and valid_uuid(state.get('preflight_workflow_id', '')), 'Distribution lacks its exact-source preflight identity')
    return state


def validate_toolchain(xcode, macos):
    require(xcode.strip() == "Xcode 26.3\nBuild version 17C529",
            "Release requires Xcode 26.3 build 17C529")
    require(bool(re.fullmatch(r"[0-9]+(?:\.[0-9]+){0,2}", macos.strip()))
            and int(macos.strip().split(".")[0]) >= 26,
            "Release requires a macOS 26 or newer Cloud worker")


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
            require(stat.S_ISREG(os.fstat(stream.fileno()).st_mode), "Plugin trust and package pins must be regular files")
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
                    and SHA.fullmatch(pin["state"]["revision"]) for pin in pins), "Invalid package pin entries for plugin trust")
        require(len({pin["identity"] for pin in pins}) == len(pins), "Duplicate package pin identities")
        selected = [pin for pin in pins if pin["identity"] == PINNED_PLUGIN["packageIdentity"]]
        require(len(selected) == 1 and selected[0]["location"] == SWIFTTERM_URL
                and selected[0]["state"]["revision"] == PINNED_PLUGIN["fingerprint"],
                "SwiftTerm plugin trust requires the exact reviewed remote and revision")
        pins = sorted(pins, key=lambda pin: pin["identity"])
        require(baseline is None or pins == baseline, "Root, workspace and project package pins disagree")
        baseline = pins

    require(home.is_dir() and not home.is_symlink(), "Invalid Cloud home directory for plugin trust")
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
    """Decode single-line Cloud secrets without exposing their values."""
    try:
        require(directory.is_dir() and not directory.is_symlink(), "Invalid private signing directory")
        p12 = base64.b64decode(env["DEVELOPER_ID_P12_BASE64"], validate=True)
        require(bool(p12), "Invalid Cloud signing or notarization secret")
        require(valid_uuid(env["ASC_ISSUER_ID"]) and bool(re.fullmatch(r"[A-Z0-9]{10}", env["ASC_KEY_ID"])),
                "Invalid Cloud signing or notarization secret")
        key = base64.b64decode(env["ASC_PRIVATE_KEY_BASE64"], validate=True).decode("ascii").strip() + "\n"
        require(key.startswith("-----BEGIN PRIVATE KEY-----\n") and key.endswith("-----END PRIVATE KEY-----\n"),
                "Invalid Cloud signing or notarization secret")
        # Validate both inputs before writing either file. The staging directory
        # is private; exclusive creation also refuses preexisting secret files.
        for name, value in (("signing.p12", p12), ("AuthKey.p8", key.encode("ascii"))):
            descriptor = os.open(directory / name, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(descriptor, "wb") as stream:
                stream.write(value)
    except (KeyError, ValueError, OSError) as error:
        raise ReleaseError("Invalid Cloud signing or notarization secret") from error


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
    identity = validate_environment(env, head, archive=True)
    require(valid_uuid(app_id) and valid_uuid(dmg_id), "Invalid notarization submission ID")
    name = "MuxHaven-" + identity["version"] + "-macOS-arm64.dmg"
    path = directory / name
    require(path.is_file() and not path.is_symlink() and path.stat().st_size > 0, "Missing final DMG")
    return {"schema": 1, **identity, "team_id": TEAM, "min_macos": "26.0", "architecture": "arm64",
            "notary_app_id": app_id, "notary_dmg_id": dmg_id,
            "dmg": {"name": name, "size": path.stat().st_size, "sha256": digest_file(path)}}


def write_manifest(directory, env, head, app_id, dmg_id):
    manifest = manifest_for(directory, env, head, app_id, dmg_id)
    (directory / "release-manifest.json").write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n")
    (directory / "SHA256SUMS").write_text(manifest["dmg"]["sha256"] + "  " + manifest["dmg"]["name"] + "\n")
    return manifest


def validate_assets(directory, env, head):
    require(directory.is_dir() and not directory.is_symlink(), "Missing release artifact directory")
    try:
        raw = (directory / "release-manifest.json").read_bytes()
        require(len(raw) <= 16384, "Oversized release manifest")
        manifest = json.loads(raw)
        require(isinstance(manifest, dict), "Invalid release manifest")
        require(isinstance(manifest.get("dmg"), dict), "Invalid release DMG metadata")
        expected = manifest_for(directory, env, head, manifest.get("notary_app_id"), manifest.get("notary_dmg_id"))
    except (OSError, ValueError, TypeError) as error:
        raise ReleaseError("Unable to read release manifest") from error
    require(type(manifest.get("schema")) is int and type(manifest.get("dmg", {}).get("size")) is int
            and manifest == expected, "Release manifest does not match the Cloud identity and final DMG bytes")
    names = {manifest["dmg"]["name"], "SHA256SUMS", "release-manifest.json"}
    require({path.name for path in directory.iterdir()} == names, "Release must contain exactly the three distribution assets")
    require(all((directory / name).is_file() and not (directory / name).is_symlink() for name in names),
            "Distribution assets must be regular files")
    require((directory / "SHA256SUMS").read_text() == manifest["dmg"]["sha256"] + "  " + manifest["dmg"]["name"] + "\n",
            "SHA256SUMS does not match the final DMG")
    return manifest


def validate_draft(release, tag, commit, tag_commit):
    require(release.get("draft") is True and release.get("prerelease") is False,
            "Upload target must remain a non-prerelease draft")
    require(release.get("tag_name") == tag and release.get("target_commitish") == commit and tag_commit == commit,
            "Reserved GitHub draft and tag must match the exact Cloud source commit")
    require(type(release.get("id")) is int and release["id"] > 0, "Invalid draft release identifier")


def identical_asset(asset, path):
    return asset.get("name") == path.name and asset.get("size") == path.stat().st_size and \
        asset.get("digest") == "sha256:" + digest_file(path) and asset.get("state") == "uploaded"


class NoRedirect(urllib.request.HTTPRedirectHandler):
    # Avoid leaking a release credential through an unexpected redirect.
    def redirect_request(self, request, response, code, message, headers, newurl):
        return None


class GitHub:
    def __init__(self, token):
        require(bool(token), "RELEASE_GITHUB_TOKEN is required")
        self.token = token
        self.opener = urllib.request.build_opener(NoRedirect())

    def request(self, path, *, data=None, content_type="application/json", upload=False, content_length=None):
        require(path.startswith("/repos/" + REPOSITORY + "/"), "Unexpected GitHub request scope")
        host = "https://uploads.github.com" if upload else "https://api.github.com"
        headers = {"Authorization": "Bearer " + self.token, "Accept": "application/vnd.github+json",
                   "X-GitHub-Api-Version": "2022-11-28", "Content-Type": content_type,
                   "User-Agent": "MuxHaven-Xcode-Cloud-release"}
        if content_length is not None:
            headers["Content-Length"] = str(content_length)
        request = urllib.request.Request(host + path, data=data, headers=headers)
        try:
            with self.opener.open(request, timeout=90) as response:
                payload = response.read(1024 * 1024 + 1)
                require(len(payload) <= 1024 * 1024, "Oversized GitHub API response")
                return json.loads(payload)
        except urllib.error.HTTPError as error:
            raise ReleaseError("GitHub API refused release operation (HTTP " + str(error.code) + ")") from error
        except (urllib.error.URLError, TimeoutError, OSError, ValueError) as error:
            # Do not retry an ambiguous POST or print arbitrary response/credential text.
            raise ReleaseError("GitHub release request failed; inspect draft state before retrying") from error

    def pages(self, path):
        values = []
        for page in range(1, 101):
            result = self.request(path + "?per_page=100&page=" + str(page))
            require(isinstance(result, list), "Invalid paginated GitHub response")
            values.extend(result)
            if len(result) < 100:
                return values
        raise ReleaseError("GitHub pagination exceeded its release safety limit")

    def tag_commit(self, tag):
        value = self.request("/repos/" + REPOSITORY + "/git/ref/tags/" + urllib.parse.quote(tag, safe=""))
        for _ in range(5):
            target = value.get("object", {})
            if target.get("type") == "commit":
                return target.get("sha")
            require(target.get("type") == "tag" and bool(SHA.fullmatch(target.get("sha", ""))), "Invalid GitHub tag target")
            value = self.request("/repos/" + REPOSITORY + "/git/tags/" + target["sha"])
        raise ReleaseError("GitHub tag nesting exceeded its safety limit")


def upload_assets(directory, env, head, github):
    manifest = validate_assets(directory, env, head)
    base = "/repos/" + REPOSITORY
    candidates = [release for release in github.pages(base + "/releases") if release.get("tag_name") == manifest["tag"]]
    require(len(candidates) == 1, "Expected exactly one reserved release draft")
    release = candidates[0]
    validate_draft(release, manifest["tag"], head, github.tag_commit(manifest["tag"]))
    release_path = base + "/releases/" + str(release["id"])
    expected = {manifest["dmg"]["name"], "SHA256SUMS", "release-manifest.json"}
    existing = github.pages(release_path + "/assets")
    names = [asset.get("name") for asset in existing]
    require(len(names) == len(set(names)) and set(names) <= expected, "Reserved draft contains unexpected or duplicate assets")
    for asset in existing:
        require(identical_asset(asset, directory / asset["name"]), "Reserved draft already contains different or incomplete asset bytes")
    for name in sorted(expected - set(names)):
        # Recheck the draft immediately before every write. Never edit/publish it.
        current = github.request(release_path)
        validate_draft(current, manifest["tag"], head, github.tag_commit(manifest["tag"]))
        path = directory / name
        kind = "application/x-apple-diskimage" if name.endswith(".dmg") else "application/json" if name.endswith(".json") else "text/plain"
        with path.open("rb") as data:
            asset = github.request(release_path + "/assets?name=" + urllib.parse.quote(name, safe=""),
                                   data=data, content_type=kind, upload=True, content_length=path.stat().st_size)
        require(identical_asset(asset, path), "GitHub did not confirm the uploaded asset checksum")
    current = github.request(release_path)
    validate_draft(current, manifest["tag"], head, github.tag_commit(manifest["tag"]))
    assets = github.pages(release_path + "/assets")
    require(len(assets) == 3 and {asset.get("name") for asset in assets} == expected,
            "GitHub draft does not contain the exact release asset set")
    require(all(identical_asset(asset, directory / asset["name"]) for asset in assets), "Uploaded assets failed final checksum validation")
    print("Uploaded and verified three assets; release remains a draft")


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
    require(all(path in ("/usr/lib/swift", "@executable_path/../Frameworks", "@loader_path/../Frameworks") for path in rpaths),
            "Bundled code contains an external library search path")


def validate_source_receipt(app, env):
    path = app / "Contents/Resources/release-source.json"
    require(path.is_file() and not path.is_symlink(), "Archive is missing its source receipt")
    try:
        raw = path.read_bytes()
        require(len(raw) <= 4096, "Oversized archive source receipt")
        receipt = json.loads(raw)
    except (OSError, ValueError) as error:
        raise ReleaseError("Invalid archive source receipt") from error
    expected = {"schema": 1, "commit": env.get("CI_COMMIT"), "tag": env.get("CI_TAG"),
                "build_id": env.get("CI_BUILD_ID"), "workflow_id": env.get("CI_WORKFLOW_ID")}
    require(isinstance(receipt, dict) and type(receipt.get("schema")) is int and receipt == expected,
            "Archive source receipt does not match the reserved Cloud source and run")


def validate_bundle_info(info, env, *, distribution=False):
    require(info.get("CFBundleIdentifier") == "org.muxhaven.local.app" and info.get("CFBundleExecutable") == "MuxHavenMac",
            "Unexpected app bundle identity")
    require(info.get("LSMinimumSystemVersion") == "26.0", "App bundle must require macOS 26.0")
    if distribution:
        require(info.get("CFBundleShortVersionString") == env.get("CI_TAG", "")[1:]
                and info.get("CFBundleVersion") == env.get("CI_BUILD_NUMBER"), "Distribution version or build number does not match Cloud")


def validate_host_support(app):
    """Validate the nested, independent Host support app and its own identity."""
    runtime = app / "Contents/Helpers/MuxHavenHostRuntime.app"
    require(runtime.is_dir() and not runtime.is_symlink(),
            "Archive is missing its independent Host support app")
    resources = runtime / "Contents/Resources"
    require(resources.is_dir() and not resources.is_symlink(),
            "Host support app is missing its resources")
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
            and (runtime / "Contents/Helpers/muxhaven-hook").is_file(),
            "Host support app is missing its Host or hook executable")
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
    identity = validate_environment(env, head, archive=True)
    require(app.is_dir() and not app.is_symlink(), "Archive is missing MuxHaven.app")
    validate_source_receipt(app, env)
    with (app / "Contents/Info.plist").open("rb") as stream:
        info = plistlib.load(stream)
    validate_bundle_info(info, env, distribution=distribution)
    required = ["Contents/MacOS/MuxHavenMac", "Contents/MacOS/muxhaven-host", "Contents/Helpers/muxhaven-hook",
                "Contents/Helpers/muxhaven-observe",
                "Contents/Library/LaunchAgents/MuxHavenHost.plist", "Contents/Resources/AppIcon.icns",
                "Contents/Resources/MuxHaven_MuxHavenMac.bundle"]
    require(all((app / path).exists() for path in required), "Archive is missing a required app helper or resource")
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
        "Contents/Helpers/muxhaven-observe",
        runtime + "/Contents/MacOS/muxhaven-host",
        runtime + "/Contents/Helpers/muxhaven-hook",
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
            "Expected exactly the app, Host, Hook, observation helper and nested support Mach-O executables")
    return identity


def checked_head(*, archive=False):
    # Post-build runs in an isolated phase where only ci_scripts resources and
    # archive artifacts are guaranteed. inspect_app additionally checks the
    # source receipt embedded by the archive build phase against this identity.
    if archive:
        return os.environ.get("CI_COMMIT", "")
    repository = os.environ.get("CI_PRIMARY_REPOSITORY_PATH", ".")
    return subprocess.run(["/usr/bin/git", "-C", repository, "rev-parse", "HEAD"],
                          check=True, capture_output=True, text=True).stdout.strip()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    validate = commands.add_parser("validate-env")
    validate.add_argument("--archive", action="store_true")
    commands.add_parser("validate-preflight-env")
    commands.add_parser("validate-reservation")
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
    upload = commands.add_parser("upload")
    upload.add_argument("directory", type=Path)
    args = parser.parse_args()
    try:
        if args.command == "validate-env":
            print(validate_environment(os.environ, checked_head(archive=args.archive), archive=args.archive)["version"])
        elif args.command == "validate-preflight-env":
            print(validate_environment(os.environ, checked_head(), preflight=True)["commit"])
        elif args.command == "validate-reservation":
            distribution_reservation(os.environ, checked_head(), GitHub(os.environ.get('RELEASE_GITHUB_TOKEN')))
        elif args.command == "validate-toolchain":
            validate_toolchain(run_tool("/usr/bin/xcodebuild", "-version"), run_tool("/usr/bin/sw_vers", "-productVersion"))
        elif args.command == "trust-pinned-plugin":
            validate_environment(os.environ, checked_head(), preflight=os.environ.get('CI_GIT_REF', '').startswith('refs/heads/release-candidates/'))
            require(bool(os.environ.get("CI_PRIMARY_REPOSITORY_PATH")), "Cloud repository path is required for plugin trust")
            trust_pinned_plugin(Path(os.environ["CI_PRIMARY_REPOSITORY_PATH"]), Path.home())
            print("Trusted only the reviewed SwiftTermBuildInfoPlugin fingerprint")
        elif args.command == "prepare-secrets":
            prepare_secrets(args.directory, os.environ)
        elif args.command == "notary-result":
            print(accepted_notary_result(args.path))
        elif args.command == "inspect-app":
            inspect_app(args.app, os.environ, checked_head(archive=True), distribution=args.distribution)
        elif args.command == "write-manifest":
            write_manifest(args.directory, os.environ, checked_head(archive=True), args.app_id, args.dmg_id)
        elif args.command == "upload":
            upload_assets(args.directory, os.environ, checked_head(archive=True), GitHub(os.environ.get("RELEASE_GITHUB_TOKEN")))
    except (ReleaseError, OSError, subprocess.CalledProcessError, ValueError) as error:
        message = str(error) if isinstance(error, ReleaseError) else "Release metadata or inspection operation failed"
        print("Release refused: " + message, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
