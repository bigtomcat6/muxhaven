#!/usr/bin/env python3
"""Generate the independent Host build input manifest and schema-1 key.

Only the executable Host target closure participates: the Host service, the hook
and the staged agent helper. Root files are recorded relative to the repository
and external files relative to their package, so a checkout relocation does not
change the key. The key is SHA-256 over canonical sorted UTF-8 JSON with any
``key`` member omitted.

The CLI writes the manifest plus its computed ``key``. The same manifest is
suitable for the support app's own ``Contents/Resources/host-build.json``.

Settings contract (SwiftPM and Xcode callers normalize to these keys):
``platform``, ``configuration``, ``architecture``, ``minimumOS``,
``swiftLanguageVersion`` and ``toolchain`` are required. ``compilerFlags``,
``linkerFlags`` and ``generatedInputs`` are optional lists. Platforms
``macos``/``macosx``, case-only differences, and Swift ``6``/``6.0`` normalize
to one representation. Generated inputs are repository-relative paths.

The manifest has ``schema`` and ``inputsSchema`` = 1, ``settings``,
``dependencies``, ``targets``, ``files`` and ``generators``. File entries use
repository- or package-relative paths with SHA-256 content digests. Only the
reachable Host target closure is classified; unrelated desktop target settings
and files do not participate. Reachable external sources come from evaluated
SwiftPM ``describe`` source membership, and reachable C/C++ targets include their
headers plus the effective public-header path and package C/C++ language
standards. Reachable build-tool plugins are classified explicitly; an unknown
generator fails collection rather than disappearing. The SwiftTerm build-info
generator records its terminfo input and the effective source-control values
that its generated source embeds, resolving environment overrides with the
generator's precedence and boolean parsing. The key is SHA-256 over compact,
sorted, UTF-8 JSON with a top-level ``key`` member omitted. The CLI output is the
full manifest plus ``key``; ``HostBuildIdentity`` consumes ``key`` and
``inputsSchema`` and ignores the audit fields.
"""

import argparse
from dataclasses import dataclass, field
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
from typing import Dict, Iterable, List, Optional, Tuple
from urllib.parse import urlsplit


ROOT_TARGETS = ("MuxHavenHostService", "MuxHavenHook", "MuxHavenAgent")
REQUIRED_SETTINGS = (
    "platform", "configuration", "architecture", "minimumOS",
    "swiftLanguageVersion", "toolchain",
)
OPTIONAL_SETTINGS = ("compilerFlags", "linkerFlags", "generatedInputs")
ALLOWED_SETTING_KEYS = set(REQUIRED_SETTINGS) | set(OPTIONAL_SETTINGS)
ALLOWED_TARGET_KINDS = {"regular", "executable", "system", "plugin", "test"}
ALLOWED_TARGET_SETTINGS = {
    "define", "swiftLanguageMode", "enableUpcomingFeature",
    "enableExperimentalFeature", "linkedFramework", "linkedLibrary",
    "headerSearchPath", "cLanguageStandard", "cxxLanguageStandard",
    # C/C++ warning-group suppression used by the pinned crypto closure; the
    # reviewed warning name is hashed like every other classified setting.
    "disableWarning",
}
CLANG_TARGET_METADATA_KEYS = {
    "dependencies", "exclude", "name", "packageAccess", "path",
    "publicHeadersPath", "resources", "settings", "sources", "type",
}
SWIFT_SOURCE_SUFFIXES = {".swift"}
CLANG_SOURCE_SUFFIXES = {".c", ".m", ".mm", ".cc", ".cpp", ".cxx", ".s", ".S"}
HEADER_SUFFIXES = {".h", ".hh", ".hpp", ".hxx", ".inc", ".modulemap"}
_HEX_KEY = re.compile(r"^(?:[0-9a-f]{40}|[0-9a-f]{64})$")
_MINIMUM_OS = re.compile(r"^\d+(?:\.\d+){0,2}$")
_SWIFT_VERSION = re.compile(r"^\d+(?:\.\d+)?$")
_MACHINE_PATH = re.compile(
    r"(?:^|[\s\"'=:,])/(?:Users|private|var|tmp|opt|Applications|Library)/")
_CREDENTIAL_URL = re.compile(r"[A-Za-z][A-Za-z0-9+.-]*://[^/\s\"@]*@")


class HostBuildManifestError(ValueError):
    """A Host input is missing, malformed or not classified by this tool."""


@dataclass(frozen=True)
class Dependency:
    kind: str
    name: str
    package: Optional[str] = None


@dataclass(frozen=True)
class TargetDescriptor:
    """Evaluated SwiftPM target shape before any Host classification."""

    name: str
    kind: str
    path: Path
    module_type: Optional[str]
    selected_sources: Optional[Tuple[str, ...]]
    entry: dict


@dataclass(frozen=True)
class TargetInput:
    name: str
    kind: str
    path: Path
    sources: Tuple[Path, ...] = ()
    resources: Tuple[Path, ...] = ()
    dependencies: Tuple[Dependency, ...] = ()
    settings: Tuple[dict, ...] = ()
    public_headers_path: Optional[str] = None
    c_language_standard: Optional[str] = None
    cxx_language_standard: Optional[str] = None


@dataclass(frozen=True)
class PackageInput:
    identity: str
    path: Path
    targets: Dict[str, TargetDescriptor]
    products: Dict[str, Tuple[str, ...]]
    swift_language_versions: Tuple[str, ...] = ()
    c_language_standard: Optional[str] = None
    cxx_language_standard: Optional[str] = None


@dataclass(frozen=True)
class Pin:
    revision: str
    location: str


@dataclass(frozen=True)
class HostMetadata:
    root: PackageInput
    packages: Dict[str, PackageInput] = field(default_factory=dict)
    pins: Dict[str, Pin] = field(default_factory=dict)
    traits: Dict[str, frozenset] = field(default_factory=dict)
    external_paths: Dict[str, Path] = field(default_factory=dict)


