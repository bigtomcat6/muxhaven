"""Behavioral release policy and API boundary tests; no credentials required."""
import copy
import hashlib
import importlib.util
import io
import json
from pathlib import Path
import tempfile
import sys
import unittest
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
WORKFLOW = '11111111-1111-4111-8111-111111111111'
BUILD = '22222222-2222-4222-8222-222222222222'
NOTARY = '33333333-3333-4333-8333-333333333333'


class FakeGitHub:
    def __init__(self, releases=None, tag_sha=None):
        self.releases = copy.deepcopy(releases or [])
        self.tag_sha = tag_sha
        self.calls = []
        self.assets = []

    def pages(self, path):
        if path.endswith('/releases?per_page=100'):
            return iter(copy.deepcopy(self.releases))
        if '/assets?' in path:
            return iter(copy.deepcopy(self.assets))
        raise AssertionError(path)

    def send(self, method, path, body=None):
        self.calls.append((method, path, copy.deepcopy(body)))
        if '/git/ref/tags/' in path and method == 'GET':
            if not self.tag_sha:
                raise r.APIError('GitHub', method, 404)
            return {'object': {'type': 'commit', 'sha': self.tag_sha}}
        if path.endswith('/git/refs') and method == 'POST':
            self.tag_sha = body['sha']
            return {'object': {'type': 'commit', 'sha': self.tag_sha}}
        if '/releases/assets/' in path and method == 'DELETE':
            asset_id = int(path.rsplit('/', 1)[1])
            self.assets = [asset for asset in self.assets if asset['id'] != asset_id]
            return None
        if path.endswith('/releases') and method == 'POST':
            release = dict(body, id=7)
            self.releases.append(release)
            return copy.deepcopy(release)
        if '/releases/' in path:
            release_id = int(path.split('/releases/')[1].split('/')[0])
            release = next(x for x in self.releases if x['id'] == release_id)
            if method == 'PATCH':
                release.update(body)
            return copy.deepcopy(release)
        raise AssertionError((method, path, body))


def workflow_payload():
    return {'data': {'id': WORKFLOW, 'type': 'ciWorkflows',
                     'attributes': {'isEnabled': True, 'clean': True,
                                    'branchStartCondition': None, 'tagStartCondition': None,
                                    'pullRequestStartCondition': None, 'scheduledStartCondition': None,
                                    'actions': [{'name': 'archive', 'actionType': 'ARCHIVE',
                                                 'isRequiredToPass': True, 'scheme': 'MuxHavenRelease',
                                                 'platform': 'MACOS', 'destination': 'ANY_MAC'}]},
                     'relationships': {'xcodeVersion': {'data': {'type': 'ciXcodeVersions', 'id': 'xcode26'}}}},
            'included': [{'id': 'xcode26', 'type': 'ciXcodeVersions',
                          'attributes': {'name': 'Xcode 26.3', 'version': '26.3'}}]}


def build_payload(status='SUCCEEDED', sha=SHA, progress='COMPLETE'):
    return {'id': BUILD, 'type': 'ciBuildRuns',
            'attributes': {'sourceCommit': {'commitSha': sha}, 'executionProgress': progress,
                           'completionStatus': status, 'number': 1},
            'relationships': {'workflow': {'data': {'type': 'ciWorkflows', 'id': WORKFLOW}},
                              'sourceBranchOrTag': {'data': {'type': 'scmGitReferences', 'id': 'git-tag'}}}}


def action_payload(status='SUCCEEDED', action_type='ARCHIVE'):
    return {'id': 'action', 'type': 'ciBuildActions', 'attributes': {
        'actionType': action_type, 'isRequiredToPass': True,
        'executionProgress': 'COMPLETE', 'completionStatus': status}}


class FakeASC:
    def __init__(self):
        self.calls = []
        self.build = build_payload()
        self.actions = [action_payload()]
        self.workflow = workflow_payload()
        self.start_error = False
        self.before_post = lambda: None
        self.before_read = lambda: None
        self.build_reads = []

    def send(self, method, path, body=None):
        self.calls.append((method, path, copy.deepcopy(body)))
        if path.startswith('/v1/ciWorkflows/') and '?include=' in path:
            return copy.deepcopy(self.workflow)
        if path.endswith('/repository'):
            return {'data': {'id': 'repository'}}
        if path == '/v1/ciBuildRuns' and method == 'POST':
            self.before_post()
            if self.start_error:
                raise r.Failure('Ambiguous network failure')
            return {'data': copy.deepcopy(self.build)}
        if path in ('/v1/ciBuildRuns/' + BUILD, '/v1/ciBuildRuns/' + BUILD + '?include=workflow,sourceBranchOrTag'):
            self.before_read()
            if self.build_reads:
                return {'data': copy.deepcopy(self.build_reads.pop(0))}
            return {'data': copy.deepcopy(self.build)}
        raise AssertionError((method, path, body))

    def pages(self, path):
        if '/gitReferences?' in path:
            return iter([{'id': 'git-tag', 'attributes': {'canonicalName': 'refs/tags/v0.1.21', 'isDeleted': False}}])
        if path.endswith('/actions?limit=200'):
            return iter(copy.deepcopy(self.actions))
        raise AssertionError(path)


class FakeClock:
    def __init__(self):
        self.now = 0
        self.sleeps = []

    def clock(self):
        return self.now

    def sleep(self, seconds):
        self.sleeps.append(seconds)
        self.now += seconds

    def arguments(self):
        return {'settle_timeout': 20, 'settle_poll': 10, 'clock': self.clock, 'sleep': self.sleep}


