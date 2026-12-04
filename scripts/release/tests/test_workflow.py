"""The release workflow separates reservation, native build and publication."""
from pathlib import Path
import re
import unittest


ROOT = Path(__file__).resolve().parents[3]
WORKFLOW = ROOT / '.github' / 'workflows' / 'release.yml'
SOURCE = WORKFLOW.read_text()
CI_WORKFLOW = ROOT / '.github' / 'workflows' / 'ci.yml'
CI_SOURCE = CI_WORKFLOW.read_text()


def input_block(name):
    match = re.search(rf'(?m)^      {re.escape(name)}:\n((?:        .*\n)+)', SOURCE)
    if match is None:
        raise AssertionError(f'missing workflow input {name}')
    return match.group(1)


def job_block(name, source=SOURCE):
    match = re.search(rf'(?m)^  {re.escape(name)}:\n', source)
    if match is None:
        raise AssertionError(f'missing workflow job {name}')
    following = re.search(r'(?m)^  \S', source[match.end():])
    end = match.end() + following.start() if following else len(source)
    return source[match.start():end]


def step_names(block):
    return re.findall(r'(?m)^      - name: (.+)$', block)


class ReleaseWorkflowTests(unittest.TestCase):
    def test_manual_dispatch_only_with_release_inputs(self):
        self.assertIn('workflow_dispatch:', SOURCE)
        self.assertNotRegex(SOURCE, r'(?m)^  (push|pull_request|pull_request_target|schedule):')
        inputs = SOURCE.split('  workflow_dispatch:', 1)[1].split('\npermissions:', 1)[0]
        self.assertEqual(set(re.findall(r'(?m)^      ([a-z_]+):\n', inputs)),
                         {'resume_tag', 'retry_failed_build', 'dry_run'})
        self.assertIn('type: boolean', input_block('dry_run'))
        self.assertIn('default: false', input_block('dry_run'))
        self.assertIn('type: boolean', input_block('retry_failed_build'))
        for removed in ('preflight_only', 'expected_source_sha', 'preflight_check_id',
                        'recover_preflight_build_id', 'recover_build_id',
                        'XCODE_CLOUD'):
            self.assertNotIn(removed, SOURCE)

    def test_all_jobs_require_canonical_owner_repository_and_main(self):
        for name in ('reserve', 'build', 'publish'):
            block = job_block(name)
            for token in ("github.repository == 'bigtomcat6/muxhaven'",
                          "github.actor == 'bigtomcat6'",
                          "github.triggering_actor == 'bigtomcat6'",
                          "github.ref == 'refs/heads/main'"):
                with self.subTest(job=name, token=token):
                    self.assertIn(token, block)
        self.assertIn('group: muxhaven-dmg-release', SOURCE)
        self.assertIn('cancel-in-progress: false', SOURCE)

    def test_jobs_are_separate_and_only_build_uses_the_release_environment(self):
        self.assertEqual(step_names(job_block('reserve'))[0], 'Check out the exact dispatch source')
        self.assertEqual(step_names(job_block('publish'))[-1], 'Publish the exact hosted build artifact')
        self.assertIn('environment: release', job_block('build'))
        self.assertEqual(SOURCE.count('environment: release'), 1)
        self.assertIn('runs-on: xcode-27', job_block('build'))
        self.assertIn('runs-on: ubuntu-latest', job_block('reserve'))
        self.assertIn('runs-on: ubuntu-latest', job_block('publish'))
        self.assertIn('needs: reserve', job_block('build'))
        self.assertIn('needs: [reserve, build]', job_block('publish'))

    def test_job_scoped_permissions_are_least_privilege(self):
        self.assertIn('permissions:\n  contents: read', SOURCE)
        reserve = job_block('reserve')
        build = job_block('build')
        publish = job_block('publish')
        self.assertIn('      contents: write\n      actions: read', reserve)
        self.assertIn('      contents: read', build)
        self.assertNotIn('actions: write', SOURCE)
        self.assertIn('      contents: write\n      actions: read', publish)
        for block in (build,):
            self.assertNotIn('contents: write', block)

    def test_build_uses_exact_xcode_archive_and_signed_package(self):
        build = job_block('build')
        self.assertIn('/Applications/Xcode_27.2.app', build)
        self.assertIn('xcode-select -s "$xcode_path"', build)
        for token in ('-workspace MuxHavenRelease.xcworkspace',
                      '-scheme MuxHavenRelease',
                      '-configuration Release',
                      '-destination \'generic/platform=macOS\'',
                      '-onlyUsePackageVersionsFromResolvedFile',
                      'CODE_SIGNING_ALLOWED=NO',
                      'MACOSX_DEPLOYMENT_TARGET=26.0'):
            self.assertIn(token, build)
        self.assertIn('scripts/release/prepare-build.sh', build)
        self.assertIn('scripts/release/package-dmg.sh', build)
        self.assertNotIn('release.py resolve', build)
        self.assertNotIn('steps.identity', build)
        self.assertIn('needs.reserve.outputs.source_sha', build)
        self.assertIn('needs.reserve.outputs.build_number', build)
        self.assertIn('git rev-parse HEAD', build)
        self.assertIn("MUXHAVEN_SOURCE_SHA: ${{ inputs.dry_run == true && github.sha || needs.reserve.outputs.source_sha }}",
                      build)

    def test_five_environment_secrets_only_enter_the_packaging_step(self):
        build = job_block('build')
        secret_names = ('DEVELOPER_ID_P12_BASE64', 'DEVELOPER_ID_P12_PASSWORD',
                        'ASC_ISSUER_ID', 'ASC_KEY_ID', 'ASC_PRIVATE_KEY')
        self.assertEqual({match for match in re.findall(r'secrets\.([A-Z0-9_]+)', build)},
                         set(secret_names))
        packaging = build.split('      - name: Sign, notarize and package the DMG', 1)[1]
        packaging = packaging.split('      - name:', 1)[0]
        for name in secret_names:
            self.assertIn(name + ': ${{ secrets.' + name + ' }}', packaging)
        before = build.split('      - name: Sign, notarize and package the DMG', 1)[0]
        for name in secret_names:
            self.assertNotIn(name, before)
        self.assertIn('      contents: read', build)
        self.assertNotIn('contents: write', build)
        self.assertNotIn('GITHUB_TOKEN', build)
        self.assertNotIn('RELEASE_GITHUB_TOKEN', SOURCE)
        self.assertNotIn('ASC_PRIVATE_KEY_BASE64', SOURCE)
        self.assertNotIn('set -x', build)

    def test_real_and_dry_run_artifacts_have_exact_distinct_names(self):
        build = job_block('build')
        self.assertIn('name: muxhaven-release-${{ needs.reserve.outputs.tag }}-attempt-${{ github.run_attempt }}',
                      build)
        self.assertIn('name: muxhaven-preview-0.1.21', build)
        self.assertEqual(build.count('actions/upload-artifact@'), 2)
        self.assertIn('if: inputs.dry_run != true', build)
        self.assertIn('if: inputs.dry_run == true', build)
        self.assertIn('path: ${{ runner.temp }}/muxhaven-release-assets/', build)
        self.assertIn('MuxHaven-0.1.21-macOS-arm64.dmg', build)
        self.assertIn("inputs.dry_run == true && 'v0.1.21' || needs.reserve.outputs.tag", build)
        self.assertIn("inputs.dry_run == true && '60' || needs.reserve.outputs.build_number", build)
        publish = job_block('publish')
        self.assertIn("inputs.dry_run != true", publish)

    def test_reserve_and_publish_call_the_release_cli_without_cloud(self):
        reserve = job_block('reserve')
        publish = job_block('publish')
        self.assertIn('scripts/release/release.py prepare', reserve)
        self.assertIn('--github-output "$GITHUB_OUTPUT"', reserve)
        self.assertIn('--resume-tag "$RESUME_TAG"', reserve)
        self.assertIn('--dry-run', reserve)
        self.assertNotIn('release.py resolve', SOURCE)
        self.assertIn('scripts/release/release.py publish', publish)
        self.assertIn('--retry-failed-build', publish)
        for token in ('cloud-upload', 'preflight.py', 'ci_post_', 'Xcode Cloud',
                      'gh release', 'git tag', 'git push'):
            with self.subTest(token=token):
                self.assertNotIn(token, SOURCE)

    def test_every_action_is_pinned_and_no_privileged_pull_request_trigger_exists(self):
        uses = re.findall(r'uses: ([^@\s]+)@([^\s]+)', SOURCE)
        self.assertTrue(uses)
        for action, revision in uses:
            with self.subTest(action=action):
                self.assertRegex(revision, r'^[0-9a-f]{40}$')
        self.assertNotIn('pull_request_target', SOURCE)