def _canonical(value) -> str:
    try:
        return json.dumps(value, sort_keys=True, separators=(",", ":"),
                          ensure_ascii=False, allow_nan=False)
    except (TypeError, ValueError) as error:
        raise HostBuildManifestError(f"Host input is not canonical JSON: {error}")


def host_build_key(manifest: dict) -> str:
    """Return the schema-1 SHA-256 key for a collected input manifest."""
    if not isinstance(manifest, dict):
        raise HostBuildManifestError("Host input manifest must be an object")
    schema = manifest.get("schema")
    if type(schema) is not int or schema != 1:
        raise HostBuildManifestError("Unsupported Host input manifest schema")
    unsigned = dict(manifest)
    unsigned.pop("key", None)
    return hashlib.sha256(_canonical(unsigned).encode("utf-8")).hexdigest()


def _text(value, name: str, maximum: int = 512) -> str:
    if not isinstance(value, str) or not value or len(value.encode("utf-8")) > maximum:
        raise HostBuildManifestError(f"Invalid Host build setting: {name}")
    if any(ord(character) < 32 or ord(character) == 127 for character in value):
        raise HostBuildManifestError(f"Control character in Host build setting: {name}")
    if _MACHINE_PATH.search(value) or _CREDENTIAL_URL.search(value):
        raise HostBuildManifestError(f"Machine path or credential in Host build setting: {name}")
    return value


def _normalize_relative_path(value: str, name: str) -> str:
    if not isinstance(value, str) or not value or "\x00" in value or "\\" in value:
        raise HostBuildManifestError(f"Invalid Host input path: {name}")
    if value.startswith("/"):
        raise HostBuildManifestError(f"Absolute Host input path: {name}")
    normalized = os.path.normpath(value)
    if normalized in ("", ".") or normalized == ".." or normalized.startswith("../"):
        raise HostBuildManifestError(f"Host input path escapes its root: {name}")
    return Path(normalized).as_posix()


def _normalize_public_headers_path(value, name: str) -> str:
    if not isinstance(value, str) or not value or "\x00" in value or "\\" in value:
        raise HostBuildManifestError(f"Invalid SwiftPM public headers path: {name}")
    if value.startswith("/"):
        raise HostBuildManifestError(f"Absolute SwiftPM public headers path: {name}")
    normalized = os.path.normpath(value)
    if normalized == ".." or normalized.startswith("../"):
        raise HostBuildManifestError(
            f"SwiftPM public headers path escapes its target: {name}")
    return "." if normalized in ("", ".") else Path(normalized).as_posix()


def _package_language_standard(value, name: str) -> Optional[str]:
    if value is None:
        return None
    if not isinstance(value, str) or not value:
        raise HostBuildManifestError(f"Unclassified package language standard: {name}")
    return _text(value, name, 64)


def normalize_build_settings(settings: dict, repository: Optional[Path] = None) -> dict:
    """Normalize equivalent SwiftPM and Xcode effective settings to one shape."""
    if not isinstance(settings, dict):
        raise HostBuildManifestError("Host build settings must be an object")
    unknown = sorted(set(settings) - ALLOWED_SETTING_KEYS)
    if unknown:
        raise HostBuildManifestError(
            "Unclassified Host build setting(s): " + ", ".join(unknown))
    missing = [name for name in REQUIRED_SETTINGS if name not in settings]
    if missing:
        raise HostBuildManifestError(
            "Missing Host build setting(s): " + ", ".join(missing))

    platform = _text(settings["platform"], "platform", 32).lower()
    if platform == "macosx":
        platform = "macos"
    if platform != "macos":
        raise HostBuildManifestError("Host build identity only supports macOS")
    configuration = _text(settings["configuration"], "configuration", 64).lower()
    architecture = _text(settings["architecture"], "architecture", 64).lower()
    minimum_os = _text(settings["minimumOS"], "minimumOS", 32)
    if not _MINIMUM_OS.fullmatch(minimum_os):
        raise HostBuildManifestError("Invalid minimumOS build setting")
    swift_version = _text(settings["swiftLanguageVersion"], "swiftLanguageVersion", 32)
    if not _SWIFT_VERSION.fullmatch(swift_version):
        raise HostBuildManifestError("Invalid swiftLanguageVersion build setting")
    if swift_version.endswith(".0"):
        swift_version = swift_version[:-2]
    toolchain = " ".join(_text(settings["toolchain"], "toolchain").split())

    def flags(name: str) -> List[str]:
        value = settings.get(name, [])
        if not isinstance(value, list):
            raise HostBuildManifestError(f"Invalid Host build setting: {name}")
        return [_text(item, name, 256) for item in value]

    generated = settings.get("generatedInputs", [])
    if not isinstance(generated, list):
        raise HostBuildManifestError("Invalid Host build setting: generatedInputs")
    normalized_generated = sorted({
        _normalize_relative_path(value, "generatedInputs") for value in generated
    })
    normalized = {
        "platform": platform,
        "configuration": configuration,
        "architecture": architecture,
        "minimumOS": minimum_os,
        "swiftLanguageVersion": swift_version,
        "toolchain": toolchain,
        "compilerFlags": flags("compilerFlags"),
        "linkerFlags": flags("linkerFlags"),
        "generatedInputs": normalized_generated,
    }
    if repository is not None and str(repository) in _canonical(normalized):
        raise HostBuildManifestError("Host build settings contain the checkout path")
    return normalized


def _swift_executable() -> str:
    candidate = shutil.which("swift")
    if candidate:
        return candidate
    if Path("/usr/bin/swift").exists():
        return "/usr/bin/swift"
    raise HostBuildManifestError("Swift toolchain was not found")


def _run_swift(repository: Path, arguments: Iterable[str],
               scratch: Optional[Path] = None) -> dict:
    command = [_swift_executable(), "package", "--package-path", str(repository)]
    if scratch is not None:
        command += ["--scratch-path", str(scratch)]
    command += list(arguments)
    try:
        result = subprocess.run(command, check=True, capture_output=True, text=True,
                                timeout=180)
    except (OSError, subprocess.SubprocessError) as error:
        raise HostBuildManifestError(
            f"SwiftPM metadata evaluation failed: {error}") from error
    try:
        value = json.loads(result.stdout)
    except json.JSONDecodeError as error:
        raise HostBuildManifestError("SwiftPM metadata was not JSON") from error
    if not isinstance(value, dict):
        raise HostBuildManifestError("SwiftPM metadata was not an object")
    return value


