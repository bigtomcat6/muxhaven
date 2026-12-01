"""Behavioral release policy and API boundary tests; no credentials required."""
import copy
import hashlib
import importlib.util
import io
import json
from pathlib import Path
import sys
import tempfile
import unittest
import zipfile
from unittest import mock

SCRIPT = Path(__file__).resolve().parents[1] / 'release.py'
if SCRIPT.exists():
    sys.path.insert(0, str(SCRIPT.parent))
    spec = importlib.util.spec_from_file_location('release', SCRIPT)
    r = importlib.util.module_from_spec(spec)
    sys.modules['release'] = r
    spec.loader.exec_module(r)
else:
    r = None

SHA = 'a' * 40
OTHER_SHA = 'b' * 40
RUN = 12345
ATTEMPT = 1
TAG = 'v0.1.21'
VERSION = '0.1.21'
BUILD = 60
NOTARY = '33333333-3333-4333-8333-333333333333'


def dispatch_env(**changes):
    values = {
        'GITHUB_REPOSITORY': 'bigtomcat6/muxhaven',
        'GITHUB_EVENT_NAME': 'workflow_dispatch',
        'GITHUB_REF': 'refs/heads/main',
        'GITHUB_ACTOR': 'bigtomcat6',
        'GITHUB_TRIGGERING_ACTOR': 'bigtomcat6',
        'GITHUB_SHA': SHA,
        'GITHUB_RUN_ID': str(RUN),
        'GITHUB_RUN_ATTEMPT': str(ATTEMPT),
    }
    values.update(changes)
    return values


def ci_run(**changes):
    run = {
        'id': 99,
        'workflow_id': 7,
        'path': '.github/workflows/ci.yml',
        'event': 'push',
        'head_branch': 'main',
        'head_sha': SHA,
        'status': 'completed',
        'conclusion': 'success',
        'run_attempt': 1,
        'repository': {'id': 1478755517, 'full_name': 'bigtomcat6/muxhaven'},
        'head_repository': {'id': 1478755517, 'full_name': 'bigtomcat6/muxhaven'},
    }
    run.update(changes)
    return run


def ci_jobs():
    return [
        {'name': 'Linux portable', 'status': 'completed', 'conclusion': 'success',
         'head_sha': SHA, 'run_id': 99, 'run_attempt': 1},
        {'name': 'macOS Swift', 'status': 'completed', 'conclusion': 'success',
         'head_sha': SHA, 'run_id': 99, 'run_attempt': 1},
    ]


class FakeGitHub:
    def __init__(self, releases=None, tag_sha=None, ci=False):
        self.releases = copy.deepcopy(releases or [])
        self.tag_sha = tag_sha
        self.tag_shas = {}
        self.calls = []
        self.assets = []
        self.artifact_blobs = {}
        self.artifacts = []
        self.page_calls = []
        self.workflow = {'id': 7, 'path': '.github/workflows/ci.yml', 'name': 'CI', 'state': 'active'}
        self.ci_run = ci_run()
        self.ci_jobs = ci_jobs()
        self.jobs = {1: self.ci_jobs}

    def pages(self, path):
        self.page_calls.append(path)
        if path == '/repos/bigtomcat6/muxhaven/releases?per_page=100':
            return iter(copy.deepcopy(self.releases))
        if path.endswith('/assets?per_page=100'):
            return iter(copy.deepcopy(self.assets))
        if '/actions/runs/' in path and path.endswith('/artifacts?per_page=100'):
            run_id = int(path.split('/actions/runs/')[1].split('/')[0])
            return iter(copy.deepcopy([a for a in self.artifacts if a['workflow_run']['id'] == run_id]))
        if '/actions/runs/' in path and '/attempts/' in path and path.endswith('/jobs?per_page=100'):
            attempt = int(path.split('/attempts/')[1].split('/')[0])
            return iter(copy.deepcopy(self.jobs.get(attempt, [])))
        if '/actions/workflows/' in path and path.endswith('/runs?branch=main&event=push&head_sha='
                                                          + SHA + '&per_page=100'):
            return iter([copy.deepcopy(self.ci_run)])
        raise AssertionError(path)

    def send(self, method, path, body=None):
        self.calls.append((method, path, copy.deepcopy(body)))
        if path == '/repos/bigtomcat6/muxhaven/actions/workflows/ci.yml' and method == 'GET':
            return copy.deepcopy(self.workflow)
        if '/git/ref/tags/' in path and method == 'GET':
            name = path.rsplit('/', 1)[1]
            sha = self.tag_shas.get(name, self.tag_sha)
            if not sha:
                raise r.APIError('GitHub', method, 404)
            return {'object': {'type': 'commit', 'sha': sha}}
        if path.endswith('/git/refs') and method == 'POST':
            name = body['ref'].rsplit('/', 1)[1]
            self.tag_shas[name] = body['sha']
            self.tag_sha = body['sha']
            return {'object': {'type': 'commit', 'sha': self.tag_sha}}
        if '/releases/assets/' in path and method == 'DELETE':
            asset_id = int(path.rsplit('/', 1)[1])
            self.assets = [asset for asset in self.assets if asset['id'] != asset_id]
            return None
        if path.endswith('/releases') and method == 'POST':
            release = dict(body, id=max([item['id'] for item in self.releases] + [6]) + 1)
            self.releases.append(release)
            return copy.deepcopy(release)
        if '/releases/' in path:
            release_id = int(path.split('/releases/')[1].split('/')[0])
            release = next((x for x in self.releases if x['id'] == release_id), None)
            if release is None:
                raise r.APIError('GitHub', method, 404)
            if method == 'PATCH':
                release.update(body)
            return copy.deepcopy(release)
        raise AssertionError((method, path, body))

    def download_artifact(self, repository, artifact, sink):
        payload = self.artifact_blobs[artifact['id']]
        for start in range(0, len(payload), 1024):
            sink(payload[start:start + 1024])

    def download_asset(self, repository, asset, limit):
        return self.artifact_blobs[asset['id']]

    def digest_asset(self, repository, asset, size):
        payload = self.artifact_blobs[asset['id']]
        return len(payload), hashlib.sha256(payload).hexdigest()

    def upload_asset(self, repository, release_id, path, name, content_type):
        self.asserted_upload = (repository, release_id, name, content_type)
        payload = path.read_bytes()
        asset = {'id': 100 + len(self.assets), 'name': name, 'size': len(payload),
                 'digest': 'sha256:' + hashlib.sha256(payload).hexdigest(), 'state': 'uploaded'}
        self.assets.append(asset)
        self.artifact_blobs[asset['id']] = payload
        return copy.deepcopy(asset)


