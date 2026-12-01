import importlib.util
import json
from pathlib import Path
import subprocess
import tempfile
import unittest


def load_module():
    path = Path(__file__).with_name("write-runtime-provenance.py")
    spec = importlib.util.spec_from_file_location("runtime_provenance", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class RuntimeProvenanceTests(unittest.TestCase):
    def test_receipt_identifies_clean_and_dirty_source_without_machine_paths(self):
        module = load_module()
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder) / "repository"
            root.mkdir()
            def git(*args):
                return subprocess.check_output(["/usr/bin/git", "-C", str(root), *args], text=True).strip()
            git("init", "-q")
            (root / "file").write_text("original")
            git("add", "file")
            git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-qm", "fixture")
            output = Path(folder) / "runtime-build.json"
            module.write_receipt(root, output)
            self.assertEqual(json.loads(output.read_text()), {"schema": 1, "commit": git("rev-parse", "HEAD"), "dirty": False})
            (root / "file").write_text("changed")
            module.write_receipt(root, output)
            self.assertIs(json.loads(output.read_text())["dirty"], True)
            self.assertNotIn(folder, output.read_text())

    def test_host_build_is_written_separately_from_desktop_receipt(self):
        module = load_module()
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder) / "repository"
            for relative, text in {
                "Apps/MuxHavenHostService/main.swift": "service\n",
                "Apps/MuxHavenHook/main.swift": "hook\n",
                "Packages/MuxHavenCore/Core.swift": "core\n",
                "Packages/MuxHavenIngress/Bridge.swift": "bridge\n",
                "Packages/MuxHavenHost/Host.swift": "host\n",
                "Packages/CSQLite/module.modulemap": "module CSQLite [system] {}\n",
            }.items():
                path = root / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(text)
            (root / "Package.swift").write_text("""// swift-tools-version: 6.2
import PackageDescription
let package = Package(
    name: "Fixture",
    platforms: [.macOS(.v26)],
    targets: [
        .systemLibrary(name: "CSQLite", path: "Packages/CSQLite"),
        .target(name: "MuxHavenCore", path: "Packages/MuxHavenCore"),
        .target(name: "MuxHavenIngress", dependencies: ["MuxHavenCore"], path: "Packages/MuxHavenIngress"),
        .target(name: "MuxHavenHost", dependencies: ["MuxHavenCore", "MuxHavenIngress", "CSQLite"], path: "Packages/MuxHavenHost"),
        .executableTarget(name: "MuxHavenHostService", dependencies: ["MuxHavenHost", "MuxHavenCore", "MuxHavenIngress"], path: "Apps/MuxHavenHostService"),
        .executableTarget(name: "MuxHavenHook", dependencies: ["MuxHavenIngress", "MuxHavenCore"], path: "Apps/MuxHavenHook"),
    ]
)
""")
            settings = {
                "platform": "macos", "configuration": "release", "architecture": "arm64",
                "minimumOS": "26.0", "swiftLanguageVersion": "6",
                "toolchain": "Apple Swift 6.4 fixture",
                "compilerFlags": [], "linkerFlags": [], "generatedInputs": [],
            }
            subprocess.run(["/usr/bin/git", "init", "-q", str(root)], check=True)
            (root / "file").write_text("fixture")
            subprocess.run(["/usr/bin/git", "-C", str(root), "add", "file"], check=True)
            subprocess.run(["/usr/bin/git", "-C", str(root), "-c", "user.name=Fixture",
                            "-c", "user.email=fixture@example.invalid", "commit", "-qm", "fixture"],
                           check=True)
            desktop = Path(folder) / "runtime-build.json"
            host = Path(folder) / "host-build.json"
            module.write_receipt(root, desktop)
            module.write_host_build(root, settings, host)
            desktop_receipt = json.loads(desktop.read_text())
            host_receipt = json.loads(host.read_text())
            self.assertEqual(set(desktop_receipt), {"schema", "commit", "dirty"})
            self.assertEqual(host_receipt["schema"], 1)
            self.assertEqual(host_receipt["inputsSchema"], 1)
            self.assertRegex(host_receipt["key"], r"^[0-9a-f]{64}$")
            self.assertNotIn("commit", host_receipt)
            self.assertNotIn("dirty", host_receipt)
            self.assertNotIn(folder, host.read_text())


if __name__ == "__main__":
    unittest.main()