def _validate_location(location: str) -> None:
    parsed = urlsplit(location)
    if parsed.scheme != "https" or not parsed.hostname or parsed.username \
            or parsed.password or parsed.query or parsed.fragment:
        raise HostBuildManifestError("Dependency location is not a credential-free HTTPS URL")


def _read_pins(repository: Path) -> Dict[str, Pin]:
    path = repository / "Package.resolved"
    if not path.exists():
        return {}
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        raise HostBuildManifestError("Package.resolved is unreadable") from error
    if not isinstance(value, dict) or not isinstance(value.get("pins", []), list):
        raise HostBuildManifestError("Package.resolved is malformed")
    pins = {}
    for entry in value.get("pins", []):
        if not isinstance(entry, dict) or not isinstance(entry.get("state", {}), dict):
            raise HostBuildManifestError("Unclassified Package.resolved pin")
        identity = entry.get("identity")
        location = entry.get("location")
        revision = entry.get("state", {}).get("revision")
        if not isinstance(identity, str) or not isinstance(location, str) \
                or not isinstance(revision, str) or not _HEX_KEY.fullmatch(revision):
            raise HostBuildManifestError("Unclassified Package.resolved pin")
        _validate_location(location)
        if identity in pins and pins[identity] != Pin(revision, location):
            raise HostBuildManifestError(f"Conflicting Package.resolved pin: {identity}")
        pins[identity] = Pin(revision, location)
    return pins


def _walk_dependencies(node: dict, paths: Dict[str, Path],
                       traits: Dict[str, frozenset], is_root: bool = True) -> None:
    identity = node.get("identity")
    if not isinstance(identity, str):
        raise HostBuildManifestError("Unclassified SwiftPM dependency identity")
    if not is_root:
        raw_path = node.get("path")
        if not isinstance(raw_path, str):
            raise HostBuildManifestError(f"Dependency has no checkout: {identity}")
        path = Path(raw_path).resolve()
        if not path.is_dir():
            raise HostBuildManifestError(f"Dependency checkout is missing: {identity}")
        if identity in paths and paths[identity] != path:
            raise HostBuildManifestError(f"Conflicting dependency checkout: {identity}")
        paths[identity] = path
        traits_value = node.get("traits", [])
        if not isinstance(traits_value, list) or any(
                not isinstance(item, str) for item in traits_value):
            raise HostBuildManifestError(f"Unclassified dependency traits: {identity}")
        traits[identity] = frozenset(traits_value)
    children = node.get("dependencies", [])
    if not isinstance(children, list) or any(not isinstance(child, dict) for child in children):
        raise HostBuildManifestError("Unclassified SwiftPM dependency list")
    for child in children:
        _walk_dependencies(child, paths, traits, is_root=False)


def _condition_applies(condition, platform: str, configuration: str,
                       enabled_traits: frozenset) -> bool:
    if condition is None:
        return True
    if not isinstance(condition, dict):
        raise HostBuildManifestError("Unclassified SwiftPM condition")
    unknown = set(condition) - {"platformNames", "traits", "config"}
    if unknown:
        raise HostBuildManifestError(
            "Unclassified SwiftPM condition key(s): " + ", ".join(sorted(unknown)))
    platforms = condition.get("platformNames", [])
    if not isinstance(platforms, list) or any(not isinstance(item, str) for item in platforms):
        raise HostBuildManifestError("Unclassified SwiftPM platform condition")
    normalized_platforms = {"macos" if item in ("macos", "macosx") else item
                            for item in platforms}
    if normalized_platforms and platform not in normalized_platforms:
        return False
    config = condition.get("config")
    if config is not None and (not isinstance(config, str)
                               or config.lower() != configuration):
        return False
    required_traits = condition.get("traits", [])
    if not isinstance(required_traits, list) or any(
            not isinstance(item, str) for item in required_traits):
        raise HostBuildManifestError("Unclassified SwiftPM trait condition")
    if required_traits and not set(required_traits).issubset(enabled_traits):
        return False
    return True


def _normalize_setting_value(value):
    if isinstance(value, str):
        _text(value, "target setting", 1024)
        return value
    if isinstance(value, bool) or isinstance(value, int):
        return value
    if isinstance(value, list):
        return [_normalize_setting_value(item) for item in value]
    if isinstance(value, dict):
        return {str(key): _normalize_setting_value(item) for key, item in value.items()}
    raise HostBuildManifestError("Unclassified SwiftPM target setting value")


def _target_settings(target: dict, platform: str, configuration: str,
                     enabled_traits: frozenset) -> Tuple[dict, ...]:
    settings = []
    for raw in target.get("settings", []):
        if not isinstance(raw, dict):
            raise HostBuildManifestError("Unclassified SwiftPM target setting")
        if not _condition_applies(raw.get("condition"), platform, configuration,
                                  enabled_traits):
            continue
        tool = raw.get("tool")
        kind = raw.get("kind")
        if tool not in ("swift", "c", "cxx", "linker") or not isinstance(kind, dict) \
                or len(kind) != 1:
            raise HostBuildManifestError("Unclassified SwiftPM target setting")
        name, value = next(iter(kind.items()))
        if name == "unsafeFlags":
            raise HostBuildManifestError("Unsafe SwiftPM target settings are not classified")
        if name not in ALLOWED_TARGET_SETTINGS:
            raise HostBuildManifestError(f"Unclassified SwiftPM target setting: {name}")
        settings.append({"tool": tool, "kind": name,
                         "value": _normalize_setting_value(value)})
    return tuple(sorted(settings, key=_canonical))


