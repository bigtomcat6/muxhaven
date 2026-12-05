import argparse
import copy
from dataclasses import replace
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock


MODULE_PATH = Path(__file__).with_name("host-build-manifest.py")
SETTINGS_PATH = Path(__file__).with_name("write-host-settings.py")
REPOSITORY = Path(__file__).resolve().parents[2]
REVISION = "37cc25eeb8f3a06a86b2f13179d3c570d61cf478"
LOCATION = "https://github.com/migueldeicaza/SwiftTerm.git"
GENERATOR_ENVIRONMENT = (
    "SWIFTTERM_BUILD_BRANCH",
    "SWIFTTERM_BUILD_TAG",
    "SWIFTTERM_BUILD_COMMIT",
    "SWIFTTERM_BUILD_DIRTY",
)


def load_module():
    spec = importlib.util.spec_from_file_location("host_build_manifest", MODULE_PATH)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def base_settings(**changes):
    settings = {
        "platform": "macos",
        "configuration": "release",
        "architecture": "arm64",
        "minimumOS": "26.0",
        "swiftLanguageVersion": "6",
        "toolchain": "Apple Swift 6.4 (swiftlang-6.4.0.34.1 clang-2100.3.34.1)",
        "compilerFlags": [],
        "linkerFlags": [],
        "generatedInputs": [],
    }
    settings.update(changes)
    return settings


class Fixture:
    """A synthetic checkout with only the SwiftPM metadata shape the collector consumes."""

    def __init__(self, module, root):
        self.module = module
        self.root = Path(root)
        self.external_root = self.root / "Dependencies" / "SwiftTerm"
        self.targets = {}
        self.products = {}
        self._make_roots()
        self._make_external()
        self.metadata = module.HostMetadata(
            root=module.PackageInput(
                identity="root", path=self.root, targets=self.targets,
                products=self.products, swift_language_versions=("6",)),
            packages={
                "swiftterm": module.PackageInput(
                    identity="swiftterm", path=self.external_root, targets=self.external_targets,
                    products={"SwiftTerm": ("SwiftTerm",)}, swift_language_versions=("6",)),
            },
            pins={"swiftterm": module.Pin(revision=REVISION, location=LOCATION)},
        )

    def write(self, relative, text):
        path = self.root / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")
        return path

    def _target(self, name, kind, path, sources, dependencies=(), settings=(), resources=()):
        target_path = self.root / path
        selected_sources = tuple(
            Path(source).relative_to(path).as_posix() for source in sources)
        module_type = {
            "plugin": "PluginTarget",
            "system": "SystemLibraryTarget",
        }.get(kind, "SwiftTarget")
        raw_dependencies = []
        plugin_usages = []
        for dependency in dependencies:
            if dependency.kind == "plugin":
                plugin_usages.append({"plugin": [dependency.name, None]})
            elif dependency.kind == "product":
                raw_dependencies.append(
                    {"product": [dependency.name, dependency.package, None]})
            else:
                raw_dependencies.append({dependency.kind: [dependency.name, None]})
        raw_resources = []
        for resource in resources:
            raw_resources.append({
                "path": Path(resource).relative_to(path).as_posix(),
                "rule": {"process": {}},
            })
        target = self.module.TargetDescriptor(
            name=name, kind=kind, path=target_path,
            module_type=module_type, selected_sources=selected_sources,
            entry={"type": kind, "dependencies": raw_dependencies,
                   "pluginUsages": plugin_usages, "settings": list(settings),
                   "resources": raw_resources})
        self.targets[name] = target
        return target

    def _make_roots(self):
        self.write("Apps/MuxHavenHostService/main.swift", "service\n")
        self.write("Apps/MuxHavenHook/main.swift", "hook\n")
        self.write("Apps/MuxHavenAgent/MuxHavenAgentMain.swift", "agent\n")
        self.write("Packages/MuxHavenCore/Sources/MuxHavenCore/Core.swift", "core\n")
        self.write("Packages/MuxHavenCore/Sources/MuxHavenCore/RuntimeBuildIdentity.swift", "identity\n")
        self.write("Packages/MuxHavenIngress/Sources/MuxHavenIngress/OpenCodeBridgeScript.swift", "bridge\n")
        self.write("Packages/MuxHavenHost/Sources/MuxHavenHost/Host.swift", "host\n")
        self.write("Packages/CSQLite/module.modulemap", "module CSQLite [system] {}\n")
        self.write("Packages/CSQLite/shim.h", "#include <sqlite3.h>\n")
        self.write("Apps/MuxHavenMac/App.swift", "gui\n")

        self._target("MuxHavenHostService", "executable", "Apps/MuxHavenHostService",
                     ("Apps/MuxHavenHostService/main.swift",),
                     dependencies=self._deps("target", "MuxHavenCore", "target", "MuxHavenHost",
                                             "target", "MuxHavenIngress"))
        self._target("MuxHavenHook", "executable", "Apps/MuxHavenHook",
                     ("Apps/MuxHavenHook/main.swift",),
                     dependencies=self._deps("target", "MuxHavenIngress", "target", "MuxHavenCore"))
        self._target("MuxHavenAgent", "executable", "Apps/MuxHavenAgent",
                     ("Apps/MuxHavenAgent/MuxHavenAgentMain.swift",),
                     dependencies=self._deps("target", "MuxHavenCore", "target", "MuxHavenHost"))
        self._target("MuxHavenCore", "regular", "Packages/MuxHavenCore/Sources/MuxHavenCore",
                     ("Packages/MuxHavenCore/Sources/MuxHavenCore/Core.swift",
                      "Packages/MuxHavenCore/Sources/MuxHavenCore/RuntimeBuildIdentity.swift"))
        self._target("MuxHavenIngress", "regular", "Packages/MuxHavenIngress/Sources/MuxHavenIngress",
                     ("Packages/MuxHavenIngress/Sources/MuxHavenIngress/OpenCodeBridgeScript.swift",),
                     dependencies=self._deps("target", "MuxHavenCore"))
        self._target("MuxHavenHost", "regular", "Packages/MuxHavenHost/Sources/MuxHavenHost",
                     ("Packages/MuxHavenHost/Sources/MuxHavenHost/Host.swift",),
                     dependencies=self._deps("target", "MuxHavenCore", "target", "MuxHavenIngress",
                                             "target", "CSQLite", "product", "SwiftTerm", "swiftterm"))
        self._target("CSQLite", "system", "Packages/CSQLite",
                     ("Packages/CSQLite/module.modulemap", "Packages/CSQLite/shim.h"))

    def _make_external(self):
        self.write("Dependencies/SwiftTerm/Sources/SwiftTerm/Terminal.swift", "terminal\n")
        self.write("Dependencies/SwiftTerm/Plugins/SwiftTermBuildInfoPlugin/plugin.swift", "plugin\n")
        self.write("Dependencies/SwiftTerm/Sources/SwiftTermBuildInfoGenerator/BuildInfoGenerator.swift",
                   "generator\n")
        self.write("Dependencies/SwiftTerm/Sources/SwiftTermBuildInfoGenerator/TerminfoSource.swift",
                   "terminfo\n")
        self.write("Dependencies/SwiftTerm/swifterm-terminfo", "fixture|fixture,\n\tam,\n")
        self.external_targets = {
            "SwiftTerm": self.module.TargetDescriptor(
                name="SwiftTerm", kind="regular",
                path=self.external_root / "Sources/SwiftTerm",
                module_type="SwiftTarget", selected_sources=("Terminal.swift",),
                entry={"type": "regular", "dependencies": [], "pluginUsages": [
                    {"plugin": ["SwiftTermBuildInfoPlugin", None]}],
                    "settings": [], "resources": []}),
            "SwiftTermBuildInfoPlugin": self.module.TargetDescriptor(
                name="SwiftTermBuildInfoPlugin", kind="plugin",
                path=self.external_root / "Plugins/SwiftTermBuildInfoPlugin",
                module_type="PluginTarget", selected_sources=("plugin.swift",),
                entry={"type": "plugin", "dependencies": [
                    {"target": ["SwiftTermBuildInfoGenerator", None]}],
                    "pluginUsages": [], "settings": [], "resources": []}),
            "SwiftTermBuildInfoGenerator": self.module.TargetDescriptor(
                name="SwiftTermBuildInfoGenerator", kind="executable",
                path=self.external_root / "Sources/SwiftTermBuildInfoGenerator",
                module_type="SwiftTarget",
                selected_sources=("BuildInfoGenerator.swift", "TerminfoSource.swift"),
                entry={"type": "executable", "dependencies": [], "pluginUsages": [],
                       "settings": [], "resources": []}),
        }

    def _deps(self, *values):
        dependencies = []
        index = 0
        while index < len(values):
            kind, name = values[index], values[index + 1]
            package = values[index + 2] if kind == "product" else None
            dependencies.append(self.module.Dependency(kind, name, package))
            index += 3 if kind == "product" else 2
        return tuple(dependencies)

    def collect(self, settings=None, metadata=None):
        return self.module.collect_host_inputs(
            self.root, settings or base_settings(), metadata=metadata or self.metadata)