def make_manifest(payload, *, attempt=1, **changes):
    name = f'MuxHaven-{VERSION}-macOS-arm64.dmg'
    manifest = {
        'schema': 1, 'repository': 'bigtomcat6/muxhaven', 'version': VERSION, 'tag': TAG,
        'commit': SHA, 'build': str(BUILD), 'run_id': RUN, 'run_attempt': attempt,
        'ref': 'refs/heads/main', 'team_id': r.TEAM, 'min_macos': '26.0',
        'architecture': 'arm64', 'notary_app_id': NOTARY, 'notary_dmg_id': NOTARY,
        'dmg': {'name': name, 'size': len(payload),
                'sha256': hashlib.sha256(payload).hexdigest()},
    }
    manifest.update(changes)
    return manifest


def artifact_zip(manifest, payload):
    name = manifest['dmg']['name']
    sums = manifest['dmg']['sha256'] + '  ' + name + '\n'
    buffer = io.BytesIO()
    with zipfile.ZipFile(buffer, 'w') as archive:
        archive.writestr(name, payload)
        archive.writestr('release-manifest.json', json.dumps(manifest, sort_keys=True) + '\n')
        archive.writestr('SHA256SUMS', sums)
    return buffer.getvalue()


def add_build_artifact(gh, attempt=1, manifest=None, payload=b'signed DMG fixture\n', metadata_sha=SHA):
    manifest = manifest or make_manifest(payload, attempt=attempt)
    payload_zip = artifact_zip(manifest, payload)
    artifact = {'id': 50 + attempt, 'name': r.artifact_name(TAG, attempt),
                'expired': False, 'size_in_bytes': len(payload_zip),
                'digest': 'sha256:' + hashlib.sha256(payload_zip).hexdigest(),
                'workflow_run': {'id': RUN, 'repository_id': r.REPOSITORY_ID,
                                 'head_sha': metadata_sha, 'head_branch': 'main',
                                 'head_repository_id': r.REPOSITORY_ID}}
    gh.artifacts.append(artifact)
    gh.artifact_blobs[artifact['id']] = payload_zip
    gh.jobs[attempt] = [{'name': r.RELEASE_BUILD_JOB_NAME, 'status': 'completed',
                         'conclusion': 'success', 'head_sha': metadata_sha,
                         'run_id': RUN, 'run_attempt': attempt}]
    return artifact, manifest