def _normalize_dependency(raw: dict, target_names: set,
                          package_identity: str, platform: str, configuration: str,
                          enabled_traits: frozenset) -> Optional[Dependency]:
    if not isinstance(raw, dict) or len(raw) != 1:
        raise HostBuildManifestError("Unclassified SwiftPM target dependency")
    kind, value = next(iter(raw.items()))
    if not isinstance(value, list) or len(value) < 2:
        raise HostBuildManifestError("Unclassified SwiftPM target dependency")
    condition = value[-1] if isinstance(value[-1], dict) or value[-1] is None else None
    if not _condition_applies(condition, platform, configuration, enabled_traits):
        return None
    if kind in ("byName", "target"):
        name = value[0]
        if not isinstance(name, str) or name not in target_names:
            raise HostBuildManifestError("Unclassified local SwiftPM target dependency")
        return Dependency("target", name)
    if kind == "product":
        product = value[0]
        package = value[1]
        if not isinstance(product, str) or not isinstance(package, str) or not package:
            raise HostBuildManifestError("Unclassified SwiftPM product dependency")
        package = package.lower()
        if package == package_identity.lower():
            raise HostBuildManifestError("SwiftPM product dependency has no package identity")
        return Dependency("product", product, package)
    raise HostBuildManifestError(f"Unclassified SwiftPM dependency kind: {kind}")


def _resource_files(path: Path) -> Tuple[Path, ...]:
    if path.is_symlink():
        raise HostBuildManifestError("Symlinked Host resource")
    if path.is_file():
        return (path,)
    if path.is_dir():
        files = []
        for candidate in sorted(path.rglob("*")):
            if candidate.is_symlink():
                raise HostBuildManifestError("Symlinked Host resource")
            if candidate.is_file():
                files.append(candidate)
        return tuple(files)
    raise HostBuildManifestError("Missing Host resource")


def _excluded_roots(path: Path, values, name: str) -> Tuple[Path, ...]:
    if not isinstance(values, list):
        raise HostBuildManifestError(f"Unclassified SwiftPM exclude list: {name}")
    roots = []
    for value in values:
        normalized = _normalize_relative_path(value, f"exclude of {name}")
        roots.append((path / normalized).resolve())
    return tuple(roots)


def _is_excluded(candidate: Path, excluded: Iterable[Path]) -> bool:
    resolved = candidate.resolve()
    return any(resolved == item or item in resolved.parents for item in excluded)


def _classified_sources(descriptor: TargetDescriptor) -> Tuple[Path, ...]:
    if descriptor.selected_sources is None:
        raise HostBuildManifestError(
            f"Unclassified SwiftPM sources: {descriptor.name}")
    module_type = descriptor.module_type
    if module_type in ("SwiftTarget", "PluginTarget"):
        allowed = SWIFT_SOURCE_SUFFIXES
    elif module_type == "ClangTarget":
        allowed = CLANG_SOURCE_SUFFIXES | HEADER_SUFFIXES
    else:
        raise HostBuildManifestError(
            f"Unclassified SwiftPM module type: {descriptor.name}")

    sources = set()
    for value in descriptor.selected_sources:
        normalized = _normalize_relative_path(
            value, f"source of {descriptor.name}")
        suffix = Path(normalized).suffix
        if suffix not in allowed:
            raise HostBuildManifestError(
                f"Unclassified SwiftPM source language: {descriptor.name}: {normalized}")
        candidate = descriptor.path / normalized
        if candidate.is_symlink() or not candidate.is_file():
            raise HostBuildManifestError(
                f"Unclassified or missing SwiftPM source: {descriptor.name}: {normalized}")
        sources.add(candidate)
    return tuple(sorted(sources))


def _target_headers(descriptor: TargetDescriptor,
                    excluded: Tuple[Path, ...]) -> Tuple[Path, ...]:
    if not descriptor.path.is_dir():
        raise HostBuildManifestError(f"Missing Swift target path: {descriptor.name}")
    headers = set()
    for candidate in sorted(descriptor.path.rglob("*")):
        if candidate.is_symlink():
            raise HostBuildManifestError("Symlinked SwiftPM header")
        if not candidate.is_file() or candidate.suffix not in HEADER_SUFFIXES:
            continue
        if _is_excluded(candidate, excluded):
            continue
        headers.add(candidate)
    return tuple(sorted(headers))


def _normalize_package(identity: str, path: Path, dump: dict,
                       describe: dict) -> PackageInput:
    """Retain evaluated metadata shapes without classifying unreachable targets."""
    path = path.resolve()
    target_values = dump.get("targets")
    if not isinstance(target_values, list):
        raise HostBuildManifestError(f"Unclassified package targets: {identity}")
    describe_targets = describe.get("targets")
    if not isinstance(describe_targets, list):
        raise HostBuildManifestError("Unclassified SwiftPM describe targets")
    described = {}
    for target in describe_targets:
        if not isinstance(target, dict) or not isinstance(target.get("name"), str):
            raise HostBuildManifestError("Unclassified SwiftPM describe target")
        if target["name"] in described:
            raise HostBuildManifestError("Duplicate SwiftPM describe target")
        described[target["name"]] = target
    raw_targets = {}
    for entry in target_values:
        if not isinstance(entry, dict):
            raise HostBuildManifestError("Unclassified SwiftPM target")
        name = entry.get("name")
        if not isinstance(name, str) or name in raw_targets:
            raise HostBuildManifestError("Unclassified or duplicate SwiftPM target")
        raw_targets[name] = entry

    targets: Dict[str, TargetDescriptor] = {}
    for name, entry in raw_targets.items():
        kind = entry.get("type")
        kind_value = kind if isinstance(kind, str) else ""
        relative_path = entry.get("path")
        if relative_path is None:
            # SwiftPM omits a default target path; plugins and tests have their own roots.
            relative_path = {
                "plugin": f"Plugins/{name}",
                "test": f"Tests/{name}",
            }.get(kind_value, f"Sources/{name}")
        if not isinstance(relative_path, str):
            raise HostBuildManifestError(f"SwiftPM target has no path: {name}")
        target_path = (path / relative_path).resolve()
        described_target = described.get(name)
        module_type = None
        selected_sources = None
        if described_target is not None:
            module_type = described_target.get("module_type")
            if not isinstance(module_type, str):
                module_type = None
            raw_sources = described_target.get("sources")
            if isinstance(raw_sources, list) and all(
                    isinstance(item, str) for item in raw_sources):
                selected_sources = tuple(raw_sources)
        targets[name] = TargetDescriptor(
            name=name, kind=kind_value, path=target_path,
            module_type=module_type, selected_sources=selected_sources,
            entry=entry)

    products = {}
    raw_products = dump.get("products", [])
    if not isinstance(raw_products, list) or any(
            not isinstance(product, dict) for product in raw_products):
        raise HostBuildManifestError("Unclassified SwiftPM products")
    for product in raw_products:
        name = product.get("name")
        members = product.get("targets")
        if not isinstance(name, str) or not isinstance(members, list) or any(
                not isinstance(member, str) for member in members):
            raise HostBuildManifestError("Unclassified SwiftPM product")
        products[name] = tuple(members)

    raw_versions = dump.get("swiftLanguageVersions") or []
    if not isinstance(raw_versions, list):
        raise HostBuildManifestError("Unclassified SwiftPM language versions")
    versions = tuple(str(value) for value in raw_versions)
    c_language_standard = _package_language_standard(
        dump.get("cLanguageStandard"), "cLanguageStandard")
    cxx_language_standard = _package_language_standard(
        dump.get("cxxLanguageStandard"), "cxxLanguageStandard")
    return PackageInput(
        identity=identity, path=path, targets=targets, products=products,
        swift_language_versions=versions,
        c_language_standard=c_language_standard,
        cxx_language_standard=cxx_language_standard)