class ProductionFixture:
    """Disposable real SwiftPM packages evaluated through the production collector."""

    def __init__(self, module, root, gui_unsafe=False, external_unsafe=False):
        self.module = module
        self.root = Path(root)
        self.external = self.root / "Dependencies" / "SwiftTerm"
        self._cached_metadata = None
        self.write_root_manifest(gui_unsafe=gui_unsafe)
        self.write_external_manifest(external_unsafe=external_unsafe)
        for relative, text in {
            "Apps/MuxHavenHostService/main.swift": "print(\"service\")\n",
            "Apps/MuxHavenHook/main.swift": "print(\"hook\")\n",
            "Apps/MuxHavenAgent/MuxHavenAgentMain.swift": "print(\"agent\")\n",
            "Apps/MuxHavenMac/App.swift": "public let desktop = true\n",
            "Dependencies/SwiftTerm/Sources/SwiftTerm/Terminal.swift": "terminal\n",
            "Dependencies/SwiftTerm/Sources/SwiftTerm/Unused.swift": "unused swift\n",
            "Dependencies/SwiftTerm/Sources/CNative/impl.c": "int c_value(void) { return 1; }\n",
            "Dependencies/SwiftTerm/Sources/CNative/include/CNative.h": "int c_value(void);\n",
            "Dependencies/SwiftTerm/Sources/CNative/alternate/CNative.h": "int c_alternate(void);\n",
            "Dependencies/SwiftTerm/Sources/CNative/unused.c": "int unused(void) { return 0; }\n",
            "Dependencies/SwiftTerm/Sources/SwiftTermBuildInfoGenerator/BuildInfoGenerator.swift": "generator\n",
            "Dependencies/SwiftTerm/Plugins/SwiftTermBuildInfoPlugin/plugin.swift": "import PackagePlugin\n",
            "Dependencies/SwiftTerm/Sources/UnusedDesktop/Desktop.swift": "public let desktop = true\n",
            "Dependencies/SwiftTerm/swifterm-terminfo": "fixture|fixture,\n\tam,\n",
        }.items():
            self.write(relative, text)

    def write_root_manifest(self, gui_unsafe=True, gui_flag="-DUNREACHABLE_GUI"):
        settings = (f', swiftSettings: [.unsafeFlags(["{gui_flag}"])]'
                    if gui_unsafe else "")
        self.write("Package.swift", f'''// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "HostFixture",
    products: [
        .executable(name: "MuxHavenHostService", targets: ["MuxHavenHostService"]),
        .executable(name: "MuxHavenHook", targets: ["MuxHavenHook"]),
    ],
    dependencies: [
        .package(path: "Dependencies/SwiftTerm"),
    ],
    targets: [
        .executableTarget(
            name: "MuxHavenHostService",
            dependencies: [
                .product(name: "SwiftTerm", package: "SwiftTerm"),
                .product(name: "CNative", package: "SwiftTerm"),
            ],
            path: "Apps/MuxHavenHostService"
        ),
        .executableTarget(name: "MuxHavenHook", path: "Apps/MuxHavenHook"),
        .executableTarget(name: "MuxHavenAgent", path: "Apps/MuxHavenAgent"),
        .target(name: "MuxHavenMac", path: "Apps/MuxHavenMac"{settings}),
    ]
)
''')

    def write_external_manifest(self, external_unsafe=False,
                                desktop_flag="-DUNREACHABLE_EXTERNAL_GUI",
                                public_headers_path="include",
                                c_language_standard=None,
                                c_settings=""):
        settings = (f', swiftSettings: [.unsafeFlags(["{desktop_flag}"])]'
                    if external_unsafe else "")
        headers = ("" if public_headers_path is None
                   else f',\n            publicHeadersPath: "{public_headers_path}"')
        standard = ("" if c_language_standard is None
                    else f",\n    cLanguageStandard: .{c_language_standard}")
        self.write("Dependencies/SwiftTerm/Package.swift", f'''// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "SwiftTerm",
    products: [
        .library(name: "SwiftTerm", targets: ["SwiftTerm"]),
        .library(name: "CNative", targets: ["CNative"]),
    ],
    targets: [
        .target(
            name: "SwiftTerm",
            path: "Sources/SwiftTerm",
            sources: ["Terminal.swift"],
            plugins: [.plugin(name: "SwiftTermBuildInfoPlugin")]
        ),
        .target(
            name: "CNative",
            path: "Sources/CNative",
            sources: ["impl.c"]{headers}{c_settings}
        ),
        .executableTarget(
            name: "SwiftTermBuildInfoGenerator",
            path: "Sources/SwiftTermBuildInfoGenerator"
        ),
        .plugin(
            name: "SwiftTermBuildInfoPlugin",
            capability: .buildTool(),
            dependencies: ["SwiftTermBuildInfoGenerator"]
        ),
        .target(name: "UnusedDesktop", path: "Sources/UnusedDesktop"{settings}),
    ]{standard}
)
''')

    def write(self, relative, text):
        path = self.root / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")
        return path

    def metadata(self, refresh=False):
        if self._cached_metadata is not None and not refresh:
            return self._cached_metadata
        metadata = self.module._evaluate_repository(self.root)
        # A local path dependency has no Package.resolved pin. Supply the
        # resolved boundary explicitly instead of pretending SwiftPM wrote one.
        metadata = replace(metadata, pins={
            "swiftterm": self.module.Pin(revision=REVISION, location=LOCATION),
        })
        self._cached_metadata = metadata
        return metadata

    def collect(self, metadata=None):
        return self.module.collect_host_inputs(
            self.root, base_settings(), metadata=metadata)