class ReleaseTests(unittest.TestCase):
    def setUp(self):
        self.assertIsNotNone(r, 'The release orchestrator has not been implemented')

    def reserve(self, gh=None, sha=SHA, run=RUN, attempt=ATTEMPT):
        gh = gh or FakeGitHub()
        return gh, r._reserve(gh, 'bigtomcat6/muxhaven', sha, run, attempt)

    def test_first_version_starts_after_the_archived_published_floor(self):
        self.assertEqual(r.next_tag([]), 'v0.1.21')

    def test_version_follows_the_higher_of_the_floor_and_a_published_release(self):
        for tag, expected in (('v0.1.17', 'v0.1.21'), ('v0.1.22', 'v0.1.23')):
            with self.subTest(tag=tag):
                releases = [{'tag_name': tag, 'draft': False, 'prerelease': False}]
                self.assertEqual(r.next_tag(releases), expected)

    def test_version_is_numeric_and_ignores_unpublished_or_other_series(self):
        releases = [{'tag_name': x, 'draft': False, 'prerelease': False}
                    for x in ('v0.1.9', 'v0.1.99', 'v0.1.12', 'v0.2.900', 'v1.1.999', 'v0.1.001')]
        releases += [{'tag_name': 'v0.1.100', 'draft': True, 'prerelease': False},
                     {'tag_name': 'v0.1.101', 'draft': False, 'prerelease': True}]
        self.assertEqual(r.next_tag(releases), 'v0.1.100')

    def test_version_refuses_every_noncanonical_series_or_tag(self):
        for tag in ('v0.2.0', 'v1.0.0', 'v0.1.01', 'v0.1.-1', '0.1.0', 'v0.1.0\n', 'v0.1.0-rc1'):
            with self.subTest(tag=tag), self.assertRaises(r.Failure):
                r.version_for_tag(tag)

    def test_build_number_matches_the_measured_archive_mapping(self):
        self.assertEqual(r.build_number('v0.1.20'), 59)
        self.assertEqual(r.build_number('v0.1.21'), 60)
        self.assertEqual(r.build_number('v0.1.30'), 69)
        for tag in ('v0.1.19', 'v0.2.0'):
            with self.subTest(tag=tag), self.assertRaises(r.Failure):
                r.build_number(tag)

    def test_canonical_dispatch_is_required(self):
        r.validate_dispatch_environment(dispatch_env())
        for key, value in (('GITHUB_REPOSITORY', 'fork/muxhaven'),
                           ('GITHUB_EVENT_NAME', 'push'),
                           ('GITHUB_REF', 'refs/heads/feature'),
                           ('GITHUB_ACTOR', 'someone'),
                           ('GITHUB_TRIGGERING_ACTOR', 'someone'),
                           ('GITHUB_SHA', 'main'), ('GITHUB_RUN_ID', '')):
            with self.subTest(key=key), self.assertRaises(r.Failure):
                r.validate_dispatch_environment(dispatch_env(**{key: value}))

    def test_ci_gate_requires_one_exact_main_push_with_both_jobs(self):
        gh = FakeGitHub(ci=True)
        self.assertEqual(r.verify_ci(gh, 'bigtomcat6/muxhaven', SHA)['id'], 99)
        mutations = [
            ('event', 'pull_request'), ('head_branch', 'feature'),
            ('head_sha', OTHER_SHA), ('status', 'in_progress'), ('conclusion', 'failure'),
            ('path', '.github/workflows/other.yml'), ('workflow_id', 8),
            ('repository', {'id': 1, 'full_name': 'fork/muxhaven'}),
            ('head_repository', {'id': 1, 'full_name': 'fork/muxhaven'}),
        ]
        for key, value in mutations:
            with self.subTest(key=key):
                gh = FakeGitHub(ci=True)
                gh.ci_run[key] = value
                with self.assertRaises(r.Failure):
                    r.verify_ci(gh, 'bigtomcat6/muxhaven', SHA)
        for job_mutation in ('skipped', 'failed', 'other_sha', 'wrong_attempt', 'duplicate'):
            with self.subTest(job=job_mutation):
                gh = FakeGitHub(ci=True)
                if job_mutation == 'skipped':
                    gh.ci_jobs[0]['conclusion'] = 'skipped'
                if job_mutation == 'failed':
                    gh.ci_jobs[1]['conclusion'] = 'failure'
                if job_mutation == 'other_sha':
                    gh.ci_jobs[0]['head_sha'] = OTHER_SHA
                if job_mutation == 'wrong_attempt':
                    gh.ci_jobs[1]['run_attempt'] = 2
                if job_mutation == 'duplicate':
                    gh.ci_jobs[1]['name'] = 'Linux portable'
                with self.assertRaises(r.Failure):
                    r.verify_ci(gh, 'bigtomcat6/muxhaven', SHA)

    def test_ci_gate_accepts_a_successful_later_attempt_without_merging_attempts(self):
        gh = FakeGitHub(ci=True)
        gh.ci_run['run_attempt'] = 2
        for job in gh.ci_jobs:
            job['run_attempt'] = 2
        gh.jobs[2] = gh.ci_jobs
        self.assertEqual(r.verify_ci(gh, 'bigtomcat6/muxhaven', SHA)['id'], 99)
        self.assertTrue(any('/actions/runs/99/attempts/2/jobs' in path for path in gh.page_calls))
        gh.ci_jobs[0]['run_attempt'] = 1
        with self.assertRaises(r.Failure):
            r.verify_ci(gh, 'bigtomcat6/muxhaven', SHA)

    def test_ci_gate_requires_the_resolved_workflow_and_exactly_one_run(self):
        for mutation in ('missing', 'duplicate', 'inactive'):
            with self.subTest(mutation=mutation):
                gh = FakeGitHub(ci=True)
                if mutation == 'inactive':
                    gh.workflow['state'] = 'disabled_manually'
                if mutation == 'missing':
                    gh.workflow['path'] = '.github/workflows/other.yml'
                if mutation == 'duplicate':
                    run = copy.deepcopy(gh.ci_run)
                    run['id'] = 100
                    gh.pages = lambda path, original=gh.pages: (
                        iter([gh.ci_run, run]) if '/runs?branch=main' in path else original(path))
                with self.assertRaises(r.Failure):
                    r.verify_ci(gh, 'bigtomcat6/muxhaven', SHA)

    def test_dry_run_uses_the_preview_version_without_any_api_write(self):
        gh = mock.Mock()
        state = r.prepare(gh, dispatch_env(), dry_run=True)
        self.assertEqual((state['tag'], state['version'], state['build_number']),
                         ('v0.1.21', '0.1.21', 60))
        self.assertTrue(state['dry_run'])
        self.assertFalse(gh.send.called)
        self.assertFalse(gh.pages.called)

    def test_prepare_gates_github_sha_before_any_reservation_write(self):
        gh = FakeGitHub(ci=True)
        gh.ci_run['conclusion'] = 'failure'
        with self.assertRaises(r.Failure):
            r.prepare(gh, dispatch_env())
        self.assertFalse(any(call[0] != 'GET' for call in gh.calls))
        self.assertFalse(gh.releases)
        self.assertIsNone(gh.tag_sha)

    def test_explicit_resume_gates_the_original_pinned_source(self):
        gh, state = self.reserve()
        gh.ci = True
        gh.calls.clear()
        resumed = r.prepare(gh, dispatch_env(GITHUB_SHA=OTHER_SHA, GITHUB_RUN_ID=str(RUN + 1),
                                            GITHUB_RUN_ATTEMPT='2'),
                            resume_tag=TAG)
        self.assertEqual(resumed['source_sha'], SHA)
        self.assertEqual((resumed['run_id'], resumed['run_attempt']), (RUN + 1, 2))
        self.assertTrue(any('/actions/runs/99/attempts/1/jobs' in path for path in gh.page_calls))

    def test_dispatch_and_reservation_shas_are_not_conflated(self):
        reservation_sha, dispatch_sha = SHA, OTHER_SHA
        gh, state = self.reserve(sha=reservation_sha)
        add_build_artifact(gh, metadata_sha=dispatch_sha)
        r.publish(gh, state, 'bigtomcat6/muxhaven', RUN, 1,
                  dispatch_sha=dispatch_sha)
        self.assertFalse(gh.releases[0]['draft'])
        published = next(call[2] for call in reversed(gh.calls) if call[0] == 'PATCH')
        self.assertEqual(published['target_commitish'], reservation_sha)

        gh, state = self.reserve(sha=reservation_sha)
        add_build_artifact(gh, metadata_sha=reservation_sha)
        with self.assertRaises(r.Failure):
            r.publish(gh, state, 'bigtomcat6/muxhaven', RUN, 1,
                      dispatch_sha=dispatch_sha)
        self.assertTrue(gh.releases[0]['draft'])

    def test_prepare_creates_draft_and_tag_at_exact_sha(self):
        gh = FakeGitHub(ci=True)
        state = r.prepare(gh, dispatch_env())
        self.assertEqual((state['tag'], state['version'], state['source_sha']), (TAG, VERSION, SHA))
        self.assertEqual(gh.tag_sha, SHA)
        self.assertTrue(gh.releases[0]['draft'])
        self.assertEqual(gh.releases[0]['target_commitish'], SHA)
        self.assertEqual(state['build_number'], BUILD)

    def test_every_draft_patch_explicitly_preserves_release_identity(self):
        gh, state = self.reserve()
        gh.calls.clear()
        state['run_attempt'] = 2
        r.persist_reservation(gh, state)
        patches = [call for call in gh.calls if call[0] == 'PATCH']
        self.assertTrue(patches)
        for method, path, body in patches:
            self.assertEqual(body.get('tag_name'), TAG)
            self.assertEqual(body.get('target_commitish'), SHA)
            self.assertIs(body.get('draft'), True)
            self.assertIs(body.get('prerelease'), False)

    def test_owned_untagged_draft_is_never_replaced_with_a_duplicate_reservation(self):
        gh, state = self.reserve()
        gh.releases[0]['tag_name'] = 'untagged-5c5d937d8e13fe717611'
        writes_before = len([call for call in gh.calls if call[0] == 'POST'])
        with self.assertRaisesRegex(r.Failure, 'untagged'):
            r._reserve(gh, 'bigtomcat6/muxhaven', SHA, RUN, 1)
        self.assertEqual(len(gh.releases), 1)
        self.assertEqual(len([call for call in gh.calls if call[0] == 'POST']), writes_before)
        self.assertEqual(gh.tag_sha, state['source_sha'])

    def test_explicit_resume_repairs_owned_untagged_draft_without_moving_source(self):
        gh, original = self.reserve()
        gh.releases[0]['tag_name'] = 'untagged-5c5d937d8e13fe717611'
        writes_before = len([call for call in gh.calls if call[0] == 'POST'])
        resumed = r._reserve(gh, 'bigtomcat6/muxhaven', OTHER_SHA, RUN, 2,
                             resume_reserved=True, tag=TAG)
        self.assertEqual(resumed['source_sha'], original['source_sha'])
        self.assertEqual(gh.releases[0]['tag_name'], TAG)
        self.assertEqual(gh.releases[0]['target_commitish'], SHA)
        self.assertEqual(gh.tag_sha, SHA)
        self.assertEqual(len(gh.releases), 1)
        self.assertEqual(len([call for call in gh.calls if call[0] == 'POST']), writes_before)

    def test_explicit_prepare_repairs_an_owned_untagged_placeholder(self):
        gh, original = self.reserve()
        gh.releases[0]['tag_name'] = 'untagged-5c5d937d8e13fe717611'
        resumed = r.prepare(gh, dispatch_env(GITHUB_RUN_ID=str(RUN + 1),
                                            GITHUB_RUN_ATTEMPT='2'),
                            resume_tag=TAG)
        self.assertEqual(resumed['source_sha'], original['source_sha'])
        self.assertEqual(gh.releases[0]['tag_name'], TAG)
        self.assertEqual(gh.releases[0]['target_commitish'], SHA)
        self.assertEqual(gh.tag_shas[TAG], SHA)

    def test_source_change_requires_explicit_resume_and_never_changes_reserved_sha(self):
        gh, original = self.reserve()
        with self.assertRaises(r.Failure):
            r._reserve(gh, 'bigtomcat6/muxhaven', OTHER_SHA, RUN, 1)
        resumed = r._reserve(gh, 'bigtomcat6/muxhaven', OTHER_SHA, RUN, 2,
                             resume_reserved=True, tag=TAG)
        self.assertEqual(resumed['source_sha'], original['source_sha'])
        self.assertEqual(gh.tag_sha, SHA)
        self.assertEqual(gh.releases[0]['target_commitish'], SHA)

    def test_resume_refuses_foreign_marker_missing_marker_moved_tag_or_empty_tag(self):
        for mutation in ('repository', 'release_id', 'target', 'ref', 'no_marker', 'empty_tag'):
            with self.subTest(mutation=mutation):
                gh, state = self.reserve()
                state_id = state['release_id']
                gh.releases[0]['tag_name'] = 'untagged-5c5d937d8e13fe717611'
                changed = copy.deepcopy(state)
                if mutation == 'repository':
                    changed['repository'] = 'foreign/repo'
                    gh.releases[0]['body'] = r.reservation_body(changed)
                if mutation == 'release_id':
                    changed['release_id'] = 88
                    gh.releases[0]['body'] = r.reservation_body(changed)
                if mutation == 'target':
                    gh.releases[0]['target_commitish'] = OTHER_SHA
                if mutation == 'ref':
                    gh.tag_shas[TAG] = OTHER_SHA
                if mutation == 'no_marker':
                    gh.releases[0]['body'] = 'An unrelated draft'
                if mutation == 'empty_tag':
                    gh.releases[0]['tag_name'] = ''
                calls_before = len(gh.calls)
                with self.assertRaises(r.Failure):
                    r._reserve(gh, 'bigtomcat6/muxhaven', OTHER_SHA, RUN, 2,
                               resume_reserved=True, tag=TAG)
                self.assertFalse(any(call[0] != 'GET' for call in gh.calls[calls_before:]))
                self.assertEqual(len(gh.releases), 1)
                self.assertEqual(gh.releases[0]['id'], state_id)

    def test_resume_refuses_multiple_marked_drafts_for_the_same_version(self):
        gh, state = self.reserve()
        duplicate = copy.deepcopy(gh.releases[0])
        state['release_id'] = 8
        duplicate.update(id=8, tag_name='untagged-5c5d937d8e13fe717611',
                         body=r.reservation_body(state))
        gh.releases.append(duplicate)
        calls_before = len(gh.calls)
        with self.assertRaises(r.Failure):
            r._reserve(gh, 'bigtomcat6/muxhaven', OTHER_SHA, RUN, 2,
                       resume_reserved=True, tag=TAG)
        self.assertFalse(any(call[0] != 'GET' for call in gh.calls[calls_before:]))

    def test_explicit_resume_never_creates_a_new_reservation(self):
        gh = FakeGitHub()
        with self.assertRaises(r.Failure):
            r._reserve(gh, 'bigtomcat6/muxhaven', SHA, RUN, 1,
                       resume_reserved=True, tag=TAG)
        self.assertFalse(gh.releases)
        self.assertFalse(any(call[0] != 'GET' for call in gh.calls))
        self.assertIsNone(gh.tag_sha)

    def test_missing_run_identity_never_reserves_a_version(self):
        gh = FakeGitHub()
        for run, attempt in ((0, 1), (RUN, 0), (True, 1)):
            with self.subTest(run=run, attempt=attempt), self.assertRaises(r.Failure):
                r._reserve(gh, 'bigtomcat6/muxhaven', SHA, run, attempt)
        self.assertFalse(gh.calls)
        self.assertFalse(gh.releases)
        self.assertIsNone(gh.tag_sha)

    def test_prepare_reuses_same_run_without_creating_or_resetting_state(self):
        gh, state = self.reserve()
        state['run_attempt'] = 1
        r.persist_reservation(gh, state)
        writes = len([c for c in gh.calls if c[0] == 'POST'])
        resumed = r._reserve(gh, 'bigtomcat6/muxhaven', SHA, RUN, 2)
        self.assertEqual(resumed['run_attempt'], 2)
        self.assertEqual(writes, len([c for c in gh.calls if c[0] == 'POST']))

    def test_prepare_skips_an_occupied_conflicting_tag_without_moving_it(self):
        gh = FakeGitHub()
        gh.tag_shas[TAG] = OTHER_SHA
        state = r._reserve(gh, 'bigtomcat6/muxhaven', SHA, RUN, 1)
        self.assertEqual(state['tag'], 'v0.1.22')
        self.assertEqual(gh.tag_shas[TAG], OTHER_SHA)
        self.assertEqual(gh.tag_shas['v0.1.22'], SHA)
        self.assertEqual(len(gh.releases), 1)

    def test_prepare_skips_and_preserves_existing_foreign_or_unowned_drafts(self):
        for draft in ({'id': 7, 'draft': True, 'prerelease': False, 'tag_name': TAG,
                       'target_commitish': OTHER_SHA, 'body': ''},
                      {'id': 7, 'draft': True, 'prerelease': False, 'tag_name': TAG,
                       'target_commitish': SHA, 'body': 'An unrelated draft'}):
            with self.subTest(draft=draft['body']):
                gh = FakeGitHub([draft], SHA)
                state = r._reserve(gh, 'bigtomcat6/muxhaven', SHA, RUN, 1)
                self.assertEqual(state['tag'], 'v0.1.22')
                self.assertEqual(gh.releases[0], draft)
                self.assertEqual(len([item for item in gh.releases if item['id'] == 7]), 1)

    def test_same_sha_tag_without_draft_can_recover_interrupted_reservation(self):
        gh = FakeGitHub(tag_sha=SHA)
        self.assertEqual(r._reserve(gh, 'bigtomcat6/muxhaven', SHA, RUN, 1)['tag'], TAG)

    def test_reservation_recovers_release_creation_before_id_binding(self):
        gh, _ = self.reserve()
        creation = next(call[2] for call in gh.calls if call[0] == 'POST' and call[1].endswith('/releases'))
        gh.releases[0]['body'] = creation['body']
        self.assertEqual(r._reserve(gh, 'bigtomcat6/muxhaven', SHA, RUN, 1)['release_id'], 7)

    def test_reservation_skips_a_draft_from_another_workflow_run(self):
        gh, original = self.reserve()
        state = r._reserve(gh, 'bigtomcat6/muxhaven', SHA, RUN + 1, 1)
        self.assertEqual(state['tag'], 'v0.1.22')
        self.assertEqual(original['tag'], TAG)
        self.assertEqual(len(gh.releases), 2)

    def test_manifest_binds_hosted_source_run_ref_versions_and_bytes(self):
        state = {'repository': 'bigtomcat6/muxhaven', 'version': VERSION, 'tag': TAG,
                 'source_sha': SHA, 'build_number': BUILD}
        payload = b'signed DMG fixture'
        manifest = make_manifest(payload)
        sums = manifest['dmg']['sha256'] + '  ' + manifest['dmg']['name'] + '\n'
        r.validate_manifest(manifest, sums, state, run_id=RUN, current_attempt=1)
        for field, value in (('version', '0.2.0'), ('commit', OTHER_SHA),
                             ('build', '59'), ('run_id', RUN + 1), ('run_attempt', 2),
                             ('ref', 'refs/heads/feature'), ('team_id', 'WRONG'),
                             ('repository', 'fork/muxhaven'), ('min_macos', '14.0'),
                             ('architecture', 'x86_64'), ('notary_app_id', ''),
                             ('schema', True)):
            changed = copy.deepcopy(manifest)
            changed[field] = value
            with self.subTest(field=field), self.assertRaises(r.Failure):
                r.validate_manifest(changed, sums, state, run_id=RUN, current_attempt=1)

    def test_manifest_rejects_bad_checksum_wrong_name_and_unbounded_size(self):
        state = {'repository': 'bigtomcat6/muxhaven', 'version': VERSION, 'tag': TAG,
                 'source_sha': SHA, 'build_number': BUILD}
        manifest = make_manifest(b'payload')
        sums = manifest['dmg']['sha256'] + '  ' + manifest['dmg']['name'] + '\n'
        for field, value in (('sha256', 'z' * 64), ('name', '../evil.dmg'), ('size', 0),
                             ('size', True), ('size', 3 * 1024 ** 3)):
            changed = copy.deepcopy(manifest)
            changed['dmg'][field] = value
            with self.subTest(field=field, value=value), self.assertRaises(r.Failure):
                r.validate_manifest(changed, sums, state, run_id=RUN, current_attempt=1)
        with self.assertRaises(r.Failure):
            r.validate_manifest(manifest, sums + 'extra\n', state, run_id=RUN, current_attempt=1)

    def test_publish_downloads_by_id_uploads_exact_assets_and_verifies_bytes(self):
        gh, state = self.reserve()
        add_build_artifact(gh)
        r.publish(gh, state, 'bigtomcat6/muxhaven', RUN, 1, dispatch_sha=SHA)
        self.assertFalse(gh.releases[0]['draft'])
        published = next(call[2] for call in reversed(gh.calls) if call[0] == 'PATCH')
        self.assertEqual(published.get('tag_name'), TAG)
        self.assertEqual(published.get('target_commitish'), SHA)
        self.assertEqual({asset['name'] for asset in gh.assets},
                         {f'MuxHaven-{VERSION}-macOS-arm64.dmg', 'SHA256SUMS', 'release-manifest.json'})
        self.assertEqual(gh.asserted_upload[0], 'bigtomcat6/muxhaven')

    def test_publish_accepts_matching_partial_uploads_without_overwrite(self):
        gh, state = self.reserve()
        manifest = make_manifest(b'signed DMG fixture\n')
        add_build_artifact(gh, manifest=manifest)
        sums = manifest['dmg']['sha256'] + '  ' + manifest['dmg']['name'] + '\n'
        gh.assets = [{'id': 44, 'name': 'SHA256SUMS', 'size': len(sums),
                      'digest': 'sha256:' + hashlib.sha256(sums.encode()).hexdigest(),
                      'state': 'uploaded'}]
        gh.artifact_blobs[44] = sums.encode()
        r.publish(gh, state, 'bigtomcat6/muxhaven', RUN, 1, dispatch_sha=SHA)
        self.assertEqual(len(gh.assets), 3)

    def test_publish_refuses_altered_dmg_extra_assets_and_missing_evidence(self):
        for mutation in ('altered_dmg', 'extra', 'missing', 'duplicate', 'expired', 'wrong_attempt'):
            with self.subTest(mutation=mutation):
                gh, state = self.reserve()
                artifact, _ = add_build_artifact(gh)
                if mutation == 'altered_dmg':
                    gh.artifacts.clear()
                    manifest = make_manifest(b'different signed DMG fixture\n')
                    add_build_artifact(gh, manifest=manifest, payload=b'signed DMG fixture\n')
                if mutation == 'extra':
                    gh.assets = [{'id': 4, 'name': 'surprise.zip', 'size': 1,
                                  'digest': 'sha256:' + '0' * 64, 'state': 'uploaded'}]
                if mutation == 'missing':
                    gh.artifacts.clear()
                if mutation == 'duplicate':
                    gh.artifacts.append(copy.deepcopy(artifact))
                if mutation == 'expired':
                    artifact['expired'] = True
                if mutation == 'wrong_attempt':
                    artifact['workflow_run']['head_sha'] = OTHER_SHA
                with self.assertRaises(r.Failure):
                    r.publish(gh, state, 'bigtomcat6/muxhaven', RUN, 1, dispatch_sha=SHA)
                self.assertTrue(gh.releases[0]['draft'])

    def test_publish_fails_before_upload_when_a_higher_patch_is_published(self):
        gh, state = self.reserve()
        add_build_artifact(gh)
        gh.releases.append({'id': 20, 'draft': False, 'prerelease': False,
                            'tag_name': 'v0.1.22', 'target_commitish': SHA})
        with self.assertRaisesRegex(r.Failure, 'higher'):
            r.publish(gh, state, 'bigtomcat6/muxhaven', RUN, 1, dispatch_sha=SHA)
        self.assertTrue(gh.releases[0]['draft'])
        self.assertFalse(gh.assets)

    def test_publisher_only_rerun_uses_the_original_producing_attempt(self):
        for rerun_jobs in ([], [{'name': r.RELEASE_BUILD_JOB_NAME, 'status': 'completed',
                                 'conclusion': 'skipped', 'head_sha': SHA,
                                 'run_id': RUN, 'run_attempt': 2}],
                           [{'name': r.RELEASE_BUILD_JOB_NAME, 'status': 'completed',
                             'conclusion': 'success', 'head_sha': SHA,
                             'run_id': RUN, 'run_attempt': 1}]):
            with self.subTest(rerun_jobs=rerun_jobs):
                gh, state = self.reserve()
                add_build_artifact(gh, attempt=1)
                gh.jobs[2] = rerun_jobs
                r.publish(gh, state, 'bigtomcat6/muxhaven', RUN, 2, dispatch_sha=SHA)
                self.assertFalse(gh.releases[0]['draft'])

    def test_build_retry_uses_the_latest_successful_attempt_and_same_build_number(self):
        gh, state = self.reserve()
        add_build_artifact(gh, attempt=1)
        add_build_artifact(gh, attempt=2)
        r.publish(gh, state, 'bigtomcat6/muxhaven', RUN, 2, dispatch_sha=SHA)
        self.assertFalse(gh.releases[0]['draft'])

    def test_later_failed_build_attempt_blocks_publishing_the_older_artifact(self):
        gh, state = self.reserve()
        add_build_artifact(gh, attempt=1)
        gh.jobs[2] = [{'name': r.RELEASE_BUILD_JOB_NAME, 'status': 'completed',
                       'conclusion': 'failure', 'head_sha': SHA,
                       'run_id': RUN, 'run_attempt': 2}]
        with self.assertRaises(r.Failure):
            r.publish(gh, state, 'bigtomcat6/muxhaven', RUN, 2, dispatch_sha=SHA)
        self.assertTrue(gh.releases[0]['draft'])
        self.assertFalse(gh.assets)

    def test_publish_rejects_manifest_attempt_from_another_build(self):
        gh, state = self.reserve()
        artifact, _ = add_build_artifact(gh, attempt=1)
        artifact2, _ = add_build_artifact(gh, attempt=2)
        manifest = make_manifest(b'signed DMG fixture\n', attempt=1)
        payload_zip = artifact_zip(manifest, b'signed DMG fixture\n')
        artifact2.update(size_in_bytes=len(payload_zip),
                         digest='sha256:' + hashlib.sha256(payload_zip).hexdigest())
        gh.artifact_blobs[artifact2['id']] = payload_zip
        with self.assertRaises(r.Failure):
            r.publish(gh, state, 'bigtomcat6/muxhaven', RUN, 2, dispatch_sha=SHA)
        self.assertTrue(gh.releases[0]['draft'])

    def test_retry_cleanup_deletes_only_known_assets_on_a_verified_draft(self):
        for names in (['release-manifest.json'],
                      ['release-manifest.json', 'SHA256SUMS', f'MuxHaven-{VERSION}-macOS-arm64.dmg']):
            with self.subTest(names=names):
                gh, state = self.reserve()
                add_build_artifact(gh)
                gh.assets = [{'id': i + 1, 'name': name, 'size': 1,
                              'digest': 'sha256:' + '0' * 64, 'state': 'uploaded'}
                             for i, name in enumerate(names)]
                for asset in gh.assets:
                    gh.artifact_blobs[asset['id']] = b'x'
                r.publish(gh, state, 'bigtomcat6/muxhaven', RUN, 1, dispatch_sha=SHA, retry_failed=True)
                self.assertEqual(len(gh.assets), 3)

    def test_retry_cleanup_refuses_unknown_or_duplicate_assets_before_deleting(self):
        for assets in ([{'id': 1, 'name': 'SHA256SUMS'}, {'id': 2, 'name': 'unexpected.txt'}],
                       [{'id': 1, 'name': 'SHA256SUMS'}, {'id': 2, 'name': 'SHA256SUMS'}],
                       [{'id': 0, 'name': 'SHA256SUMS'}]):
            with self.subTest(assets=assets):
                gh, state = self.reserve()
                add_build_artifact(gh)
                gh.assets = assets
                with self.assertRaises(r.Failure):
                    r.publish(gh, state, 'bigtomcat6/muxhaven', RUN, 1, dispatch_sha=SHA, retry_failed=True)
                self.assertFalse(any(call[0] == 'DELETE' for call in gh.calls))
                self.assertTrue(gh.releases[0]['draft'])

    def test_reservation_body_never_contains_a_secret(self):
        gh, state = self.reserve()
        body = gh.releases[0]['body']
        for token in ('PRIVATE KEY', 'BEGIN', 'PASSWORD', 'GITHUB_TOKEN'):
            self.assertNotIn(token, body)