def _resolve_target(package: PackageInput, descriptor: TargetDescriptor,
                    platform: str, configuration: str,
                    enabled_traits: frozenset) -> TargetInput:
    """Classify one target only after the Host closure reaches it."""
    name = descriptor.name
    kind = descriptor.kind
    if kind not in ALLOWED_TARGET_KINDS:
        raise HostBuildManifestError(f"Unclassified SwiftPM target type: {name}")
    if kind == "test":
        raise HostBuildManifestError("Test targets are not Host inputs")
    if descriptor.path != package.path and package.path not in descriptor.path.parents:
        raise HostBuildManifestError(f"SwiftPM target escapes its package: {name}")
    entry = descriptor.entry
    target_names = set(package.targets)

    dependencies = []
    raw_dependencies = entry.get("dependencies", [])
    if not isinstance(raw_dependencies, list):
        raise HostBuildManifestError(f"Unclassified SwiftPM dependency list: {name}")
    for raw in raw_dependencies:
        dependency = _normalize_dependency(
            raw, target_names, package.identity, platform, configuration, enabled_traits)
        if dependency is not None:
            dependencies.append(dependency)
    plugin_usages = entry.get("pluginUsages", [])
    if not isinstance(plugin_usages, list):
        raise HostBuildManifestError(f"Unclassified SwiftPM plugin usages: {name}")
    for usage in plugin_usages:
        if not isinstance(usage, dict) or set(usage) != {"plugin"}:
            raise HostBuildManifestError("Unclassified SwiftPM plugin usage")
        value = usage["plugin"]
        if not isinstance(value, list) or not value or not isinstance(value[0], str):
            raise HostBuildManifestError("Unclassified SwiftPM plugin usage")
        condition = value[-1] if isinstance(value[-1], dict) or value[-1] is None else None
        if not _condition_applies(condition, platform, configuration, enabled_traits):
            continue
        if value[0] not in target_names:
            raise HostBuildManifestError("SwiftPM plugin target is not local")
        dependencies.append(Dependency("plugin", value[0]))
    settings = _target_settings(entry, platform, configuration, enabled_traits)

    public_headers_path = None
    c_language_standard = None
    cxx_language_standard = None
    if descriptor.module_type == "ClangTarget":
        unknown = sorted(set(entry) - CLANG_TARGET_METADATA_KEYS)
        if unknown:
            raise HostBuildManifestError(
                f"Unclassified SwiftPM Clang target metadata: {name}: "
                + ", ".join(unknown))
        public_headers_path = _normalize_public_headers_path(
            entry.get("publicHeadersPath", "include"), name)
        c_language_standard = package.c_language_standard
        cxx_language_standard = package.cxx_language_standard

    if kind == "system":
        if not descriptor.path.is_dir():
            raise HostBuildManifestError(f"Missing SwiftPM system target: {name}")
        sources = tuple(sorted(
            candidate for candidate in descriptor.path.rglob("*") if candidate.is_file()))
        if any(candidate.is_symlink() for candidate in sources):
            raise HostBuildManifestError("Symlinked SwiftPM system input")
    else:
        sources = list(_classified_sources(descriptor))
        if descriptor.module_type == "ClangTarget":
            excluded = _excluded_roots(descriptor.path, entry.get("exclude", []), name)
            sources.extend(_target_headers(descriptor, excluded))
        sources = tuple(sorted(set(sources)))

    resources = []
    raw_resources = entry.get("resources", [])
    if not isinstance(raw_resources, list):
        raise HostBuildManifestError(f"Unclassified SwiftPM resources: {name}")
    for resource in raw_resources:
        if not isinstance(resource, dict) or not isinstance(resource.get("path"), str):
            raise HostBuildManifestError("Unclassified SwiftPM resource")
        rule = resource.get("rule")
        if not isinstance(rule, dict) or len(rule) != 1 or next(iter(rule)) not in (
                "process", "copy"):
            raise HostBuildManifestError("Unclassified SwiftPM resource rule")
        resources.extend(_resource_files((descriptor.path / resource["path"]).resolve()))

    return TargetInput(
        name=name, kind=kind, path=descriptor.path, sources=sources,
        resources=tuple(resources), dependencies=tuple(dependencies), settings=settings,
        public_headers_path=public_headers_path,
        c_language_standard=c_language_standard,
        cxx_language_standard=cxx_language_standard)


