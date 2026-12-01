"""The nonpublishing Build preflight cannot share a path with release mutation."""
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[3]
WORKFLOW = ROOT / '.github' / 'workflows' / 'release.yml'
SOURCE = WORKFLOW.read_text()


def input_block(name):
    match = re.search(rf'(?m)^      {re.escape(name)}:\n((?:        .*\n)+)', SOURCE)
    if match is None:
        raise AssertionError(f'missing workflow input {name}')
    return match.group(1)


def job_block(name):
    match = re.search(rf'(?m)^  {re.escape(name)}:\n', SOURCE)
    if match is None:
        raise AssertionError(f'missing workflow job {name}')
    following = re.search(r'(?m)^  \S', SOURCE[match.end():])
    end = match.end() + following.start() if following else len(SOURCE)
    return SOURCE[match.start():end]


def step_names(block):
    return re.findall(r'(?m)^      - name: (.+)$', block)


class ReleaseWorkflowTests(unittest.TestCase):
    def test_preflight_only_is_an_explicit_default_off_fixed_sha_opt_in(self):
        self.assertIn('type: boolean', input_block('preflight_only'))
        self.assertIn('default: false', input_block('preflight_only'))
        expected = input_block('expected_source_sha')
        self.assertIn('type: string', expected)
        self.assertIn("default: ''", expected)

    def test_owner_and_default_branch_gates_are_mutually_exclusive(self):
        release = job_block('release')
        preflight = job_block('build-preflight')
        for block in (release, preflight):
            self.assertIn('github.actor == github.repository_owner', block)
            self.assertIn("format('refs/heads/{0}', github.event.repository.default_branch)", block)
        self.assertIn('inputs.preflight_only != true', release)
        self.assertIn('inputs.preflight_only == true', preflight)
        self.assertNotIn('inputs.preflight_only == true', release)

    def test_build_preflight_admission_rejects_reruns_and_foreign_triggers(self):
        preflight = job_block('build-preflight')
        self.assertIn('github.triggering_actor == github.repository_owner', preflight)
        self.assertIn("github.run_attempt == '1'", preflight)
        self.assertNotIn('github.run_attempt ==', job_block('release'))

    def test_jobs_share_the_existing_release_runner_and_serialization(self):
        release = job_block('release')
        preflight = job_block('build-preflight')
        runner = re.search(r'(?m)^    runs-on: (.+)$', release).group(1)
        self.assertEqual(runner, re.search(r'(?m)^    runs-on: (.+)$', preflight).group(1))
        self.assertIn('group: muxhaven-dmg-release', SOURCE)
        self.assertIn('cancel-in-progress: false', SOURCE)
        for block in (release, preflight):
            self.assertIn('timeout-minutes: 360', block)

    def test_build_preflight_steps_are_a_closed_allowlist(self):
        preflight = job_block('build-preflight')
        self.assertEqual(step_names(preflight), [
            'Check out the exact trusted source',
            'Validate the pinned Build preflight dispatch',
            'Prepare Node for portable bridge tests',
            'Run portable release suites',
            'Run the same-SHA Cloud Build preflight',
        ])
        self.assertIn('scripts/release/dispatch.py --mode build-preflight', preflight)
        self.assertIn('--purpose build-preflight', preflight)
        self.assertIn('--expected-source-sha "$EXPECTED_SOURCE_SHA"', preflight)

    def test_build_preflight_cannot_reach_release_mutation(self):
        preflight = job_block('build-preflight')
        for token in ('release.py', 'cloud-upload', 'package-dmg', 'gh release', 'git tag',
                      'git push', 'RELEASE_GITHUB_TOKEN', 'XCODE_CLOUD_WORKFLOW_ID',
                      '--resume-reserved-release', '--retry-failed-build'):
            with self.subTest(token=token):
                self.assertNotIn(token, preflight)
        for token in ('prepare', 'reserve', 'publish', 'upload'):
            with self.subTest(token=token):
                self.assertIsNone(re.search(rf'(?m)^\s+.*\b{token}\b', preflight))

    def test_standard_release_keeps_its_existing_orchestration_sequence(self):
        release = job_block('release')
        self.assertEqual(step_names(release), [
            'Check out the exact trusted source',
            'Validate the standard release dispatch',
            'Prepare Node for portable bridge tests',
            'Run portable release suites',
            'Run native release preflight',
            'Verify preflight and reserve the next unoccupied v0.1.x version',
            'Start or recover the reserved Cloud build',
            'Wait for every required Cloud action',
            'Verify signed artifact metadata and downloaded DMG bytes, then publish',
        ])
        for command in ('release.py prepare', 'release.py start',
                        'release.py wait --timeout 7200', 'release.py publish'):
            self.assertIn(command, release)

    def test_linux_orchestration_does_not_provision_rust(self):
        for name in ('release', 'build-preflight'):
            block = job_block(name)
            for token in ('rustup', 'cargo ', 'Run pinned Rust observe gates', 'rust/Cargo.toml'):
                with self.subTest(job=name, token=token):
                    self.assertNotIn(token, block)

    def test_rust_pin_matches_the_workspace_toolchain_when_present(self):
        toolchain = ROOT / 'rust' / 'rust-toolchain.toml'
        if not toolchain.exists():
            self.skipTest('Rust workspace has not landed at this source')
        source = toolchain.read_text()
        self.assertIn('channel = "1.100.1"', source)
        self.assertIn('targets = ["aarch64-apple-darwin"]', source)


if __name__ == '__main__':
    unittest.main()