class HostBuildManifestTests(unittest.TestCase):
    def setUp(self):
        self.module = load_module()
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)

    def fixture(self, name="checkout"):
        return Fixture(self.module, Path(self.temporary.name) / name)

    def test_gui_only_change_preserves_key(self):
        fixture = self.fixture()
        before = fixture.collect()
        fixture.write("Apps/MuxHavenMac/App.swift", "changed gui\n")
        fixture.write("Apps/MuxHavenMac/Views/NewView.swift", "unrelated\n")
        after = fixture.collect()
        self.assertEqual(before, after)
        self.assertEqual(self.module.host_build_key(before), self.module.host_build_key(after))

    def test_host_hook_bridge_dependency_and_toolchain_change_key(self):
        mutations = {
            "host source": lambda f: f.write("Packages/MuxHavenHost/Sources/MuxHavenHost/Host.swift", "changed\n"),
            "hook source": lambda f: f.write("Apps/MuxHavenHook/main.swift", "changed\n"),
            "agent helper source": lambda f: f.write(
                "Apps/MuxHavenAgent/MuxHavenAgentMain.swift", "changed\n"),
            "shared core": lambda f: f.write(
                "Packages/MuxHavenCore/Sources/MuxHavenCore/Core.swift", "changed\n"),
            "bridge source": lambda f: f.write(
                "Packages/MuxHavenIngress/Sources/MuxHavenIngress/OpenCodeBridgeScript.swift", "changed\n"),
            "dependency source": lambda f: f.write(
                "Dependencies/SwiftTerm/Sources/SwiftTerm/Terminal.swift", "changed\n"),
            "generated input": lambda f: f.write("Generated/HostBuildInfo.swift", "generated\n"),
        }
        for name, mutate in mutations.items():
            with self.subTest(name):
                fixture = self.fixture()
                settings = base_settings()
                if name == "generated input":
                    settings["generatedInputs"] = ["Generated/HostBuildInfo.swift"]
                    fixture.write("Generated/HostBuildInfo.swift", "before\n")
                before = self.module.host_build_key(fixture.collect(settings))
                mutate(fixture)
                after = self.module.host_build_key(fixture.collect(settings))
                self.assertNotEqual(before, after)

        fixture = self.fixture()
        before = self.module.host_build_key(fixture.collect(base_settings(toolchain="Apple Swift 6.4 old")))
        after = self.module.host_build_key(fixture.collect(base_settings(toolchain="Apple Swift 6.4 new")))
        self.assertNotEqual(before, after)

        fixture = self.fixture()
        changed = copy.deepcopy(fixture.metadata)
        changed.pins["swiftterm"] = self.module.Pin(
            revision="0" * 40, location=LOCATION)
        self.assertNotEqual(self.module.host_build_key(fixture.collect()),
                            self.module.host_build_key(fixture.collect(metadata=changed)))

        fixture = self.fixture()
        before = self.module.host_build_key(fixture.collect())
        changed = copy.deepcopy(fixture.metadata)
        host = changed.root.targets["MuxHavenHost"]
        entry = copy.deepcopy(host.entry)
        entry["dependencies"].append({"target": ["MuxHavenHook", None]})
        changed.root.targets["MuxHavenHost"] = replace(host, entry=entry)
        self.assertNotEqual(before, self.module.host_build_key(fixture.collect(metadata=changed)))

        fixture = self.fixture()
        before = self.module.host_build_key(fixture.collect())
        changed = copy.deepcopy(fixture.metadata)
        core = changed.root.targets["MuxHavenCore"]
        entry = copy.deepcopy(core.entry)
        entry["settings"].append(
            {"tool": "swift", "kind": {"define": "FEATURE"}, "condition": None})
        changed.root.targets["MuxHavenCore"] = replace(core, entry=entry)
        self.assertNotEqual(before, self.module.host_build_key(fixture.collect(metadata=changed)))

        for key, value in (("architecture", "x86_64"), ("minimumOS", "27.0"),
                           ("swiftLanguageVersion", "5"), ("configuration", "debug")):
            with self.subTest(key):
                fixture = self.fixture()
                before = self.module.host_build_key(fixture.collect())
                after = self.module.host_build_key(fixture.collect(base_settings(**{key: value})))
                self.assertNotEqual(before, after)

    def test_checkout_relocation_unicode_paths_and_unchanged_signatures_preserve_key(self):
        first = Fixture(self.module, Path(self.temporary.name) / "first")
        second = Fixture(self.module, Path(self.temporary.name) / "relocated a'b 雪" / "checkout")
        for fixture in (first, second):
            fixture.write("Packages/MuxHavenHost/Sources/MuxHavenHost/Ünicode-雪.swift", "unicode\n")
            target = fixture.metadata.root.targets["MuxHavenHost"]
            fixture.metadata.root.targets["MuxHavenHost"] = replace(
                target,
                selected_sources=target.selected_sources + ("Ünicode-雪.swift",))
        first_key = self.module.host_build_key(first.collect())
        second_key = self.module.host_build_key(second.collect())
        self.assertEqual(first_key, second_key)

        second.write("Packages/MuxHavenHost/Sources/MuxHavenHost/Ünicode-雪.swift", "changed\n")
        self.assertNotEqual(first_key, self.module.host_build_key(second.collect()))

        # Whole-app dirty state, a desktop source receipt and a fake signature are not Host inputs.
        first.write("Apps/MuxHavenMac/Dirty.swift", "dirty\n")
        first.write("build/App.app/Contents/Resources/release-source.json",
                    '{"commit":"' + "a" * 40 + '","dirty":true}\n')
        first.write("build/App.app/Contents/Resources/runtime-build.json",
                    '{"schema":1,"commit":"' + "a" * 40 + '","dirty":true}\n')
        first.write("build/App.app/Contents/_CodeSignature/CodeResources", "signature\n")
        self.assertEqual(first_key, self.module.host_build_key(first.collect()))

    def test_manifest_is_schema_one_canonical_and_path_free(self):
        fixture = self.fixture()
        manifest = fixture.collect()
        self.assertEqual(manifest["schema"], 1)
        self.assertEqual(manifest["inputsSchema"], 1)
        key = self.module.host_build_key(manifest)
        self.assertRegex(key, r"^[0-9a-f]{64}$")
        canonical = json.dumps(manifest, sort_keys=True, separators=(",", ":"), ensure_ascii=False)
        self.assertEqual(key, hashlib.sha256(canonical.encode("utf-8")).hexdigest())
        self.assertEqual(self.module.host_build_key({**manifest, "key": key}), key)
        with self.assertRaises(self.module.HostBuildManifestError):
            self.module.host_build_key({**manifest, "schema": True})
        with self.assertRaises(self.module.HostBuildManifestError):
            self.module.host_build_key({**manifest, "schema": 2})
        text = json.dumps(manifest, sort_keys=True, ensure_ascii=False)
        self.assertNotIn(str(fixture.root), text)
        self.assertNotIn(str(self.temporary.name), text)
        self.assertNotIn("file://", text)
        for entry in manifest["files"]:
            self.assertFalse(os.path.isabs(entry["path"]))
            self.assertNotIn("..", Path(entry["path"]).parts)

    def test_swiftpm_and_xcode_equivalent_settings_normalize_to_one_key(self):
        fixture = self.fixture()
        swiftpm = base_settings(platform="macos", configuration="release", swiftLanguageVersion="6",
                                compilerFlags=["-parse-as-library"])
        xcode = base_settings(platform="macosx", configuration="Release", architecture="ARM64",
                              swiftLanguageVersion="6.0", compilerFlags=["-parse-as-library"])
        self.assertEqual(self.module.normalize_build_settings(swiftpm),
                         self.module.normalize_build_settings(xcode))
        self.assertEqual(self.module.host_build_key(fixture.collect(swiftpm)),
                         self.module.host_build_key(fixture.collect(xcode)))

    def test_unknown_dependency_setting_and_credential_are_rejected(self):
        fixture = self.fixture()
        changed = copy.deepcopy(fixture.metadata)
        host = changed.root.targets["MuxHavenHost"]
        entry = copy.deepcopy(host.entry)
        entry["dependencies"].append({"binary": ["Mystery", "missing"]})
        changed.root.targets["MuxHavenHost"] = replace(host, entry=entry)
        with self.assertRaises(self.module.HostBuildManifestError):
            fixture.collect(metadata=changed)

        with self.assertRaises(self.module.HostBuildManifestError):
            fixture.collect(base_settings(unknownSetting=True))
        with self.assertRaises(self.module.HostBuildManifestError):
            fixture.collect(base_settings(toolchain="/Users/example/toolchain"))
        with self.assertRaises(self.module.HostBuildManifestError):
            fixture.collect(base_settings(generatedInputs=["../outside.swift"]))

        changed = copy.deepcopy(fixture.metadata)
        changed.pins["swiftterm"] = self.module.Pin(
            revision=REVISION,
            location="https://" + "user:" + "fixture" + "@example.invalid/SwiftTerm.git")
        with self.assertRaises(self.module.HostBuildManifestError):
            fixture.collect(metadata=changed)

    def test_unreachable_desktop_metadata_does_not_break_production_collection(self):
        fixture = ProductionFixture(
            self.module, Path(self.temporary.name) / "production desktop",
            gui_unsafe=True, external_unsafe=True)
        metadata = fixture.metadata()
        manifest = fixture.collect(metadata)
        targets = {(entry["package"], entry["name"]) for entry in manifest["targets"]}
        self.assertIn(("root", "MuxHavenHostService"), targets)
        self.assertNotIn(("root", "MuxHavenMac"), targets)
        self.assertNotIn(("swiftterm", "UnusedDesktop"), targets)
        paths = {(entry["package"], entry["path"]) for entry in manifest["files"]}
        self.assertNotIn(("root", "Apps/MuxHavenMac/App.swift"), paths)
        before = self.module.host_build_key(manifest)

        fixture.write("Apps/MuxHavenMac/App.swift", "changed desktop\n")
        self.assertEqual(before, self.module.host_build_key(fixture.collect(metadata)))

        fixture.write_root_manifest(gui_unsafe=True, gui_flag="-DOTHER_GUI_SETTING")
        fixture.write_external_manifest(
            external_unsafe=True, desktop_flag="-DOTHER_EXTERNAL_GUI_SETTING")
        self.assertEqual(before, self.module.host_build_key(fixture.collect(
            fixture.metadata(refresh=True))))

    def test_production_generated_plugin_inputs_affect_key(self):
        fixture = ProductionFixture(
            self.module, Path(self.temporary.name) / "generated inputs")
        metadata = fixture.metadata()
        manifest = fixture.collect(metadata)
        files = {(entry["package"], entry["path"]): entry for entry in manifest["files"]}
        terminfo = files[("swiftterm", "swifterm-terminfo")]
        self.assertEqual(terminfo["kind"], "generated")
        self.assertEqual(len(manifest["generators"]), 1)
        generator = manifest["generators"][0]
        self.assertEqual(generator["package"], "swiftterm")
        self.assertEqual(generator["plugin"], "SwiftTermBuildInfoPlugin")
        self.assertEqual(generator["generator"], "SwiftTermBuildInfoGenerator")
        self.assertEqual(generator["targets"], ["SwiftTerm"])
        self.assertEqual(generator["inputs"], ["swifterm-terminfo"])
        self.assertEqual(generator["sourceControl"], {
            "branch": None, "tag": None, "commit": None, "dirty": None,
        })
        self.assertNotIn("environment", generator)

        with mock.patch.dict(os.environ, {}, clear=False):
            for name in GENERATOR_ENVIRONMENT:
                os.environ.pop(name, None)
            before = self.module.host_build_key(fixture.collect(metadata))
            with mock.patch.dict(os.environ, {"SWIFTTERM_BUILD_TAG": "fixture-tag"}):
                after_environment = fixture.collect(metadata)
        self.assertNotEqual(before, self.module.host_build_key(after_environment))
        self.assertEqual(
            after_environment["generators"][0]["sourceControl"]["tag"], "fixture-tag")

        fixture.write("Dependencies/SwiftTerm/swifterm-terminfo",
                      "fixture|fixture,\n\tam,\n\tbel=^G,\n")
        after_terminfo = fixture.collect(metadata)
        self.assertNotEqual(before, self.module.host_build_key(after_terminfo))
        self.assertNotEqual(
            terminfo["sha256"],
            {(entry["package"], entry["path"]): entry for entry in after_terminfo["files"]}
            [("swiftterm", "swifterm-terminfo")]["sha256"])

        fixture.write("Dependencies/SwiftTerm/.git/HEAD", "ref: refs/heads/fixture\n")
        fixture.write("Dependencies/SwiftTerm/.git/refs/heads/fixture", "b" * 40 + "\n")
        after_state = fixture.collect(metadata)
        self.assertEqual(after_state["generators"][0]["sourceControl"]["branch"], "fixture")
        self.assertEqual(after_state["generators"][0]["sourceControl"]["commit"], "b" * 40)
        self.assertNotEqual(before, self.module.host_build_key(after_state))

    def test_production_public_header_selection_and_clang_standards_affect_key(self):
        fixture = ProductionFixture(
            self.module, Path(self.temporary.name) / "clang metadata")
        metadata = fixture.metadata()
        manifest = fixture.collect(metadata)
        initial = next(entry for entry in manifest["targets"]
                       if entry["name"] == "CNative")
        self.assertEqual(initial["publicHeadersPath"], "include")
        self.assertIsNone(initial["cLanguageStandard"])
        self.assertIsNone(initial["cxxLanguageStandard"])
        before = self.module.host_build_key(manifest)

        fixture.write_external_manifest(public_headers_path="alternate")
        changed = fixture.collect(fixture.metadata(refresh=True))
        changed_target = next(entry for entry in changed["targets"]
                              if entry["name"] == "CNative")
        self.assertEqual(changed_target["publicHeadersPath"], "alternate")
        self.assertNotEqual(before, self.module.host_build_key(changed))

        fixture.write_external_manifest(public_headers_path="./include")
        normalized = fixture.collect(fixture.metadata(refresh=True))
        normalized_target = next(entry for entry in normalized["targets"]
                                 if entry["name"] == "CNative")
        self.assertEqual(normalized_target["publicHeadersPath"], "include")
        self.assertEqual(before, self.module.host_build_key(normalized))

        fixture.write_external_manifest(c_language_standard="gnu11")
        standard = fixture.collect(fixture.metadata(refresh=True))
        standard_target = next(entry for entry in standard["targets"]
                               if entry["name"] == "CNative")
        self.assertEqual(standard_target["cLanguageStandard"], "gnu11")
        self.assertNotEqual(before, self.module.host_build_key(standard))

    def test_production_disable_warning_setting_is_classified(self):
        fixture = ProductionFixture(
            self.module, Path(self.temporary.name) / "warning setting")
        metadata = fixture.metadata()
        manifest = fixture.collect(metadata)
        initial = next(entry for entry in manifest["targets"]
                       if entry["name"] == "CNative")
        self.assertEqual(initial["settings"], [])
        before = self.module.host_build_key(manifest)

        fixture.write_external_manifest(
            c_settings=',\n            cSettings: [.disableWarning("shorten-64-to-32")]')
        changed = fixture.collect(fixture.metadata(refresh=True))
        changed_target = next(entry for entry in changed["targets"]
                              if entry["name"] == "CNative")
        self.assertEqual(changed_target["settings"], [{
            "tool": "c", "kind": "disableWarning",
            "value": {"_0": "shorten-64-to-32"},
        }])
        self.assertNotEqual(before, self.module.host_build_key(changed))

        dump, describe = self.module._load_external_metadata(fixture.external)
        for target in dump["targets"]:
            if target["name"] == "CNative":
                target["settings"] = [{
                    "tool": "c", "kind": {"mysteryWarning": {"_0": "mystery"}},
                    "condition": None,
                }]
        with mock.patch.object(
                self.module, "_load_external_metadata", return_value=(dump, describe)):
            with self.assertRaises(self.module.HostBuildManifestError):
                fixture.collect(metadata)

    def test_unknown_reachable_clang_configuration_is_rejected(self):
        fixture = ProductionFixture(
            self.module, Path(self.temporary.name) / "unknown clang")
        dump, describe = self.module._load_external_metadata(fixture.external)
        for target in dump["targets"]:
            if target["name"] == "CNative":
                target["mysteryClangSetting"] = True
        with mock.patch.object(
                self.module, "_load_external_metadata", return_value=(dump, describe)):
            with self.assertRaises(self.module.HostBuildManifestError):
                fixture.collect(fixture.metadata())

    def test_production_generator_dirty_boolean_equivalence_is_canonical(self):
        fixture = ProductionFixture(
            self.module, Path(self.temporary.name) / "dirty boolean")
        metadata = fixture.metadata()
        with mock.patch.dict(os.environ, {}, clear=False):
            for name in GENERATOR_ENVIRONMENT:
                os.environ.pop(name, None)
            baseline_manifest = fixture.collect(metadata)
            baseline = self.module.host_build_key(baseline_manifest)
            self.assertEqual(
                baseline_manifest["generators"][0]["sourceControl"],
                {"branch": None, "tag": None, "commit": None, "dirty": None})

            def collect_with(**values):
                with mock.patch.dict(os.environ, values, clear=False):
                    return fixture.collect(metadata)

            true_keys = set()
            for value in ("true", "TRUE", "1", "yes", "YeS"):
                generated = collect_with(SWIFTTERM_BUILD_DIRTY=value)
                self.assertIs(
                    generated["generators"][0]["sourceControl"]["dirty"], True)
                true_keys.add(self.module.host_build_key(generated))
            self.assertEqual(len(true_keys), 1)
            false_keys = set()
            for value in ("false", "FALSE", "0", "no", "No"):
                generated = collect_with(SWIFTTERM_BUILD_DIRTY=value)
                self.assertIs(
                    generated["generators"][0]["sourceControl"]["dirty"], False)
                false_keys.add(self.module.host_build_key(generated))
            self.assertEqual(len(false_keys), 1)
            self.assertNotEqual(true_keys, false_keys)

            invalid = collect_with(SWIFTTERM_BUILD_DIRTY="definitely-not-a-boolean")
            self.assertIsNone(invalid["generators"][0]["sourceControl"]["dirty"])
            self.assertEqual(baseline, self.module.host_build_key(invalid))

    def test_production_generator_fully_overridden_git_fallback_is_ignored(self):
        fixture = ProductionFixture(
            self.module, Path(self.temporary.name) / "overridden fallback")
        metadata = fixture.metadata()
        fixture.write("Dependencies/SwiftTerm/.git/HEAD",
                      "ref: refs/heads/fallback-one\n")
        fixture.write("Dependencies/SwiftTerm/.git/refs/heads/fallback-one",
                      "a" * 40 + "\n")
        overrides = {
            "SWIFTTERM_BUILD_BRANCH": "effective-branch",
            "SWIFTTERM_BUILD_TAG": "v-effective",
            "SWIFTTERM_BUILD_COMMIT": "c" * 40,
            "SWIFTTERM_BUILD_DIRTY": "true",
        }
        with mock.patch.dict(os.environ, overrides, clear=False):
            first = fixture.collect(metadata)
            fixture.write("Dependencies/SwiftTerm/.git/HEAD",
                          "ref: refs/heads/fallback-two\n")
            fixture.write("Dependencies/SwiftTerm/.git/refs/heads/fallback-two",
                          "b" * 40 + "\n")
            fixture.write("Dependencies/SwiftTerm/.git/index", "changed index\n")
            second = fixture.collect(metadata)
        self.assertEqual(first, second)
        self.assertEqual(first["generators"][0]["sourceControl"], {
            "branch": "effective-branch",
            "tag": "v-effective",
            "commit": "c" * 40,
            "dirty": True,
        })

    def test_production_external_source_selection_and_c_headers_affect_key(self):
        fixture = ProductionFixture(
            self.module, Path(self.temporary.name) / "source selection")
        metadata = fixture.metadata()
        manifest = fixture.collect(metadata)
        files = {(entry["package"], entry["path"]) for entry in manifest["files"]}
        self.assertIn(("swiftterm", "Sources/SwiftTerm/Terminal.swift"), files)
        self.assertNotIn(("swiftterm", "Sources/SwiftTerm/Unused.swift"), files)
        self.assertIn(("swiftterm", "Sources/CNative/impl.c"), files)
        self.assertIn(("swiftterm", "Sources/CNative/include/CNative.h"), files)
        self.assertNotIn(("swiftterm", "Sources/CNative/unused.c"), files)

        before = self.module.host_build_key(fixture.collect(metadata))
        fixture.write("Dependencies/SwiftTerm/Sources/SwiftTerm/Unused.swift", "changed unused\n")
        fixture.write("Dependencies/SwiftTerm/Sources/CNative/unused.c", "int changed_unused;\n")
        self.assertEqual(before, self.module.host_build_key(fixture.collect(metadata)))

        fixture.write("Dependencies/SwiftTerm/Sources/SwiftTerm/Terminal.swift", "changed terminal\n")
        after_swift = fixture.collect(metadata)
        self.assertNotEqual(before, self.module.host_build_key(after_swift))

        baseline = self.module.host_build_key(after_swift)
        fixture.write("Dependencies/SwiftTerm/Sources/CNative/include/CNative.h",
                      "int c_value(void);\nint c_other(void);\n")
        self.assertNotEqual(baseline, self.module.host_build_key(fixture.collect(metadata)))

    def test_unknown_reachable_generator_and_source_language_are_rejected(self):
        fixture = self.fixture()
        fixture.write("Packages/MuxHavenHost/Sources/MuxHavenHost/Mystery.swift", "mystery\n")
        changed = copy.deepcopy(fixture.metadata)
        changed.root.targets["MysteryPlugin"] = self.module.TargetDescriptor(
            name="MysteryPlugin", kind="plugin",
            path=fixture.root / "Packages/MuxHavenHost/Sources/MuxHavenHost",
            module_type="PluginTarget", selected_sources=("Mystery.swift",),
            entry={"type": "plugin", "dependencies": [], "pluginUsages": [],
                   "settings": [], "resources": []})
        host = changed.root.targets["MuxHavenHost"]
        entry = copy.deepcopy(host.entry)
        entry["pluginUsages"].append({"plugin": ["MysteryPlugin", None]})
        changed.root.targets["MuxHavenHost"] = replace(host, entry=entry)
        with self.assertRaises(self.module.HostBuildManifestError):
            fixture.collect(metadata=changed)

        fixture.write("Packages/MuxHavenCore/Sources/MuxHavenCore/Bad.zig", "bad\n")
        changed = copy.deepcopy(fixture.metadata)
        core = changed.root.targets["MuxHavenCore"]
        changed.root.targets["MuxHavenCore"] = replace(
            core, selected_sources=core.selected_sources + ("Bad.zig",))
        with self.assertRaises(self.module.HostBuildManifestError):
            fixture.collect(metadata=changed)

    def test_real_repository_manifest_and_cli(self):
        checkouts = REPOSITORY / ".build" / "checkouts" / "SwiftTerm"
        if not checkouts.is_dir():
            self.skipTest("SwiftPM checkouts are not resolved in this checkout")
        manifest = self.module.collect_host_inputs(REPOSITORY, base_settings())
        self.assertEqual(self.module.host_build_key(manifest),
                         self.module.host_build_key(self.module.collect_host_inputs(
                             REPOSITORY, base_settings())))
        targets = {(entry["package"], entry["name"]) for entry in manifest["targets"]}
        self.assertEqual(targets, {
            ("root", "MuxHavenHostService"), ("root", "MuxHavenHook"),
            ("root", "MuxHavenAgent"),
            ("root", "MuxHavenCore"), ("root", "MuxHavenHost"),
            ("root", "MuxHavenIngress"), ("root", "CSQLite"),
            ("swiftterm", "SwiftTerm"), ("swiftterm", "SwiftTermBuildInfoPlugin"),
            ("swiftterm", "SwiftTermBuildInfoGenerator"),
            ("swift-asn1", "SwiftASN1"),
            ("swift-certificates", "X509"), ("swift-certificates", "_CertificateInternals"),
            ("swift-crypto", "CCryptoBoringSSL"), ("swift-crypto", "Crypto"),
            ("swift-crypto", "CryptoBoringWrapper"), ("swift-crypto", "CryptoExtras"),
            ("swift-crypto", "_CryptoExtras"),
        })
        self.assertEqual([entry["identity"] for entry in manifest["dependencies"]], [
            "swift-asn1", "swift-certificates", "swift-crypto", "swiftterm",
        ])
        text = json.dumps(manifest, sort_keys=True, ensure_ascii=False)
        self.assertNotIn(str(REPOSITORY), text)
        self.assertNotIn("/Users/", text)

        with tempfile.TemporaryDirectory() as folder:
            settings = Path(folder) / "settings.json"
            settings.write_text(json.dumps(base_settings()), encoding="utf-8")
            output = Path(folder) / "host-build.json"
            subprocess.run(
                [sys.executable, str(MODULE_PATH), "--repository", str(REPOSITORY),
                 "--settings", str(settings), "--output", str(output)],
                check=True, capture_output=True, text=True)
            written = json.loads(output.read_text())
            self.assertEqual(written["schema"], 1)
            self.assertEqual(written["inputsSchema"], 1)
            self.assertEqual(written["key"], self.module.host_build_key(written))
            self.assertNotIn(str(REPOSITORY), output.read_text())
            self.assertNotIn(str(REPOSITORY), json.dumps(written["files"], ensure_ascii=False))