def _load_external_metadata(path: Path) -> Tuple[dict, dict]:
    with tempfile.TemporaryDirectory(prefix="host-build-manifest.") as scratch:
        scratch_path = Path(scratch)
        dump = _run_swift(path, ("dump-package",), scratch_path)
        describe = _run_swift(path, ("describe", "--type", "json"), scratch_path)
    return dump, describe


def _evaluate_repository(repository: Path) -> HostMetadata:
    root_dump = _run_swift(repository, ("dump-package",))
    root_describe = _run_swift(repository, ("describe", "--type", "json"))
    tree = _run_swift(repository, ("show-dependencies", "--format", "json"))
    paths: Dict[str, Path] = {}
    traits: Dict[str, frozenset] = {}
    _walk_dependencies(tree, paths, traits)
    pins = _read_pins(repository)
    root = _normalize_package("root", repository, root_dump, root_describe)
    return HostMetadata(root=root, pins=pins, traits=traits, external_paths=paths)


def _closure(
        metadata: HostMetadata,
        settings: dict) -> Tuple[List[Tuple[str, TargetInput]], set, Dict[str, PackageInput]]:
    queue = [("root", name) for name in ROOT_TARGETS]
    seen = set()
    ordered = []
    used_packages = set()
    loaded = dict(metadata.packages)
    platform = settings["platform"]
    configuration = settings["configuration"]

    def package_for(package_identity: str) -> Optional[PackageInput]:
        if package_identity == "root":
            return metadata.root
        package = loaded.get(package_identity)
        if package is not None:
            return package
        path = metadata.external_paths.get(package_identity)
        if path is None:
            return None
        dump, describe = _load_external_metadata(path)
        package = _normalize_package(package_identity, path, dump, describe)
        loaded[package_identity] = package
        return package

    while queue:
        package_identity, name = queue.pop(0)
        if (package_identity, name) in seen:
            continue
        seen.add((package_identity, name))
        package = package_for(package_identity)
        if package is None:
            raise HostBuildManifestError(f"Unknown package in Host closure: {package_identity}")
        descriptor = package.targets.get(name)
        if descriptor is None:
            raise HostBuildManifestError(f"Unknown target in Host closure: {name}")
        target = _resolve_target(
            package, descriptor, platform, configuration,
            metadata.traits.get(package_identity, frozenset()))
        if package_identity != "root":
            used_packages.add(package_identity)
        ordered.append((package_identity, target))
        for dependency in target.dependencies:
            if dependency.kind in ("target", "plugin"):
                queue.append((package_identity, dependency.name))
            elif dependency.kind == "product":
                external = package_for(dependency.package)
                if external is None:
                    raise HostBuildManifestError(
                        f"Unknown dependency package: {dependency.package}")
                members = external.products.get(dependency.name)
                if members is None:
                    raise HostBuildManifestError(
                        f"Unknown dependency product: {dependency.name}")
                for member in members:
                    queue.append((dependency.package, member))
            else:
                raise HostBuildManifestError(
                    f"Unclassified Host target dependency: {dependency.kind}")
    return ordered, used_packages, loaded


def _read_optional_text(path: Path) -> Optional[str]:
    """Read optional Git state like the generator's best-effort fallback."""
    try:
        return path.read_text(encoding="utf-8").strip()
    except OSError:
        return None


def _git_path(base: Path, value: str) -> Path:
    path = Path(value)
    return path if path.is_absolute() else (base / path).resolve()


def _git_directories(package_path: Path) -> Tuple[Optional[Path], Optional[Path]]:
    dot_git = package_path / ".git"
    if dot_git.is_dir():
        git_directory = dot_git
    elif dot_git.is_file():
        value = _read_optional_text(dot_git)
        if value is None or not value.startswith("gitdir: "):
            return None, None
        git_directory = _git_path(package_path, value[len("gitdir: "):])
    else:
        return None, None
    common_directory = git_directory
    value = _read_optional_text(git_directory / "commondir")
    if value:
        common_directory = _git_path(git_directory, value)
    return git_directory, common_directory


def _git_reference(git_directory: Path, common_directory: Path,
                   reference: str) -> Optional[str]:
    relative = _normalize_relative_path(reference, "Git reference")
    for directory in (git_directory, common_directory):
        value = _read_optional_text(directory / relative)
        if value:
            return value
    for directory in (git_directory, common_directory):
        packed = _read_optional_text(directory / "packed-refs")
        if packed is None:
            continue
        for line in packed.splitlines():
            if line.startswith("#"):
                continue
            fields = line.split(" ", 1)
            if len(fields) == 2 and fields[1] == reference:
                return fields[0]
    return None


def _run_git(package_path: Path, arguments: Iterable[str]) -> Optional[str]:
    executable = "/usr/bin/git"
    if not Path(executable).is_file():
        executable = shutil.which("git")
    if executable is None:
        return None
    environment = os.environ.copy()
    environment["GIT_OPTIONAL_LOCKS"] = "0"
    try:
        result = subprocess.run(
            [executable, "-C", str(package_path), *arguments], check=False,
            capture_output=True, text=True, timeout=60, env=environment)
    except subprocess.TimeoutExpired as error:
        raise HostBuildManifestError("Git source-control evaluation timed out") from error
    except OSError:
        # The generator treats an unavailable Git executable as absent state.
        return None
    if result.returncode != 0:
        return None
    return result.stdout.strip()


def _has_git_context(package_path: Path) -> bool:
    current = package_path
    while True:
        if (current / ".git").exists():
            return True
        if current.parent == current:
            return False
        current = current.parent


def _git_head_state(package_path: Path) -> Tuple[Optional[str], Optional[str]]:
    git_directory, common_directory = _git_directories(package_path)
    if git_directory is None or common_directory is None:
        return None, None
    head = _read_optional_text(git_directory / "HEAD")
    if head is None:
        return None, None
    if head.startswith("ref: "):
        reference = head[len("ref: "):]
        branch = reference[len("refs/heads/"):] \
            if reference.startswith("refs/heads/") else None
        return branch, _git_reference(git_directory, common_directory, reference)
    return None, head


