import importlib.util
import json
from pathlib import Path
import subprocess
import tempfile
import unittest


spec = importlib.util.spec_from_file_location(
    "source_provenance", Path(__file__).with_name("write-source-provenance.py")
)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class SourceProvenanceTests(unittest.TestCase):
    def environment(self, target):
        return {
            "CI_PRIMARY_REPOSITORY_PATH": "/cloud/repository",
            "CI_COMMIT": "a" * 40,
            "CI_TAG": "v0.1.0",
            "CI_BUILD_ID": "cloud-build",
            "CI_WORKFLOW_ID": "cloud-workflow",
            "TARGET_BUILD_DIR": str(target),
            "UNLOCALIZED_RESOURCES_FOLDER_PATH": "MuxHaven.app/Contents/Resources",
        }

    def test_writes_exact_receipt_from_verified_source(self):
        with tempfile.TemporaryDirectory() as temporary:
            env = self.environment(Path(temporary))
            path = module.write_receipt(env, lambda repository: "a" * 40)
            self.assertEqual(json.loads(path.read_text()), {
                "schema": 1, "commit": "a" * 40, "tag": "v0.1.0",
                "build_id": "cloud-build", "workflow_id": "cloud-workflow",
            })
            self.assertEqual(path, Path(temporary) / "MuxHaven.app/Contents/Resources/release-source.json")

    def test_rejects_wrong_checkout_without_writing(self):
        with tempfile.TemporaryDirectory() as temporary:
            with self.assertRaisesRegex(ValueError, "source commit"):
                module.write_receipt(self.environment(Path(temporary)), lambda repository: "b" * 40)
            self.assertEqual(list(Path(temporary).iterdir()), [])

    def test_reads_actual_git_checkout(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            checkout = root / "repository"
            checkout.mkdir()
            subprocess.run(["/usr/bin/git", "init", "--quiet", str(checkout)], check=True)
            subprocess.run(["/usr/bin/git", "-C", str(checkout), "-c", "user.name=Release Test",
                            "-c", "user.email=release-test@example.invalid", "commit", "--quiet",
                            "--allow-empty", "-m", "Source fixture"], check=True)
            head = subprocess.check_output(["/usr/bin/git", "-C", str(checkout), "rev-parse", "HEAD"], text=True).strip()
            env = self.environment(root / "products")
            env.update(CI_PRIMARY_REPOSITORY_PATH=str(checkout), CI_COMMIT=head)
            receipt = module.write_receipt(env)
            self.assertEqual(json.loads(receipt.read_text())["commit"], head)

    def test_rejects_non_release_context_and_unsafe_output(self):
        cases = [("CI_TAG", "v0.2.0"), ("CI_TAG", "v0.1.01"),
                 ("CI_COMMIT", "main"), ("CI_BUILD_ID", ""),
                 ("CI_WORKFLOW_ID", ""),
                 ("UNLOCALIZED_RESOURCES_FOLDER_PATH", "../outside")]
        for key, value in cases:
            with self.subTest(key=key, value=value), tempfile.TemporaryDirectory() as temporary:
                env = self.environment(Path(temporary))
                env[key] = value
                with self.assertRaises(ValueError):
                    module.write_receipt(env, lambda repository: "a" * 40)
                self.assertEqual(list(Path(temporary).iterdir()), [])


if __name__ == "__main__":
    unittest.main()