class WriteHostSettingsTests(unittest.TestCase):
    """The settings helper must accept the real xcrun Swift version shape."""

    def load_settings(self):
        spec = importlib.util.spec_from_file_location("write_host_settings", SETTINGS_PATH)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module

    def arguments(self, **changes):
        values = {
            "configuration": "Release",
            "architecture": "ARM64",
            "minimum_os": "26.0",
            "swift_language_version": "6.0",
            "toolchain": None,
            "parse_as_library": True,
        }
        values.update(changes)
        return argparse.Namespace(**values)

    def version_output(self, first_line):
        return subprocess.CompletedProcess(
            ["/usr/bin/xcrun", "swift", "--version"], 0,
            stdout=first_line + "\nTarget: arm64-apple-macosx26.0\n", stderr="")

    def test_toolchain_text_accepts_the_swift_driver_prefixed_version(self):
        # Actual `xcrun swift --version` on this toolchain prefixes the driver
        # banner. The helper must still derive the same Apple Swift text the
        # local build and the native release phase feed to the manifest.
        module = self.load_settings()
        completed = self.version_output(
            "swift-driver version: 1.168.6 Apple Swift version 6.4 "
            "(swiftlang-6.4.0.34.1 clang-2100.3.34.1)")
        with mock.patch.object(module.subprocess, "run", return_value=completed) as run:
            toolchain = module.toolchain_text()
        run.assert_called_once_with(
            ["/usr/bin/xcrun", "swift", "--version"],
            check=True, capture_output=True, text=True, timeout=60)
        self.assertEqual(
            toolchain, "Apple Swift 6.4 (swiftlang-6.4.0.34.1 clang-2100.3.34.1)")
        settings = module.settings(self.arguments(toolchain=toolchain))
        self.assertEqual(settings["toolchain"], toolchain)
        self.assertEqual(settings["compilerFlags"], ["-parse-as-library"])

    def test_toolchain_text_keeps_the_plain_apple_swift_first_line(self):
        module = self.load_settings()
        completed = self.version_output(
            "Apple Swift version 6.4 (swiftlang-6.4.0.34.1 clang-2100.3.34.1)")
        with mock.patch.object(module.subprocess, "run", return_value=completed):
            self.assertEqual(
                module.toolchain_text(),
                "Apple Swift 6.4 (swiftlang-6.4.0.34.1 clang-2100.3.34.1)")

    def test_toolchain_text_rejects_an_unrecognized_toolchain(self):
        module = self.load_settings()
        completed = self.version_output("swift-driver version: 1.168.6")
        with mock.patch.object(module.subprocess, "run", return_value=completed):
            with self.assertRaises(ValueError):
                module.toolchain_text()


if __name__ == "__main__":
    unittest.main()