def _environment_boolean(value: Optional[str]) -> Optional[bool]:
    """Parse SWIFTTERM_BUILD_DIRTY exactly like the SwiftTerm generator."""
    if value is None:
        return None
    normalized = value.lower()
    if normalized in ("1", "true", "yes"):
        return True
    if normalized in ("0", "false", "no"):
        return False
    return None


def _source_control_state(package_path: Path,
                          environment: Optional[dict] = None) -> dict:
    """Resolve the values the SwiftTerm generator embeds in its generated source.

    Environment overrides win only when non-empty (or, for dirty, boolean-parse).
    The ignored Git fallbacks are not evaluated once every effective value is
    known, and no raw alternative is recorded in the manifest.
    """
    environment = os.environ if environment is None else environment
    branch = environment.get("SWIFTTERM_BUILD_BRANCH") or None
    tag = environment.get("SWIFTTERM_BUILD_TAG") or None
    commit = environment.get("SWIFTTERM_BUILD_COMMIT") or None
    commit_from_environment = commit is not None
    dirty = _environment_boolean(environment.get("SWIFTTERM_BUILD_DIRTY"))

    if branch is None or commit is None:
        head_branch, head_commit = _git_head_state(package_path)
        if branch is None:
            branch = head_branch
        if commit is None:
            commit = head_commit
    if tag is None or branch is None or commit is None or dirty is None:
        if _has_git_context(package_path):
            if branch is None:
                branch = _run_git(package_path, ("branch", "--show-current")) or None
            if tag is None:
                tag = _run_git(
                    package_path, ("describe", "--exact-match", "--tags")) or None
            if commit is None:
                candidate = _run_git(package_path, ("rev-parse", "HEAD"))
                if candidate and _HEX_KEY.fullmatch(candidate):
                    commit = candidate
            if dirty is None:
                status = _run_git(package_path, ("status", "--porcelain"))
                dirty = None if status is None else bool(status)

    if branch is not None:
        branch = _text(branch, "source-control branch")
    if tag is not None:
        tag = _text(tag, "source-control tag")
    if commit is not None:
        commit = _text(commit, "source-control commit")
        if not commit_from_environment and not _HEX_KEY.fullmatch(commit):
            raise HostBuildManifestError("Unclassified Git commit identifier")
    return {
        "branch": branch,
        "tag": tag,
        "commit": commit,
        "dirty": dirty,
    }


def _collect_generators(
        packages: Dict[str, PackageInput],
        closure: List[Tuple[str, TargetInput]]) -> Tuple[List[dict], List[Tuple[str, Path]]]:
    records = []
    generated_inputs = []
    for package_identity, plugin in closure:
        if plugin.kind != "plugin":
            continue
        if (package_identity, plugin.name) != (
                "swiftterm", "SwiftTermBuildInfoPlugin"):
            raise HostBuildManifestError(
                f"Unclassified Host build tool plugin: {package_identity}/{plugin.name}")
        package = packages.get(package_identity)
        if package is None:
            raise HostBuildManifestError(
                f"Unclassified Host build tool plugin package: {package_identity}")
        generator_names = sorted(
            dependency.name for dependency in plugin.dependencies
            if dependency.kind == "target")
        if generator_names != ["SwiftTermBuildInfoGenerator"]:
            raise HostBuildManifestError(
                "Unclassified SwiftTerm build-info generator dependency")
        generator = next((
            target for target_identity, target in closure
            if target_identity == package_identity
            and target.name == "SwiftTermBuildInfoGenerator"
            and target.kind == "executable"), None)
        if generator is None:
            raise HostBuildManifestError("SwiftTerm build-info generator is not in the Host closure")
        users = sorted(
            target.name for target_identity, target in closure
            if target_identity == package_identity
            and any(dependency.kind == "plugin" and dependency.name == plugin.name
                    for dependency in target.dependencies))
        if not users:
            raise HostBuildManifestError("Unclassified build tool plugin usage")
        terminfo = package.path / "swifterm-terminfo"
        if terminfo.is_symlink() or not terminfo.is_file():
            raise HostBuildManifestError("SwiftTerm terminfo generator input is missing")
        generated_inputs.append((package_identity, terminfo))
        records.append({
            "package": package_identity,
            "plugin": plugin.name,
            "generator": generator.name,
            "targets": users,
            "inputs": ["swifterm-terminfo"],
            "sourceControl": _source_control_state(package.path),
        })
    records.sort(key=lambda entry: (entry["package"], entry["plugin"]))
    return records, generated_inputs


def _sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    try:
        with path.open("rb") as handle:
            while True:
                chunk = handle.read(1024 * 1024)
                if not chunk:
                    break
                digest.update(chunk)
    except OSError as error:
        raise HostBuildManifestError("Unreadable Host input") from error
    return digest.hexdigest()


def _display(package: PackageInput, repository: Path, path: Path) -> Tuple[str, str]:
    if path.is_symlink() or not path.is_file():
        raise HostBuildManifestError("Unclassified Host input file")
    root = (repository if package.identity == "root" else package.path).resolve()
    resolved = path.resolve()
    if resolved != root and root not in resolved.parents:
        raise HostBuildManifestError("Host input escapes its package")
    try:
        relative = resolved.relative_to(root)
    except ValueError as error:
        raise HostBuildManifestError("Host input escapes its package") from error
    return package.identity, relative.as_posix()


