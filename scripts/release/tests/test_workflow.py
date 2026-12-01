"""The release workflow separates reservation, native build and publication."""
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
        self.assertIn('runs-on: macos-26', job_block('build'))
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
        self.assertIn('/Applications/Xcode_26.3.app', build)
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
        self.assertIn('scripts/release/release.py resolve', build)
        self.assertIn('MUXHAVEN_SOURCE_SHA: ${{ steps.identity.outputs.source_sha }}', build)
        self.assertIn('MUXHAVEN_BUILD_NUMBER: ${{ steps.identity.outputs.build_number }}', build)
        self.assertNotIn('needs.reserve.outputs', build)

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
        self.assertEqual(build.count('GITHUB_TOKEN'), 1)
        resolve = build.split('      - name: Resolve the pinned reservation identity', 1)[1]
        resolve = resolve.split('      - name:', 1)[0]
        self.assertIn('GITHUB_TOKEN: ${{ github.token }}', resolve)
        self.assertNotIn('GITHUB_TOKEN', build.split('      - name: Sign, notarize and package the DMG', 1)[1])
        self.assertNotIn('RELEASE_GITHUB_TOKEN', SOURCE)
        self.assertNotIn('ASC_PRIVATE_KEY_BASE64', SOURCE)
        self.assertNotIn('set -x', build)

    def test_real_and_dry_run_artifacts_have_exact_distinct_names(self):
        build = job_block('build')
        self.assertIn('name: muxhaven-release-${{ steps.identity.outputs.tag }}-attempt-${{ github.run_attempt }}',
                      build)
        self.assertIn('name: muxhaven-preview-${{ steps.identity.outputs.version }}', build)
        self.assertEqual(build.count('actions/upload-artifact@'), 2)
        self.assertIn('if: inputs.dry_run != true', build)
        self.assertIn('if: inputs.dry_run == true', build)
        self.assertIn('path: ${{ runner.temp }}/muxhaven-release-assets/', build)
        self.assertIn('MuxHaven-${{ steps.identity.outputs.version }}-macOS-arm64.dmg', build)
        publish = job_block('publish')
        self.assertIn("inputs.dry_run != true", publish)

    def test_reserve_and_publish_call_the_release_cli_without_cloud(self):
        reserve = job_block('reserve')
        publish = job_block('publish')
        self.assertIn('scripts/release/release.py prepare', reserve)
        self.assertIn('--github-output "$GITHUB_OUTPUT"', reserve)
        self.assertIn('--resume-tag "$RESUME_TAG"', reserve)
        self.assertIn('--dry-run', reserve)
        self.assertIn('scripts/release/release.py resolve', job_block('build'))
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


if __name__ == '__main__':
    unittest.main()