class FakeHTTPResponse:
    def __init__(self, status, headers, body):
        self.code, self.headers, self._body, self._offset = status, headers, body, 0

    def __enter__(self):
        return self

    def __exit__(self, *arguments):
        return False

    def read(self, size=-1):
        if size is None or size < 0:
            size = len(self._body) - self._offset
        value = self._body[self._offset:self._offset + size]
        self._offset += len(value)
        return value


class FakeHTTPOpener:
    def __init__(self, responses):
        self.responses = list(responses)
        self.requests = []

    def open(self, request, timeout=None):
        self.requests.append(request)
        return self.responses.pop(0)


def http_response(status, payload, headers=None):
    body = payload if isinstance(payload, bytes) else json.dumps(payload).encode()
    return FakeHTTPResponse(status, dict(headers or {}), body)


class HTTPTests(unittest.TestCase):
    def setUp(self):
        self.assertIsNotNone(r, 'The release orchestrator has not been implemented')

    def test_pagination_consumes_documented_github_collection_shapes(self):
        for key in ('workflow_runs', 'jobs', 'artifacts'):
            with self.subTest(key=key):
                api = r.JsonAPI('https://api.github.com', lambda: 'credential', 'GitHub')
                api.opener = FakeHTTPOpener([
                    http_response(200, {'total_count': 2, key: [{'id': 1}]}, {
                        'Link': '<https://api.github.com/repos/o/r/items?page=2>; rel="next"'}),
                    http_response(200, {'total_count': 2, key: [{'id': 2}]}),
                ])
                self.assertEqual(list(api.pages('/repos/o/r/items?per_page=100')),
                                 [{'id': 1}, {'id': 2}])
                self.assertEqual(api.opener.requests[0].get_header('Authorization'),
                                 'Bearer credential')
                self.assertEqual(len(api.opener.requests), 2)

    def test_pagination_rejects_foreign_ambiguous_or_cyclic_next_links(self):
        cases = [
            ('<https://evil.invalid/page>; rel="next"', ''),
            ('<https://api.github.com/repos/o/r/items>; rel="next"', ''),
            ('<https://api.github.com/repos/o/r/items?page=2>; rel="next", '
             '<https://api.github.com/repos/o/r/items?page=3>; rel="next"', ''),
        ]
        for link, _ in cases:
            with self.subTest(link=link):
                api = r.JsonAPI('https://api.github.com', lambda: 'credential', 'GitHub')
                api.opener = FakeHTTPOpener([
                    http_response(200, {'total_count': 1, 'jobs': []}, {'Link': link}),
                ])
                with self.assertRaises(r.Failure):
                    list(api.pages('/repos/o/r/items'))
                self.assertEqual(len(api.opener.requests), 1)

    def test_pagination_rejects_list_payload_without_a_unique_collection(self):
        api = r.JsonAPI('https://api.github.com', lambda: 'credential', 'GitHub')
        api.opener = FakeHTTPOpener([http_response(200, {'total_count': 0})])
        with self.assertRaises(r.Failure):
            list(api.pages('/repos/o/r/items'))

    def test_pagination_consumes_all_pages(self):
        api = r.JsonAPI('https://api.github.com', lambda: 'credential', 'GitHub')
        with mock.patch.object(api, 'page', side_effect=[
            ([{'id': 1}], '<https://api.github.com/repos/o/r/releases?page=2>; rel="next"'),
            ([{'id': 2}], '')]):
            self.assertEqual(list(api.pages('/repos/o/r/releases?per_page=100')), [{'id': 1}, {'id': 2}])

    def test_pagination_rejects_foreign_url_and_cycles(self):
        for link in ('<https://evil.invalid/page>; rel="next"',
                     '<https://api.github.com/repos/o/r/releases>; rel="next"'):
            api = r.JsonAPI('https://api.github.com', lambda: 'credential', 'GitHub')
            with mock.patch.object(api, 'page', return_value=([], link)), self.assertRaises(r.Failure):
                list(api.pages('/repos/o/r/releases'))

    def test_json_errors_never_echo_remote_body_or_token(self):
        api = r.JsonAPI('https://api.github.com', lambda: 'TOP_SECRET', 'GitHub')
        with mock.patch.object(api, '_exchange', return_value=(403, {}, b'TOP_SECRET server detail')):
            with self.assertRaises(r.Failure) as raised:
                api.send('GET', '/repos/o/r')
        self.assertNotIn('TOP_SECRET', str(raised.exception))
        self.assertNotIn('server detail', str(raised.exception))

    def test_post_network_failure_is_not_retried(self):
        api = r.JsonAPI('https://api.github.com', lambda: 'credential', 'GitHub')
        with mock.patch.object(api, '_exchange', side_effect=r.Failure('Network unavailable')) as exchange:
            with self.assertRaises(r.Failure):
                api.send('POST', '/repos/o/r/releases', {})
        self.assertEqual(exchange.call_count, 1)

    def test_successful_delete_accepts_empty_http_204_without_retry(self):
        api = r.JsonAPI('https://api.github.com', lambda: 'credential', 'GitHub')
        with mock.patch.object(api, '_exchange', return_value=(204, {}, b'')) as exchange:
            self.assertIsNone(api.send('DELETE', '/repos/owner/repo/releases/assets/1'))
        self.assertEqual(exchange.call_count, 1)

    def test_asset_redirect_drops_auth_and_rejects_non_github_hosts(self):
        api = r.JsonAPI('https://api.github.com', lambda: 'TOP_SECRET', 'GitHub')
        calls = []
        def exchange(url, method, headers, body, limit, sink=None):
            calls.append((url, headers))
            if len(calls) == 1:
                return 302, {'Location': 'https://release-assets.githubusercontent.com/file?signature=private'}, b''
            return 200, {}, b'DMG'
        with mock.patch.object(api, '_exchange', side_effect=exchange):
            self.assertEqual(api.download_asset('owner/repo', {'id': 1}, 10), b'DMG')
        self.assertIn('Authorization', calls[0][1])
        self.assertNotIn('Authorization', calls[1][1])
        with mock.patch.object(api, '_exchange',
                               return_value=(302, {'Location': 'https://evil.invalid/file'}, b'')):
            with self.assertRaises(r.Failure):
                api.download_asset('owner/repo', {'id': 1}, 10)
        with mock.patch.object(api, '_exchange', return_value=(
                302, {'Location': 'https://productionresultssa18.blob.core.windows.net/file'}, b'')):
            with self.assertRaises(r.Failure):
                api.download_asset('owner/repo', {'id': 1}, 10)

    def test_artifact_download_follows_signed_azure_blob_without_forwarding_auth(self):
        api = r.JsonAPI('https://api.github.com', lambda: 'TOP_SECRET', 'GitHub')
        azure = ('https://productionresultssa18.blob.core.windows.net/'
                 'artifact.zip?sv=fixture&sig=private')
        api.opener = FakeHTTPOpener([
            http_response(302, b'', {'Location': azure}),
            http_response(200, b'ZIP'),
        ])
        chunks = []
        api.download_artifact('owner/repo', {'id': 9}, chunks.append)
        self.assertEqual(b''.join(chunks), b'ZIP')
        self.assertEqual(api.opener.requests[0].get_header('Authorization'),
                         'Bearer TOP_SECRET')
        self.assertIsNone(api.opener.requests[1].get_header('Authorization'))

    def test_artifact_download_rejects_unexpected_or_release_asset_redirects(self):
        for location in ('https://evil.invalid/file?signature=SECRET',
                         'https://release-assets.githubusercontent.com/file',
                         'https://productionresultssa18.blob.core.windows.net.evil/file'):
            with self.subTest(location=location):
                api = r.JsonAPI('https://api.github.com', lambda: 'TOP_SECRET', 'GitHub')
                api.opener = FakeHTTPOpener([http_response(302, b'', {'Location': location})])
                with self.assertRaises(r.Failure) as raised:
                    api.download_artifact('owner/repo', {'id': 9}, lambda chunk: None)
                message = str(raised.exception)
                self.assertNotIn('SECRET', message)
                self.assertNotIn('sig=', message)
                self.assertEqual(len(api.opener.requests), 1)

    def test_artifact_download_rejects_digest_mismatch(self):
        api = r.JsonAPI('https://api.github.com', lambda: 'TOP_SECRET', 'GitHub')
        payload = b'tampered ZIP bytes'
        artifact = {'id': 9, 'size_in_bytes': len(payload),
                    'digest': 'sha256:' + '0' * 64}
        def download(repository, selected, sink):
            sink(payload)
        api.download_artifact = download
        with tempfile.TemporaryDirectory() as temporary:
            with self.assertRaises(r.Failure):
                r.fetch_artifact(api, 'owner/repo', artifact,
                                 Path(temporary) / 'artifact.zip')


if __name__ == '__main__':
    unittest.main()