def _collect_files(metadata: HostMetadata, packages: Dict[str, PackageInput],
                   repository: Path, settings: dict,
                   closure: List[Tuple[str, TargetInput]],
                   generated_inputs: List[Tuple[str, Path]]) -> List[dict]:
    package_roots = {"root": metadata.root}
    package_roots.update(packages)
    files: Dict[Tuple[str, str], dict] = {}

    def add(package_identity: str, path: Path, kind: str) -> None:
        package = package_roots.get(package_identity)
        if package is None:
            raise HostBuildManifestError(f"Unknown Host input package: {package_identity}")
        identity, display = _display(package, repository, path)
        key = (identity, display)
        if key in files:
            if files[key]["kind"] != kind:
                raise HostBuildManifestError(
                    f"Host input has conflicting classifications: {display}")
            return
        files[key] = {"package": identity, "path": display, "kind": kind,
                      "sha256": _sha256_file(path)}

    for package_identity, target in closure:
        file_kind = "system" if target.kind == "system" else "source"
        for source in target.sources:
            add(package_identity, source, file_kind)
        for resource in target.resources:
            add(package_identity, resource, "resource")

    for package_identity, path in generated_inputs:
        add(package_identity, path, "generated")

    for relative in settings["generatedInputs"]:
        add("root", repository / relative, "generated")

    return [files[key] for key in sorted(files)]


def collect_host_inputs(repository: Path, build_settings: dict,
                        metadata: Optional[HostMetadata] = None) -> dict:
    """Collect schema-1 Host inputs from evaluated SwiftPM metadata."""
    repository = Path(repository).resolve()
    if not repository.is_dir():
        raise HostBuildManifestError("Host repository is missing")
    settings = normalize_build_settings(build_settings, repository)
    if metadata is None:
        metadata = _evaluate_repository(repository)
    if not isinstance(metadata, HostMetadata):
        raise HostBuildManifestError("Unclassified SwiftPM metadata input")
    if metadata.root.path.resolve() != repository:
        raise HostBuildManifestError("SwiftPM metadata belongs to another repository")
    if metadata.root.identity != "root":
        raise HostBuildManifestError("SwiftPM root metadata has an unexpected identity")

    closure, used_packages, packages = _closure(metadata, settings)
    generators, generated_inputs = _collect_generators(packages, closure)
    dependencies = []
    for identity in sorted(used_packages):
        pin = metadata.pins.get(identity)
        if pin is None:
            raise HostBuildManifestError(f"Missing resolved dependency revision: {identity}")
        if not _HEX_KEY.fullmatch(pin.revision):
            raise HostBuildManifestError(f"Invalid resolved dependency revision: {identity}")
        _validate_location(pin.location)
        package = packages[identity]
        dependencies.append({
            "identity": identity,
            "location": pin.location,
            "revision": pin.revision,
            "swiftLanguageVersions": list(package.swift_language_versions),
        })

    targets = []
    for package_identity, target in closure:
        dependencies_for_target = []
        for dependency in target.dependencies:
            if dependency.kind == "product":
                dependencies_for_target.append(
                    f"product:{dependency.package}/{dependency.name}")
            else:
                dependencies_for_target.append(f"{dependency.kind}:{dependency.name}")
        target_record = {
            "package": package_identity,
            "name": target.name,
            "kind": target.kind,
            "dependencies": sorted(dependencies_for_target),
            "settings": sorted(target.settings, key=_canonical),
        }
        if target.public_headers_path is not None:
            target_record["publicHeadersPath"] = target.public_headers_path
            target_record["cLanguageStandard"] = target.c_language_standard
            target_record["cxxLanguageStandard"] = target.cxx_language_standard
        targets.append(target_record)
    targets.sort(key=lambda entry: (entry["package"], entry["name"]))

    return {
        "schema": 1,
        "inputsSchema": 1,
        "settings": settings,
        "dependencies": dependencies,
        "targets": targets,
        "files": _collect_files(
            metadata, packages, repository, settings, closure, generated_inputs),
        "generators": generators,
    }


def write_manifest(manifest: dict, destination: Path,
                   repository: Optional[Path] = None) -> str:
    """Write an immutable manifest with its computed key and privacy checks."""
    if not isinstance(manifest, dict) or type(manifest.get("schema")) is not int \
            or manifest["schema"] != 1:
        raise HostBuildManifestError("Unsupported Host input manifest schema")
    output = dict(manifest)
    output["key"] = host_build_key(output)
    text = json.dumps(output, sort_keys=True, indent=2, ensure_ascii=False,
                      allow_nan=False) + "\n"
    if repository is not None:
        repository = Path(repository).resolve()
        for forbidden in (str(repository), str(Path.home())):
            if forbidden and forbidden in text:
                raise HostBuildManifestError("Manifest contains a checkout or home path")
    if _MACHINE_PATH.search(text) or _CREDENTIAL_URL.search(text):
        raise HostBuildManifestError("Manifest contains a machine path or credential")
    destination = Path(destination)
    destination.parent.mkdir(parents=True, exist_ok=True)
    temporary = None
    try:
        with tempfile.NamedTemporaryFile(
                "w", encoding="utf-8", dir=str(destination.parent),
                prefix=".host-build.", delete=False) as handle:
            temporary = Path(handle.name)
            handle.write(text)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temporary, destination)
        os.chmod(destination, 0o644)
    except OSError as error:
        if temporary is not None:
            try:
                temporary.unlink()
            except OSError:
                pass
        raise HostBuildManifestError("Host manifest could not be written") from error
    return output["key"]


def _read_settings(value: str) -> dict:
    text = value
    if not value.lstrip().startswith("{"):
        try:
            text = Path(value).read_text(encoding="utf-8")
        except OSError as error:
            raise HostBuildManifestError("Host build settings file is unreadable") from error
    try:
        settings = json.loads(text)
    except json.JSONDecodeError as error:
        raise HostBuildManifestError("Host build settings are not JSON") from error
    if not isinstance(settings, dict):
        raise HostBuildManifestError("Host build settings must be an object")
    return settings


def main(arguments: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(
        description="Generate the independent schema-1 Host build manifest.")
    parser.add_argument("--repository", required=True)
    parser.add_argument("--settings", required=True)
    parser.add_argument("--output", required=True)
    options = parser.parse_args(arguments)
    try:
        repository = Path(options.repository)
        settings = _read_settings(options.settings)
        manifest = collect_host_inputs(repository, settings)
        write_manifest(manifest, Path(options.output), repository)
    except HostBuildManifestError as error:
        print(f"host-build-manifest: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