class CiWorkflowTests(unittest.TestCase):
    """Static regression for the macOS CI job: exact Xcode 27.2 pin on the
    verified GitHub-hosted runner, full serial Swift suite, untouched Linux job."""

    def test_macos_job_runs_on_verified_hosted_xcode_27_image(self):
        macos = job_block('macos', CI_SOURCE)
        self.assertIn('runs-on: xcode-27', macos)
        self.assertNotIn('macos-26', CI_SOURCE)
        self.assertNotIn('macos-15', CI_SOURCE)
        self.assertNotRegex(CI_SOURCE, r'(?m)^\s+runs-on:.*self-hosted')
        self.assertNotIn('runs-on: windows', CI_SOURCE)
        self.assertNotIn('secrets.', CI_SOURCE)

    def test_ci_and_release_share_the_exact_xcode_27_2_pin(self):
        for source, name in ((CI_SOURCE, 'ci'), (SOURCE, 'release')):
            with self.subTest(workflow=name):
                self.assertIn('xcode_path=/Applications/Xcode_27.2.app', source)
                self.assertIn('xcode-select -s "$xcode_path"', source)
                self.assertIn("expected=$'Xcode 27.2\\nBuild version 27B52'", source)
                self.assertIn('swift --version', source)
                self.assertEqual(source.count('/Applications/Xcode_27.2.app'), 1)
        self.assertEqual(
            CI_SOURCE.count('/Applications/Xcode_27.2.app'),
            SOURCE.count('/Applications/Xcode_27.2.app'),
        )

    def test_ci_keeps_full_serial_swift_and_linux_suites(self):
        macos = job_block('macos', CI_SOURCE)
        self.assertIn('run: swift build', macos)
        self.assertIn(
            'python3 -B scripts/ci/swift_test_stall_diagnostics.py -- swift test --no-parallel',
            macos,
        )
        linux = job_block('linux', CI_SOURCE)
        self.assertIn('runs-on: ubuntu-latest', linux)
        for token in (
            'python3 -B -m unittest discover -s scripts/release/tests -v',
            "python3 -B -m unittest discover -s release -p 'test_*.py' -v",
            'python3 -B -m unittest discover -s scripts/opencode-bridge/tests -v',
            'python3 -B -m unittest discover -s scripts/harness-capture/tests -v',
            'node --test scripts/opencode-bridge/bridge.test.mjs',
        ):
            self.assertIn(token, linux)

    def test_ci_keeps_read_only_untrusted_pull_request_policy(self):
        self.assertIn('  pull_request:', CI_SOURCE)
        self.assertNotRegex(CI_SOURCE, r'(?m)^  pull_request_target:')
        self.assertIn('permissions:\n  contents: read', CI_SOURCE)
        self.assertNotIn('secrets.', CI_SOURCE)


if __name__ == '__main__':
    unittest.main()
