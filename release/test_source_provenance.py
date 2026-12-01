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
            "GITHUB_WORKSPACE": "/hosted/repository",
            "GITHUB_REPOSITORY": "bigtomcat6/muxhaven",
            "GITHUB_RUN_ID": "12345",
            "GITHUB_RUN_ATTEMPT": "2",
            "GITHUB_REF": "refs/heads/main",
            "MUXHAVEN_SOURCE_SHA": "a" * 40,
            "MUXHAVEN_RELEASE_TAG": "v0.1.21",
            "MUXHAVEN_RELEASE_VERSION": "0.1.21",
            "MUXHAVEN_BUILD_NUMBER": "60",
            "TARGET_BUILD_DIR": str(target),
            "UNLOCALIZED_RESOURCES_FOLDER_PATH": "MuxHaven.app/Contents/Resources",
        }

    def test_writes_exact_receipt_from_verified_source(self):
        with tempfile.TemporaryDirectory() as temporary:
            env = self.environment(Path(temporary))
            path = module.write_receipt(env, lambda repository: "a" * 40)
            self.assertEqual(json.loads(path.read_text()), {
                "schema": 2, "repository": "bigtomcat6/muxhaven", "commit": "a" * 40,
                "tag": "v0.1.21", "version": "0.1.21", "build": "60",
                "run_id": 12345, "run_attempt": 2, "ref": "refs/heads/main",
            })
            self.assertEqual(path, Path(temporary) / "MuxHaven.app/Contents/Resources/release-source.json")

    def test_rejects_wrong_source_head_without_writing(self):
        with tempfile.TemporaryDirectory() as temporary:
            with self.assertRaisesRegex(ValueError, "source commit"):
                module.write_receipt(self.environment(Path(temporary)), lambda repository: "b" * 40)
            self.assertEqual(list(Path(temporary).iterdir()), [])

    def test_measured_build_mapping_is_exact(self):
        self.assertEqual(module.expected_build("v0.1.20"), "59")
        self.assertEqual(module.expected_build("v0.1.21"), "60")
        self.assertEqual(module.expected_build("v0.1.99"), "138")

    def test_reads_actual_git_repository(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            repository = root / "repository"
            repository.mkdir()
            subprocess.run(["/usr/bin/git", "init", "--quiet", str(repository)], check=True)
            subprocess.run(["/usr/bin/git", "-C", str(repository), "-c", "user.name=Release Test",
                            "-c", "user.email=release-test@example.invalid",
                            "-c", "commit.gpgsign=false", "commit", "--quiet",
                            "--allow-empty", "-m", "test(source): source fixture"], check=True)
            head = subprocess.check_output(["/usr/bin/git", "-C", str(repository), "rev-parse", "HEAD"], text=True).strip()
            env = self.environment(root / "products")
            env.update(GITHUB_WORKSPACE=str(repository), MUXHAVEN_SOURCE_SHA=head)
            receipt = module.write_receipt(env)
            self.assertEqual(json.loads(receipt.read_text())["commit"], head)

    def test_rejects_non_release_context_and_unsafe_output(self):
        cases = [("MUXHAVEN_RELEASE_TAG", "v0.2.0"), ("MUXHAVEN_RELEASE_TAG", "v0.1.01"),
                 ("MUXHAVEN_SOURCE_SHA", "main"), ("GITHUB_RUN_ID", ""),
                 ("GITHUB_RUN_ATTEMPT", "0"), ("GITHUB_REPOSITORY", "fork/muxhaven"),
                 ("GITHUB_REF", "refs/heads/feature"),
                 ("MUXHAVEN_BUILD_NUMBER", "59"),
                 ("MUXHAVEN_RELEASE_VERSION", "0.1.20"),
                 ("MUXHAVEN_RELEASE_TAG", "v0.1.19"),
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