class ReleaseTests(unittest.TestCase):
    def setUp(self):
        self.assertIsNotNone(r, 'The release orchestrator has not been implemented')

    def test_missing_cloud_tag_reports_only_bounded_reference_diagnostics(self):
        asc = FakeASC()
        refs = [
            {'id': 'previous', 'attributes': {'name': 'v0.1.9', 'canonicalName': 'refs/tags/v0.1.9', 'isDeleted': False}},
            {'id': 'private', 'attributes': {'name': 'PRIVATE_BRANCH_NAME', 'canonicalName': 'refs/heads/PRIVATE_BRANCH_NAME', 'isDeleted': False}},
        ]
        asc.pages = lambda path: iter(refs)
        with self.assertRaises(r.Failure) as caught:
            r.cloud_reference(asc, {'workflow_id': WORKFLOW, 'tag': 'v0.1.10', 'repository': 'owner/repo'})
        message = str(caught.exception)
        self.assertIn('references=2', message)
        self.assertIn('named=0, canonical=0, active=0, deleted=0, unknown_status=0', message)
        self.assertNotIn('PRIVATE_BRANCH_NAME', message)
        self.assertLess(len(message), 512)
        self.assertFalse(any(method != 'GET' for method, _, _ in asc.calls))

    def test_cloud_tag_diagnostics_distinguish_deleted_unknown_and_duplicate_refs(self):
        for statuses, active, deleted, unknown in [([True], 0, 1, 0), ([None], 0, 0, 1), ([False, False], 2, 0, 0)]:
            with self.subTest(statuses=statuses):
                asc = FakeASC()
                refs = [{'id': 'tag', 'attributes': {'name': 'v0.1.10', 'canonicalName': 'refs/tags/v0.1.10', 'isDeleted': status}} for status in statuses]
                asc.pages = lambda path: iter(refs)
                with self.assertRaises(r.Failure) as caught:
                    r.cloud_reference(asc, {'workflow_id': WORKFLOW, 'tag': 'v0.1.10', 'repository': 'owner/repo'})
                self.assertIn(f'named={len(refs)}, canonical={len(refs)}, active={active}, deleted={deleted}, unknown_status={unknown}', str(caught.exception))

    def test_cloud_reference_success_keeps_exact_active_canonical_tag_requirement(self):
        asc = FakeASC()
        self.assertEqual(r.cloud_reference(asc, {'workflow_id': WORKFLOW, 'tag': 'v0.1.21', 'repository': 'owner/repo'}), 'git-tag')

    def test_cloud_tag_diagnostics_compare_repository_identity_without_echoing_names(self):
        for owner, name, expected in [('OWNER', 'REPO', 'match'), ('PRIVATE_OWNER', 'PRIVATE_REPO', 'mismatch'), (None, None, 'unknown')]:
            with self.subTest(expected=expected):
                asc = FakeASC()
                original_send = asc.send
                def send(method, path, body=None):
                    result = original_send(method, path, body)
                    result['data']['attributes'] = {'ownerName': owner, 'repositoryName': name}
                    return result
                asc.send = send
                with self.assertRaises(r.Failure) as caught:
                    r.cloud_reference(asc, {'workflow_id': WORKFLOW, 'tag': 'v0.1.10', 'repository': 'owner/repo'})
                self.assertIn('identity=' + expected, str(caught.exception))
                self.assertNotIn('PRIVATE_OWNER', str(caught.exception))
                self.assertNotIn('PRIVATE_REPO', str(caught.exception))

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

    def test_prepare_creates_draft_and_tag_at_exact_sha(self):
        gh = FakeGitHub()
        state = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
        self.assertEqual((state['tag'], state['version'], state['source_sha']), ('v0.1.21', '0.1.21', SHA))
        self.assertEqual(gh.tag_sha, SHA)
        self.assertTrue(gh.releases[0]['draft'])
        self.assertEqual(gh.releases[0]['target_commitish'], SHA)

    def test_every_draft_patch_explicitly_preserves_release_identity(self):
        gh, asc = FakeGitHub(), FakeASC()
        state = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
        r.start(gh, asc, state)
        for method, path, body in gh.calls:
            if method == 'PATCH':
                with self.subTest(path=path, body=body):
                    self.assertEqual(body.get('tag_name'), 'v0.1.21')
                    self.assertEqual(body.get('target_commitish'), SHA)
                    self.assertIs(body.get('draft'), True)
                    self.assertIs(body.get('prerelease'), False)

    def test_owned_untagged_draft_is_never_replaced_with_a_duplicate_reservation(self):
        gh = FakeGitHub()
        state = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
        gh.releases[0]['tag_name'] = 'untagged-5c5d937d8e13fe717611'
        writes_before = len([call for call in gh.calls if call[0] == 'POST'])
        with self.assertRaisesRegex(r.Failure, 'untagged'):
            r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
        self.assertEqual(len(gh.releases), 1)
        self.assertEqual(len([call for call in gh.calls if call[0] == 'POST']), writes_before)
        self.assertEqual(gh.tag_sha, state['source_sha'])

    def test_explicit_resume_repairs_owned_untagged_draft_without_moving_source(self):
        gh = FakeGitHub()
        original = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
        gh.releases[0]['tag_name'] = 'untagged-5c5d937d8e13fe717611'
        writes_before = len([call for call in gh.calls if call[0] == 'POST'])
        resumed = r._reserve(gh, 'owner/repo', OTHER_SHA, WORKFLOW, resume_reserved=True)
        self.assertEqual(resumed, original)
        self.assertEqual(gh.releases[0]['tag_name'], 'v0.1.21')
        self.assertEqual(gh.releases[0]['target_commitish'], SHA)
        self.assertEqual(gh.tag_sha, SHA)
        self.assertEqual(len(gh.releases), 1)
        self.assertEqual(len([call for call in gh.calls if call[0] == 'POST']), writes_before)

    def test_source_change_requires_explicit_resume_and_never_changes_reserved_sha(self):
        gh = FakeGitHub()
        original = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
        with self.assertRaises(r.Failure):
            r._reserve(gh, 'owner/repo', OTHER_SHA, WORKFLOW)
        resumed = r._reserve(gh, 'owner/repo', OTHER_SHA, WORKFLOW, resume_reserved=True)
        self.assertEqual(resumed['source_sha'], original['source_sha'])
        self.assertEqual(gh.tag_sha, SHA)
        self.assertEqual(gh.releases[0]['target_commitish'], SHA)

    def test_resume_refuses_foreign_marker_missing_marker_moved_tag_or_empty_tag(self):
        for mutation in ('repository', 'workflow_id', 'release_id', 'target', 'ref', 'no_marker', 'empty_tag'):
            with self.subTest(mutation=mutation):
                gh = FakeGitHub()
                state = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
                state_id = state['release_id']
                gh.releases[0]['tag_name'] = 'untagged-5c5d937d8e13fe717611'
                if mutation in ('repository', 'workflow_id', 'release_id'):
                    state[mutation] = {'repository': 'foreign/repo', 'workflow_id': BUILD, 'release_id': 88}[mutation]
                    gh.releases[0]['body'] = r.reservation_body(state)
                if mutation == 'target': gh.releases[0]['target_commitish'] = OTHER_SHA
                if mutation == 'ref': gh.tag_sha = OTHER_SHA
                if mutation == 'no_marker': gh.releases[0]['body'] = 'An unrelated draft'
                if mutation == 'empty_tag': gh.releases[0]['tag_name'] = ''
                calls_before = len(gh.calls)
                with self.assertRaises(r.Failure):
                    r._reserve(gh, 'owner/repo', OTHER_SHA, WORKFLOW, resume_reserved=True)
                self.assertFalse(any(call[0] != 'GET' for call in gh.calls[calls_before:]))
                self.assertEqual(len(gh.releases), 1)
                self.assertEqual(gh.releases[0]['id'], state_id)

    def test_resume_refuses_multiple_marked_drafts_for_the_same_next_version(self):
        gh = FakeGitHub()
        state = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
        duplicate = copy.deepcopy(gh.releases[0])
        state['release_id'] = 8
        duplicate.update(id=8, tag_name='untagged-5c5d937d8e13fe717611', body=r.reservation_body(state))
        gh.releases.append(duplicate)
        calls_before = len(gh.calls)
        with self.assertRaises(r.Failure):
            r._reserve(gh, 'owner/repo', OTHER_SHA, WORKFLOW, resume_reserved=True)
        self.assertFalse(any(call[0] != 'GET' for call in gh.calls[calls_before:]))

    def test_explicit_resume_never_creates_a_new_reservation(self):
        gh = FakeGitHub()
        with self.assertRaises(r.Failure):
            r._reserve(gh, 'owner/repo', SHA, WORKFLOW, resume_reserved=True)
        self.assertFalse(gh.releases)
        self.assertFalse(any(call[0] != 'GET' for call in gh.calls))
        self.assertIsNone(gh.tag_sha)

    def test_missing_cloud_workflow_id_never_reserves_a_version(self):
        gh = FakeGitHub()
        with self.assertRaises(r.Failure):
            r._reserve(gh, 'owner/repo', SHA, '')
        self.assertFalse(gh.calls)
        self.assertFalse(gh.releases)
        self.assertIsNone(gh.tag_sha)

    def test_prepare_reuses_same_sha_without_creating_or_resetting_state(self):
        gh = FakeGitHub()
        state = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
        state['build_id'] = BUILD
        state['start_status'] = 'started'
        r.persist_reservation(gh, state)
        writes = len([c for c in gh.calls if c[0] == 'POST'])
        resumed = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
        self.assertEqual(resumed['build_id'], BUILD)
        self.assertEqual(writes, len([c for c in gh.calls if c[0] == 'POST']))

    def test_prepare_rejects_conflicting_tag_before_creating_release(self):
        gh = FakeGitHub(tag_sha=OTHER_SHA)
        with self.assertRaises(r.Failure):
            r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
        self.assertEqual(gh.releases, [])

    def test_prepare_rejects_existing_draft_from_other_source_or_unowned_draft(self):
        for draft in ({'id': 7, 'draft': True, 'prerelease': False, 'tag_name': 'v0.1.21',
                       'target_commitish': OTHER_SHA, 'body': ''},
                      {'id': 7, 'draft': True, 'prerelease': False, 'tag_name': 'v0.1.21',
                       'target_commitish': SHA, 'body': 'An unrelated draft'}):
            gh = FakeGitHub([draft], SHA)
            with self.assertRaises(r.Failure):
                r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
            self.assertFalse(any(c[0] != 'GET' for c in gh.calls))

    def test_same_sha_tag_without_draft_can_recover_interrupted_reservation(self):
        gh = FakeGitHub(tag_sha=SHA)
        self.assertEqual(r._reserve(gh, 'owner/repo', SHA, WORKFLOW)['tag'], 'v0.1.21')

    def test_reservation_recovers_release_creation_before_id_binding(self):
        gh = FakeGitHub()
        r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
        creation = next(call[2] for call in gh.calls if call[0] == 'POST' and call[1].endswith('/releases'))
        gh.releases[0]['body'] = creation['body']
        self.assertEqual(r._reserve(gh, 'owner/repo', SHA, WORKFLOW)['release_id'], 7)

    def test_start_records_intent_before_post_and_uses_source_relationship(self):
        gh, asc = FakeGitHub(), FakeASC()
        state = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
        status_at_post = []
        asc.before_post = lambda: status_at_post.append(r.parse_reservation(gh.releases[0])['start_status'])
        r.start(gh, asc, state)
        posted = next(c[2] for c in asc.calls if c[0] == 'POST')
        self.assertEqual(posted['data']['relationships']['sourceBranchOrTag']['data']['id'], 'git-tag')
        self.assertEqual(state['build_id'], BUILD)
        self.assertEqual(state['start_status'], 'started')
        self.assertEqual(status_at_post, ['starting'])

    def test_ambiguous_start_is_never_automatically_repeated(self):
        gh, asc = FakeGitHub(), FakeASC()
        state = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
        asc.start_error = True
        with self.assertRaises(r.Failure):
            r.start(gh, asc, state)
        resumed = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
        with self.assertRaises(r.Failure):
            r.start(gh, asc, resumed)
        self.assertEqual(len([c for c in asc.calls if c[0] == 'POST']), 1)

    def test_existing_build_is_not_started_again(self):
        gh, asc = FakeGitHub(), FakeASC()
        state = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
        r.start(gh, asc, state)
        r.start(gh, asc, state)
        self.assertEqual(len([c for c in asc.calls if c[0] == 'POST']), 1)

    def test_start_settles_provisional_cached_sha_after_build_id_is_durably_bound(self):
        gh, asc, clock = FakeGitHub(), FakeASC(), FakeClock()
        state = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
        asc.build = build_payload(status=None, sha=OTHER_SHA, progress='PENDING')
        asc.build_reads = [asc.build, build_payload(status=None, progress='RUNNING')]
        observed = []
        asc.before_read = lambda: observed.append(r.parse_reservation(gh.releases[0])['build_id'])
        r.start(gh, asc, state, **clock.arguments())
        self.assertEqual(observed, [BUILD, BUILD])
        self.assertEqual(clock.sleeps, [10])
        self.assertEqual(len([c for c in asc.calls if c[0] == 'POST']), 1)
        self.assertEqual((state['source_sha'], gh.tag_sha), (SHA, SHA))

    def test_start_metadata_timeout_keeps_bound_build_and_never_reposts_on_resume(self):
        gh, asc = FakeGitHub(), FakeASC()
        state = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
        asc.build = build_payload(status=None, sha=OTHER_SHA, progress='RUNNING')
        for _ in range(2):
            clock = FakeClock()
            with self.assertRaisesRegex(r.Failure, 'metadata'):
                r.start(gh, asc, state, **clock.arguments())
            self.assertEqual(clock.sleeps, [10, 10])
            state = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
            self.assertEqual((state['build_id'], state['start_status']), (BUILD, 'started'))
        self.assertEqual(len([c for c in asc.calls if c[0] == 'POST']), 1)

    def test_terminal_metadata_mismatch_fails_immediately_without_sleep(self):
        for status, progress in (('SUCCEEDED', 'COMPLETE'), ('FAILED', 'COMPLETE'), ('FAILED', 'RUNNING')):
            gh, asc, clock = FakeGitHub(), FakeASC(), FakeClock()
            state = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
            asc.build = build_payload(status=status, sha=OTHER_SHA, progress=progress)
            with self.subTest(status=status, progress=progress), self.assertRaises(r.Failure):
                r.start(gh, asc, state, **clock.arguments())
            self.assertFalse(clock.sleeps)
            self.assertEqual(len([c for c in asc.calls if c[0] == 'GET' and '/ciBuildRuns/' in c[1]]), 1)

    def test_wrong_cloud_identity_during_settling_fails_without_polling(self):
        for identity in ('workflow', 'sourceBranchOrTag', 'build_id'):
            gh, asc, clock = FakeGitHub(), FakeASC(), FakeClock()
            state = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
            observed = build_payload(status=None, sha=OTHER_SHA, progress='RUNNING')
            if identity == 'build_id':
                observed['id'] = NOTARY
            else:
                observed['relationships'][identity]['data']['id'] = 'wrong'
            asc.build_reads = [observed]
            with self.subTest(identity=identity), self.assertRaises(r.Failure):
                r.start(gh, asc, state, **clock.arguments())
            self.assertFalse(clock.sleeps)
            self.assertEqual(len([c for c in asc.calls if c[0] == 'GET' and '/ciBuildRuns/' in c[1]]), 1)

    def test_settling_never_accepts_a_moved_tag_or_changed_draft(self):
        for mutation in ('tag', 'draft'):
            gh, asc, clock = FakeGitHub(), FakeASC(), FakeClock()
            state = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
            def changed():
                if mutation == 'tag': gh.tag_sha = OTHER_SHA
                else: gh.releases[0]['draft'] = False
            asc.before_read = changed
            with self.subTest(mutation=mutation), self.assertRaises(r.Failure):
                r.start(gh, asc, state, **clock.arguments())
            self.assertFalse(clock.sleeps)

    def test_previously_bound_build_settles_sha_without_another_post(self):
        gh, asc, clock = FakeGitHub(), FakeASC(), FakeClock()
        state = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
        r.start(gh, asc, state)
        asc.build_reads = [build_payload(status=None, sha=OTHER_SHA, progress='RUNNING'), build_payload()]
        resumed = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
        r.start(gh, asc, resumed, **clock.arguments())
        self.assertEqual(clock.sleeps, [10])
        self.assertEqual(len([c for c in asc.calls if c[0] == 'POST']), 1)

    def test_explicit_recovery_durably_binds_then_settles_provisional_sha(self):
        gh, asc, clock = FakeGitHub(), FakeASC(), FakeClock()
        state = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
        asc.start_error = True
        with self.assertRaises(r.Failure):
            r.start(gh, asc, state)
        state = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
        asc.build_reads = [build_payload(status=None, sha=OTHER_SHA, progress='PENDING'), build_payload()]
        r.start(gh, asc, state, recover_build_id=BUILD, **clock.arguments())
        self.assertEqual(clock.sleeps, [10])
        self.assertEqual((r.parse_reservation(gh.releases[0])['build_id'], state['start_status']), (BUILD, 'started'))
        self.assertEqual(len([c for c in asc.calls if c[0] == 'POST']), 1)

    def test_missing_sha_must_settle_before_start_can_succeed(self):
        gh, asc, clock = FakeGitHub(), FakeASC(), FakeClock()
        state = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
        asc.build_reads = [build_payload(status=None, sha=None, progress='PENDING'), build_payload()]
        r.start(gh, asc, state, **clock.arguments())
        self.assertEqual(clock.sleeps, [10])

    def test_empty_provisional_sha_must_become_exact_before_start_succeeds(self):
        for progress in ('PENDING', 'RUNNING'):
            with self.subTest(progress=progress):
                gh, asc, clock = FakeGitHub(), FakeASC(), FakeClock()
                state = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
                asc.build_reads = [build_payload(status=None, sha='', progress=progress), build_payload()]
                r.start(gh, asc, state, **clock.arguments())
                self.assertEqual(clock.sleeps, [10])
                self.assertEqual((state['source_sha'], gh.tag_sha), (SHA, SHA))
                self.assertEqual(len([call for call in asc.calls if call[0] == 'POST']), 1)

    def test_empty_provisional_sha_timeout_preserves_build_and_prevents_duplicate_post(self):
        gh, asc = FakeGitHub(), FakeASC()
        state = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
        asc.build = build_payload(status=None, sha='', progress='RUNNING')
        for _ in range(2):
            clock = FakeClock()
            with self.assertRaisesRegex(r.Failure, 'metadata did not settle'):
                r.start(gh, asc, state, **clock.arguments())
            self.assertEqual(clock.sleeps, [10, 10])
            state = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
            self.assertEqual((state['build_id'], state['start_status']), (BUILD, 'started'))
        self.assertEqual(len([call for call in asc.calls if call[0] == 'POST']), 1)

    def test_terminal_empty_missing_and_wrong_sha_fail_without_metadata_polling(self):
        for sha in ('', None, OTHER_SHA):
            for status, progress in (('SUCCEEDED', 'COMPLETE'), ('FAILED', 'COMPLETE'), ('FAILED', 'RUNNING')):
                with self.subTest(sha=sha, status=status, progress=progress):
                    gh, asc, clock = FakeGitHub(), FakeASC(), FakeClock()
                    state = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
                    asc.build = build_payload(status=status, sha=sha, progress=progress)
                    with self.assertRaises(r.Failure):
                        r.start(gh, asc, state, **clock.arguments())
                    self.assertFalse(clock.sleeps)

    def test_nonempty_malformed_provisional_sha_is_never_granted_settling_time(self):
        for sha in (' ', 'not-a-sha', 'abc', 'A' * 40, 'f' * 41, 0, False, [], {}):
            with self.subTest(sha=sha):
                gh, asc, clock = FakeGitHub(), FakeASC(), FakeClock()
                state = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
                asc.build = build_payload(status=None, sha=sha, progress='RUNNING')
                with self.assertRaisesRegex(r.Failure, 'metadata SHA is invalid'):
                    r.start(gh, asc, state, **clock.arguments())
                self.assertFalse(clock.sleeps)

    def test_resumed_build_does_not_silently_replace_original_action_contract(self):
        gh, asc = FakeGitHub(), FakeASC()
        state = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
        r.start(gh, asc, state)
        added = copy.deepcopy(asc.workflow['data']['attributes']['actions'][0])
        added['actionType'] = 'TEST'
        asc.workflow['data']['attributes']['actions'].append(added)
        with self.assertRaises(r.Failure):
            r.start(gh, asc, state)

    def test_post_need_only_return_id_then_get_explicitly_includes_linkages(self):
        gh, asc = FakeGitHub(), FakeASC()
        state = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
        send = asc.send
        def response(method, path, body=None):
            payload = send(method, path, body)
            if method == 'POST':
                return {'data': {'id': BUILD}}
            if path.startswith('/v1/ciBuildRuns/'):
                self.assertTrue(path.endswith('?include=workflow,sourceBranchOrTag'))
            return payload
        asc.send = response
        r.start(gh, asc, state)
        r.wait(asc, state, timeout=1)
        self.assertTrue(state['cloud_succeeded'])

    def test_explicit_retry_starts_new_build_only_after_completed_failure(self):
        gh, asc = FakeGitHub(), FakeASC()
        state = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
        r.start(gh, asc, state)
        with self.assertRaises(r.Failure):
            r.start(gh, asc, state, retry_failed=True)
        asc.build['attributes']['completionStatus'] = 'FAILED'
        r.start(gh, asc, state, retry_failed=True)
        self.assertEqual(len([c for c in asc.calls if c[0] == 'POST']), 2)

    def test_explicit_failed_build_retry_removes_only_known_draft_assets(self):
        for names in (['release-manifest.json'],
                      ['release-manifest.json', 'SHA256SUMS', 'MuxHaven-0.1.21-macOS-arm64.dmg']):
            with self.subTest(names=names):
                gh, asc = FakeGitHub(), FakeASC()
                state = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
                r.start(gh, asc, state)
                gh.assets = [{'id': i + 1, 'name': name} for i, name in enumerate(names)]
                asc.build['attributes']['completionStatus'] = 'FAILED'
                r.start(gh, asc, state, retry_failed=True)
                self.assertEqual(gh.assets, [])
                self.assertEqual(len([c for c in gh.calls if c[0] == 'DELETE']), len(names))
                self.assertTrue(gh.releases[0]['draft'])
                self.assertEqual(gh.tag_sha, SHA)

    def test_failed_build_assets_are_preserved_without_explicit_retry(self):
        gh, asc = FakeGitHub(), FakeASC()
        state = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
        r.start(gh, asc, state)
        gh.assets = [{'id': 1, 'name': 'release-manifest.json'}]
        asc.build['attributes']['completionStatus'] = 'FAILED'
        r.start(gh, asc, state)
        self.assertEqual(gh.assets, [{'id': 1, 'name': 'release-manifest.json'}])
        self.assertFalse(any(c[0] == 'DELETE' for c in gh.calls))

    def test_explicit_retry_requires_an_existing_build(self):
        gh, asc = FakeGitHub(), FakeASC()
        state = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
        with self.assertRaises(r.Failure):
            r.start(gh, asc, state, retry_failed=True)
        self.assertFalse(any(c[0] in ('POST', 'DELETE') for c in asc.calls))

    def test_retry_rejects_unknown_duplicate_or_invalid_assets_before_deleting_any(self):
        for assets in ([{'id': 1, 'name': 'SHA256SUMS'}, {'id': 2, 'name': 'unexpected.txt'}],
                       [{'id': 1, 'name': 'SHA256SUMS'}, {'id': 2, 'name': 'SHA256SUMS'}],
                       [{'id': 0, 'name': 'SHA256SUMS'}]):
            with self.subTest(assets=assets):
                gh, asc = FakeGitHub(), FakeASC()
                state = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
                r.start(gh, asc, state)
                gh.assets = assets
                asc.build['attributes']['completionStatus'] = 'FAILED'
                with self.assertRaises(r.Failure):
                    r.start(gh, asc, state, retry_failed=True)
                self.assertFalse(any(c[0] == 'DELETE' for c in gh.calls))
                self.assertEqual(len([c for c in asc.calls if c[0] == 'POST']), 1)

    def test_retry_cleanup_interruption_can_resume_before_a_new_post(self):
        gh, asc = FakeGitHub(), FakeASC()
        state = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
        r.start(gh, asc, state)
        gh.assets = [{'id': 1, 'name': 'release-manifest.json'}, {'id': 2, 'name': 'SHA256SUMS'}]
        asc.build['attributes']['completionStatus'] = 'FAILED'
        send = gh.send
        interrupted = [False]
        def interrupt_after_one_delete(method, path, body=None):
            if method == 'DELETE' and path.endswith('/2') and not interrupted[0]:
                interrupted[0] = True
                raise r.Failure('Connection interrupted before DELETE')
            return send(method, path, body)
        gh.send = interrupt_after_one_delete
        with self.assertRaises(r.Failure):
            r.start(gh, asc, state, retry_failed=True)
        self.assertEqual(gh.assets, [{'id': 2, 'name': 'SHA256SUMS'}])
        self.assertEqual(len([c for c in asc.calls if c[0] == 'POST']), 1)
        resumed = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
        self.assertEqual((resumed['build_id'], resumed['start_status']), (BUILD, 'started'))
        r.start(gh, asc, resumed, retry_failed=True)
        self.assertEqual(gh.assets, [])
        self.assertEqual(len([c for c in asc.calls if c[0] == 'POST']), 2)

    def test_retry_rechecks_draft_and_exact_failed_source_before_cleanup(self):
        for mutation in ('published', 'sha', 'pending'):
            gh, asc = FakeGitHub(), FakeASC()
            state = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
            r.start(gh, asc, state)
            gh.assets = [{'id': 1, 'name': 'SHA256SUMS'}]
            asc.build['attributes']['completionStatus'] = 'FAILED'
            if mutation == 'sha':
                asc.build['attributes']['sourceCommit'] = None
            if mutation == 'pending':
                asc.build['attributes']['executionProgress'] = 'RUNNING'
            if mutation == 'published':
                pages = gh.pages
                def publish_during_listing(path):
                    items = list(pages(path))
                    gh.releases[0]['draft'] = False
                    return iter(items)
                gh.pages = publish_during_listing
            with self.subTest(mutation=mutation), self.assertRaises(r.Failure):
                r.start(gh, asc, state, retry_failed=True)
            self.assertFalse(any(c[0] == 'DELETE' for c in gh.calls))

    def test_ambiguous_start_can_recover_same_source_cloud_build(self):
        gh, asc = FakeGitHub(), FakeASC()
        state = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
        asc.start_error = True
        with self.assertRaises(r.Failure):
            r.start(gh, asc, state)
        state = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
        r.start(gh, asc, state, recover_build_id=BUILD)
        self.assertEqual((state['build_id'], state['start_status']), (BUILD, 'started'))
        self.assertEqual(len([c for c in asc.calls if c[0] == 'POST']), 1)

    def test_recovery_requires_matching_sha_workflow_and_source_reference(self):
        for mutation in ('sha', 'workflow', 'reference'):
            gh, asc = FakeGitHub(), FakeASC()
            state = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
            state['start_status'] = 'starting'
            if mutation == 'sha':
                asc.build['attributes']['sourceCommit']['commitSha'] = OTHER_SHA
            else:
                key = {'workflow': 'workflow', 'reference': 'sourceBranchOrTag'}[mutation]
                asc.build['relationships'][key]['data']['id'] = 'wrong'
            with self.assertRaises(r.Failure):
                r.start(gh, asc, state, recover_build_id=BUILD)
            self.assertFalse(any(c[0] == 'POST' for c in asc.calls))

    def test_workflow_preflight_rejects_automatic_triggers_or_nonrequired_archive(self):
        for mutation in ('automatic', 'archive', 'xcode', 'scheme', 'disabled'):
            payload = workflow_payload()
            attrs = payload['data']['attributes']
            if mutation == 'automatic': attrs['tagStartCondition'] = {}
            if mutation == 'archive': attrs['actions'][0]['isRequiredToPass'] = False
            if mutation == 'xcode': payload['included'][0]['attributes']['version'] = 'latest'
            if mutation == 'scheme': attrs['actions'][0]['scheme'] = 'Unrelated'
            if mutation == 'disabled': attrs['isEnabled'] = False
            with self.subTest(mutation=mutation), self.assertRaises(r.Failure):
                r.validate_workflow(payload, WORKFLOW)

    def test_wait_requires_all_required_actions_to_succeed_and_correct_sha(self):
        for mutation in ('sha', 'workflow', 'failed', 'skipped', 'missing', 'not_required'):
            gh, asc = FakeGitHub(), FakeASC()
            state = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
            r.start(gh, asc, state)
            if mutation == 'sha': asc.build['attributes']['sourceCommit']['commitSha'] = OTHER_SHA
            if mutation == 'workflow': asc.build['relationships']['workflow']['data']['id'] = 'wrong'
            if mutation == 'failed': asc.build['attributes']['completionStatus'] = 'FAILED'
            if mutation == 'skipped': asc.actions[0]['attributes']['completionStatus'] = 'SKIPPED'
            if mutation == 'missing': asc.actions = []
            if mutation == 'not_required': asc.actions[0]['attributes']['isRequiredToPass'] = False
            with self.subTest(mutation=mutation), self.assertRaises(r.Failure):
                r.wait(asc, state, timeout=1)

    def test_wait_succeeds_only_for_complete_archive(self):
        gh, asc = FakeGitHub(), FakeASC()
        state = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
        r.start(gh, asc, state)
        r.wait(asc, state, timeout=1)
        self.assertTrue(state['cloud_succeeded'])

    def test_wait_has_bounded_polling(self):
        gh, asc = FakeGitHub(), FakeASC()
        state = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
        r.start(gh, asc, state)
        asc.build['attributes']['executionProgress'] = 'RUNNING'
        ticks = iter([0, 0, 0, 2])
        with self.assertRaises(r.Failure):
            r.wait(asc, state, timeout=1, poll=0, clock=lambda: next(ticks), sleep=lambda _: None)

    def test_manifest_binds_cloud_source_team_platform_notary_and_bytes(self):
        state, manifest, sums, _ = self.artifacts()
        r.validate_manifest(manifest, sums, state)
        for field, value in (('version', '0.2.0'), ('commit', OTHER_SHA), ('build_id', NOTARY),
                             ('workflow_id', NOTARY), ('team_id', 'WRONG'), ('min_macos', '14.0'),
                             ('architecture', 'x86_64'), ('notary_app_id', ''), ('schema', True)):
            changed = copy.deepcopy(manifest)
            changed[field] = value
            with self.subTest(field=field), self.assertRaises(r.Failure):
                r.validate_manifest(changed, sums, state)

    def test_manifest_rejects_bad_checksum_wrong_name_and_unbounded_size(self):
        state, manifest, sums, _ = self.artifacts()
        for field, value in (('sha256', 'z' * 64), ('name', '../evil.dmg'), ('size', 0),
                             ('size', True), ('size', 3 * 1024 ** 3)):
            changed = copy.deepcopy(manifest)
            changed['dmg'][field] = value
            with self.subTest(field=field, value=value), self.assertRaises(r.Failure):
                r.validate_manifest(changed, sums, state)
        with self.assertRaises(r.Failure):
            r.validate_manifest(manifest, sums + 'extra\n', state)

    def artifacts(self):
        gh = FakeGitHub()
        state = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
        state.update(build_id=BUILD, cloud_succeeded=True)
        payload = b'signed DMG fixture'
        digest = hashlib.sha256(payload).hexdigest()
        name = f"MuxHaven-{state['version']}-macOS-arm64.dmg"
        manifest = dict(schema=1, version=state['version'], tag=state['tag'], commit=SHA, build_id=BUILD,
                        workflow_id=WORKFLOW, team_id='XD63JV858G', min_macos='26.0', architecture='arm64',
                        notary_app_id=NOTARY, notary_dmg_id=NOTARY,
                        dmg={'name': name, 'size': len(payload), 'sha256': digest})
        return state, manifest, digest + '  ' + name + '\n', payload

    def test_publish_rechecks_cloud_and_asset_bytes_before_mutation(self):
        state, manifest, sums, payload = self.artifacts()
        gh, asc = FakeGitHub(), FakeASC()
        state = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
        r.start(gh, asc, state)
        gh.assets = [{'id': 1, 'name': manifest['dmg']['name'], 'size': len(payload)},
                     {'id': 2, 'name': 'release-manifest.json', 'size': 400},
                     {'id': 3, 'name': 'SHA256SUMS', 'size': len(sums)}]
        blobs = {1: payload, 2: json.dumps(manifest).encode(), 3: sums.encode()}
        r.publish(gh, asc, state, download=lambda asset, limit: blobs[asset['id']],
                  digest_download=lambda asset, size: (len(payload), hashlib.sha256(payload).hexdigest()))
        self.assertFalse(gh.releases[0]['draft'])
        published = next(call[2] for call in reversed(gh.calls) if call[0] == 'PATCH')
        self.assertEqual(published.get('tag_name'), state['tag'])
        self.assertEqual(published.get('target_commitish'), SHA)

    def test_publish_refuses_altered_dmg_or_extra_assets(self):
        state, manifest, sums, payload = self.artifacts()
        for mutation in ('altered', 'extra'):
            gh, asc = FakeGitHub(), FakeASC()
            state = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
            r.start(gh, asc, state)
            gh.assets = [{'id': 1, 'name': manifest['dmg']['name'], 'size': len(payload)},
                         {'id': 2, 'name': 'release-manifest.json', 'size': 400},
                         {'id': 3, 'name': 'SHA256SUMS', 'size': len(sums)}]
            if mutation == 'extra': gh.assets.append({'id': 4, 'name': 'surprise.zip'})
            blobs = {2: json.dumps(manifest).encode(), 3: sums.encode()}
            with self.assertRaises(r.Failure):
                r.publish(gh, asc, state, download=lambda asset, limit: blobs[asset['id']],
                          digest_download=lambda asset, size: (len(payload), '0' * 64))
            self.assertTrue(gh.releases[0]['draft'])

    def test_publish_does_not_trust_a_locally_weakened_action_contract(self):
        gh, asc = FakeGitHub(), FakeASC()
        state = r._reserve(gh, 'owner/repo', SHA, WORKFLOW)
        r.start(gh, asc, state)
        state['expected_actions'] = ['ARCHIVE', 'TEST']
        r.persist_reservation(gh, state)
        state['expected_actions'] = ['ARCHIVE']
        gh.assets = []
        with self.assertRaisesRegex(r.Failure, 'contract'):
            r.publish(gh, asc, state)
        self.assertTrue(gh.releases[0]['draft'])


class HTTPTests(unittest.TestCase):
    def setUp(self):
        self.assertIsNotNone(r, 'The release orchestrator has not been implemented')

    def test_pagination_consumes_all_pages(self):
        api = r.JsonAPI('https://api.github.com', lambda: 'credential', 'GitHub')
        with mock.patch.object(api, 'page', side_effect=[
            ([{'id': 1}], '<https://api.github.com/repos/o/r/releases?page=2>; rel="next"'),
            ([{'id': 2}], '')]):
            self.assertEqual(list(api.pages('/repos/o/r/releases?per_page=100')), [{'id': 1}, {'id': 2}])

    def test_apple_json_pagination_consumes_all_pages(self):
        api = r.JsonAPI('https://api.appstoreconnect.apple.com', lambda: 'credential', 'App Store Connect')
        with mock.patch.object(api, 'page', side_effect=[
            ({'data': [{'id': 1}], 'links': {'next': 'https://api.appstoreconnect.apple.com/v1/items?cursor=2'}}, ''),
            ({'data': [{'id': 2}], 'links': {'next': None}}, '')]):
            self.assertEqual(list(api.pages('/v1/items')), [{'id': 1}, {'id': 2}])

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
        api = r.JsonAPI('https://api.appstoreconnect.apple.com', lambda: 'credential', 'App Store Connect')
        with mock.patch.object(api, '_exchange', side_effect=r.Failure('Network unavailable')) as exchange:
            with self.assertRaises(r.Failure): api.send('POST', '/v1/ciBuildRuns', {})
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
        with mock.patch.object(api, '_exchange', return_value=(302, {'Location': 'https://evil.invalid/file'}, b'')):
            with self.assertRaises(r.Failure): api.download_asset('owner/repo', {'id': 1}, 10)

    def test_state_write_is_atomic_and_restricts_permissions(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'state.json'
            r.save_state(path, {'tag': 'v0.1.0'})
            self.assertEqual(json.loads(path.read_text()), {'tag': 'v0.1.0'})
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)


if __name__ == '__main__':
    unittest.main()
