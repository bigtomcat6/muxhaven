"""Release authorization uses owning-service evidence before any version mutation."""
import copy
import importlib.util
import json
from pathlib import Path
import unittest

from test_release import FakeGitHub, FakeASC, FakeClock, SHA, OTHER_SHA, WORKFLOW, BUILD, workflow_payload, r

FILE = Path(__file__).resolve().parents[1] / 'preflight.py'
if FILE.exists():
    spec = importlib.util.spec_from_file_location('preflight', FILE)
    p = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(p)
else:
    p = None

PREFLIGHT = '44444444-4444-4444-8444-444444444444'
REF = 'refs/heads/release-candidates/123-1'
TIME = '2026-10-30T08:00:00Z'


class EvidenceGitHub(FakeGitHub):
    def __init__(self):
        super().__init__()
        self.run = {'id': 123, 'path': '.github/workflows/release.yml', 'event': 'workflow_dispatch',
                    'head_branch': 'main', 'head_sha': SHA, 'run_attempt': 1,
                    'head_repository': {'full_name': 'owner/repo'}, 'run_started_at': TIME}
        self.job = {'id': 88, 'run_id': 123, 'run_attempt': 1, 'name': 'release',
                    'steps': [{'name': 'Run portable release suites', 'status': 'completed', 'conclusion': 'success'}]}
        self.state = {'schema': 1, 'repository': 'owner/repo', 'source_sha': SHA,
                      'run_id': 123, 'run_attempt': 1, 'workflow_id': PREFLIGHT,
                      'purpose': 'release', 'check_id': 9, 'source_ref': REF,
                      'source_ref_id': 'git-candidate', 'expected_actions': ['BUILD'],
                      'start_status': 'started', 'build_id': BUILD}
        self.check = {'id': 9, 'name': 'release-native-preflight', 'head_sha': SHA,
                      'external_id': 'muxhaven-preflight:123:1', 'app': {'slug': 'github-actions'},
                      'started_at': TIME, 'status': 'completed', 'conclusion': 'success', 'output': {}}
        self.encode()
        self.checks = [self.check]
        self.candidate_sha = SHA
        self.check_reads = []

    def encode(self):
        self.check['output'] = {'title': 'Native release preflight',
                               'summary': '<!-- muxhaven-preflight:' + json.dumps(self.state) + ' -->'}

    def send(self, method, path, body=None):
        if '/check-runs' in path:
            self.calls.append((method, path, copy.deepcopy(body)))
            if path.endswith('/check-runs/9'):
                if method == 'PATCH': self.check.update(copy.deepcopy(body))
                if method == 'GET' and self.check_reads:
                    return copy.deepcopy(self.check_reads.pop(0))
                return copy.deepcopy(self.check)
            if method == 'POST':
                self.check = dict(body, id=9, started_at=TIME, app={'slug': 'github-actions'})
                self.checks = [self.check]
                return copy.deepcopy(self.check)
            return {'total_count': len(self.checks), 'check_runs': copy.deepcopy(self.checks)}
        if '/actions/runs/123/attempts/1/jobs' in path:
            return {'total_count': 1, 'jobs': [copy.deepcopy(self.job)]}
        if path.endswith('/actions/runs/123'): return copy.deepcopy(self.run)
        if '/compare/' in path: return {'status': 'ahead'}  # main advanced after the snapshot
        if '/git/ref/heads/' in path:
            return {'object': {'type': 'commit', 'sha': self.candidate_sha}}
        if method == 'POST' and path.endswith('/git/refs') and body['ref'].startswith('refs/heads/'):
            self.calls.append((method, path, copy.deepcopy(body)))
            self.candidate_sha = body['sha']
            return {'object': {'type': 'commit', 'sha': body['sha']}}
        return super().send(method, path, body)


class BuildPreflightGitHub(EvidenceGitHub):
    def __init__(self):
        super().__init__()
        self.job['name'] = 'build-preflight'
        self.check['external_id'] = 'muxhaven-build-preflight:123:1'
        self.state['purpose'] = 'build-preflight'
        self.encode()


class EvidenceASC(FakeASC):
    def __init__(self):
        super().__init__()
        self.workflow['data']['id'] = PREFLIGHT
        self.workflow['data']['attributes']['actions'][0].update(actionType='BUILD', scheme='MuxHavenRelease')
        self.build['relationships']['workflow']['data']['id'] = PREFLIGHT
        self.build['relationships']['sourceBranchOrTag']['data']['id'] = 'git-candidate'
        self.build['attributes']['createdDate'] = TIME
        self.actions[0]['attributes']['actionType'] = 'BUILD'

    def send(self, method, path, body=None):
        if path == f'/v1/ciWorkflows/{WORKFLOW}?include=xcodeVersion':
            return workflow_payload()
        return super().send(method, path, body)

    def pages(self, path):
        if '/gitReferences?' in path:
            return iter([{'id': 'git-candidate', 'attributes': {'canonicalName': REF, 'isDeleted': False}}])
        return super().pages(path)


class PrepareGateTests(unittest.TestCase):
    def test_missing_preflight_cannot_create_a_tag_or_draft(self):
        gh = FakeGitHub()
        with self.assertRaises(r.Failure):
            r.prepare(gh, 'owner/repo', SHA, WORKFLOW)
        self.assertFalse(any(method != 'GET' for method, _, _ in gh.calls))
        self.assertIsNone(gh.tag_sha)
        self.assertEqual(gh.releases, [])


class PreflightTests(unittest.TestCase):
    def setUp(self):
        self.assertIsNotNone(p, 'The native preflight authorization gate is missing')
        self.gh, self.asc = EvidenceGitHub(), EvidenceASC()

    def verify(self):
        return p.verify(self.gh, self.asc, 'owner/repo', SHA, 9, PREFLIGHT)

    def receipt(self, value):
        summary = (value.get('output') or {}).get('summary', '')
        return json.loads(summary.split(p.MARKER, 1)[1].split(' -->', 1)[0])

    def serve_replaced_receipts(self, *, include_new=False, repeat=1):
        """Model a GitHub read that briefly returns the receipt a PATCH replaced."""
        original = self.gh.send
        def send(method, path, body=None):
            previous = copy.deepcopy(self.gh.check)
            result = original(method, path, body)
            if method == 'PATCH' and path.endswith('/check-runs/9'):
                saved, prior = self.receipt(body), self.receipt(previous)
                if (include_new and saved['start_status'] == 'starting'
                        and prior['start_status'] == 'new'):
                    self.gh.check_reads.extend(copy.deepcopy(previous) for _ in range(repeat))
                if saved['start_status'] == 'started' and prior['start_status'] == 'starting':
                    self.gh.check_reads.extend(copy.deepcopy(previous) for _ in range(repeat))
            return result
        self.gh.send = send

    def run_with_clock(self, clock, *, settle_timeout=180, **arguments):
        original = p.settle_source
        def settle_source(gh, asc, state, **kwargs):
            kwargs.setdefault('clock', clock.clock)
            kwargs.setdefault('sleep', clock.sleep)
            kwargs.setdefault('timeout', settle_timeout)
            return original(gh, asc, state, **kwargs)
        from unittest.mock import patch
        with patch.object(p, 'settle_source', settle_source):
            return p.run(self.gh, self.asc, 'owner/repo', SHA, 123, 1, PREFLIGHT, **arguments)

    def test_cloud_start_settles_only_the_exact_starting_receipt_it_replaced(self):
        self.gh.checks = []
        self.serve_replaced_receipts()
        clock = FakeClock()
        self.assertEqual(self.run_with_clock(clock), 9)
        self.assertEqual(clock.sleeps, [10])
        self.assertEqual(sum(method == 'POST' for method, _, _ in self.asc.calls), 1)
        self.assertEqual(sum(method == 'POST' and path.endswith('/check-runs')
                             for method, path, _ in self.gh.calls), 1)
        self.assertEqual((p.parse(self.gh.check)['start_status'], p.parse(self.gh.check)['build_id']),
                         ('started', BUILD))
        self.assertIsNone(self.gh.tag_sha)
        self.assertEqual(self.gh.releases, [])

    def test_cloud_start_settles_an_exact_older_new_receipt_too(self):
        self.gh.checks = []
        self.serve_replaced_receipts(include_new=True)
        clock = FakeClock()
        self.assertEqual(self.run_with_clock(clock), 9)
        self.assertEqual(clock.sleeps, [10, 10])
        self.assertEqual(sum(method == 'POST' for method, _, _ in self.asc.calls), 1)
        self.assertEqual(sum(method == 'POST' and path.endswith('/check-runs')
                             for method, path, _ in self.gh.calls), 1)

    def test_recovery_settles_only_the_exact_starting_receipt_it_replaced(self):
        self.gh.state.update(start_status='starting', build_id=None)
        self.gh.check.update(status='in_progress', conclusion=None)
        self.gh.encode()
        self.serve_replaced_receipts()
        clock = FakeClock()
        result = self.run_with_clock(clock, resume_check_id=9, recover_build_id=BUILD)
        self.assertEqual(result, 9)
        self.assertEqual(clock.sleeps, [10])
        self.assertFalse(any(method == 'POST' for method, _, _ in self.asc.calls))
        self.assertFalse(any(method == 'POST' for method, _, _ in self.gh.calls))
        self.assertEqual(p.parse(self.gh.check)['build_id'], BUILD)

    def test_source_settling_rejects_anything_except_the_exact_known_predecessor(self):
        prior = copy.deepcopy(self.gh.state)
        prior.update(start_status='starting', build_id=None)
        mutations = [('source_ref_id', 'other-candidate'), ('workflow_id', WORKFLOW),
                     ('expected_actions', ['BUILD', 'TEST']), ('build_id', PREFLIGHT),
                     ('start_status', 'started'), ('unexpected_field', True)]
        for field, value in mutations:
            with self.subTest(field=field):
                self.gh = EvidenceGitHub()
                self.asc = EvidenceASC()
                self.gh.check.update(status='in_progress', conclusion=None)
                changed = dict(prior, **{field: value})
                self.gh.check['output']['summary'] = p.MARKER + json.dumps(changed) + ' -->'
                with self.assertRaises(r.Failure):
                    p.settle_source(self.gh, self.asc, self.gh.state, previous=(prior,))
                self.assertEqual(self.asc.calls, [])
                self.assertFalse(any(method != 'GET' for method, _, _ in self.gh.calls))

    def test_source_settling_budget_remains_bounded_for_a_persistently_stale_receipt(self):
        prior = copy.deepcopy(self.gh.state)
        prior.update(start_status='starting', build_id=None)
        stale = copy.deepcopy(self.gh.check)
        stale.update(status='in_progress', conclusion=None)
        stale['output']['summary'] = p.MARKER + json.dumps(prior) + ' -->'
        self.gh.check_reads = [copy.deepcopy(stale) for _ in range(10)]
        clock = FakeClock()
        with self.assertRaisesRegex(r.Failure, 'did not settle'):
            p.settle_source(self.gh, self.asc, self.gh.state, previous=(prior,), timeout=20,
                            clock=clock.clock, sleep=clock.sleep)
        self.assertEqual(clock.sleeps, [10, 10])
        self.assertEqual(self.asc.calls, [])
        self.assertTrue(all(method == 'GET' for method, _, _ in self.gh.calls))

    def test_source_settling_rechecks_the_candidate_branch_after_a_stale_receipt(self):
        prior = copy.deepcopy(self.gh.state)
        prior.update(start_status='starting', build_id=None)
        stale = copy.deepcopy(self.gh.check)
        stale.update(status='in_progress', conclusion=None)
        stale['output']['summary'] = p.MARKER + json.dumps(prior) + ' -->'
        self.gh.check_reads = [stale]
        original = self.gh.send
        def send(method, path, body=None):
            result = original(method, path, body)
            if method == 'GET' and path.endswith('/check-runs/9'):
                self.gh.candidate_sha = OTHER_SHA
            return result
        self.gh.send = send
        clock = FakeClock()
        with self.assertRaisesRegex(r.Failure, 'candidate branch moved'):
            p.settle_source(self.gh, self.asc, self.gh.state, previous=(prior,),
                            clock=clock.clock, sleep=clock.sleep)
        self.assertEqual(clock.sleeps, [10])
        self.assertEqual(self.asc.calls, [])

    def test_cancelled_check_with_stale_receipt_is_not_retried_green(self):
        self.gh.checks = []
        original = self.gh.send
        def send(method, path, body=None):
            previous = copy.deepcopy(self.gh.check)
            result = original(method, path, body)
            if method == 'PATCH' and path.endswith('/check-runs/9'):
                saved = self.receipt(body)
                if saved['start_status'] == 'started' and self.receipt(previous)['start_status'] == 'starting':
                    cancelled = copy.deepcopy(previous)
                    cancelled.update(status='completed', conclusion='cancelled')
                    self.gh.check_reads.extend([cancelled, copy.deepcopy(self.gh.check)])
            return result
        self.gh.send = send
        clock = FakeClock()
        with self.assertRaises(r.Failure):
            self.run_with_clock(clock)
        self.assertEqual(clock.sleeps, [])
        self.assertEqual(self.gh.check.get('status'), 'in_progress')
        self.assertIsNone(self.gh.check.get('conclusion'))
        self.assertEqual(p.parse(self.gh.check)['start_status'], 'started')
        self.assertEqual(sum(method == 'PATCH' for method, _, _ in self.gh.calls), 3)
        self.assertEqual(sum(method == 'POST' for method, _, _ in self.asc.calls), 1)
        self.assertIsNone(self.gh.tag_sha)
        self.assertEqual(self.gh.releases, [])

    def test_successful_cloud_build_stays_recoverable_when_receipt_settling_times_out(self):
        self.gh.checks = []
        self.serve_replaced_receipts(repeat=10)
        clock = FakeClock()
        with self.assertRaisesRegex(r.Failure, 'did not settle'):
            self.run_with_clock(clock, settle_timeout=20)
        self.assertEqual(clock.sleeps, [10, 10])
        self.assertEqual((self.asc.build['attributes']['executionProgress'],
                          self.asc.build['attributes']['completionStatus']), ('COMPLETE', 'SUCCEEDED'))
        self.assertEqual(self.gh.check.get('status'), 'in_progress')
        self.assertIsNone(self.gh.check.get('conclusion'))
        self.assertEqual((p.parse(self.gh.check)['start_status'], p.parse(self.gh.check)['build_id']),
                         ('started', BUILD))
        self.assertEqual(sum(method == 'PATCH' for method, _, _ in self.gh.calls), 3)
        self.assertEqual(sum(method == 'POST' for method, _, _ in self.asc.calls), 1)

    def test_completed_failed_cloud_build_still_records_failure(self):
        self.gh.check.update(status='in_progress', conclusion=None)
        self.asc.build['attributes'].update(executionProgress='COMPLETE', completionStatus='FAILED')
        with self.assertRaises(r.Failure):
            p.run(self.gh, self.asc, 'owner/repo', SHA, 123, 1, PREFLIGHT, resume_check_id=9)
        self.assertEqual((self.gh.check.get('status'), self.gh.check.get('conclusion')),
                         ('completed', 'failure'))
        self.assertFalse(any(method == 'POST' for method, _, _ in self.asc.calls))

    def test_poll_timeout_does_not_record_failure_for_unverified_terminal_result(self):
        from unittest.mock import patch
        wait = r.wait_for_build
        for result in ('succeeded', 'no conclusion', 'unknown conclusion', 'wrong id',
                       'wrong workflow', 'wrong ref', 'wrong sha', 'unbound ref'):
            with self.subTest(result=result):
                self.gh, self.asc = EvidenceGitHub(), EvidenceASC()
                self.gh.check.update(status='in_progress', conclusion=None)
                terminal = self.asc.build
                if result == 'unbound ref':
                    self.gh.state.pop('source_ref_id')
                    self.gh.encode()
                    terminal['relationships'].pop('sourceBranchOrTag')
                running = copy.deepcopy(terminal)
                running['attributes'].update(executionProgress='RUNNING', completionStatus=None)
                self.asc.build_reads = [running, running]  # Source settlement and the last poll.
                terminal['attributes']['completionStatus'] = 'FAILED'
                if result == 'succeeded': terminal['attributes']['completionStatus'] = 'SUCCEEDED'
                if result == 'no conclusion': terminal['attributes'].pop('completionStatus')
                if result == 'unknown conclusion': terminal['attributes']['completionStatus'] = 'UNKNOWN'
                if result == 'wrong id': terminal['id'] = WORKFLOW
                if result == 'wrong workflow': terminal['relationships']['workflow']['data']['id'] = WORKFLOW
                if result == 'wrong ref': terminal['relationships']['sourceBranchOrTag']['data']['id'] = 'other'
                if result == 'wrong sha': terminal['attributes']['sourceCommit']['commitSha'] = OTHER_SHA
                clock = FakeClock()
                with patch.object(r, 'wait_for_build', lambda asc, state: wait(
                        asc, state, timeout=1, clock=clock.clock, sleep=clock.sleep)):
                    with self.assertRaises(r.Failure):
                        p.run(self.gh, self.asc, 'owner/repo', SHA, 123, 1, PREFLIGHT, resume_check_id=9)
                self.assertEqual(clock.sleeps, [1])
                self.assertEqual((self.gh.check['status'], self.gh.check['conclusion']), ('in_progress', None))
                self.assertTrue(all(method == 'GET' for method, _, _ in self.gh.calls + self.asc.calls))

    def test_changed_receipt_at_final_guard_prevents_either_conclusion_write(self):
        for completion in ('SUCCEEDED', 'FAILED'):
            for field, value in (('start_status', 'starting'), ('unexpected_field', True)):
                with self.subTest(completion=completion, field=field):
                    self.gh, self.asc = EvidenceGitHub(), EvidenceASC()
                    self.gh.check.update(status='in_progress', conclusion=None)
                    self.asc.build['attributes']['completionStatus'] = completion
                    active = copy.deepcopy(self.gh.check)
                    self.gh.state[field] = value
                    self.gh.encode()
                    # Resume and settle read the original; success also reads it around verification.
                    self.gh.check_reads = [active] * (4 if completion == 'SUCCEEDED' else 2)
                    with self.assertRaises(r.Failure):
                        p.run(self.gh, self.asc, 'owner/repo', SHA, 123, 1, PREFLIGHT, resume_check_id=9)
                    self.assertEqual((self.gh.check['status'], self.gh.check['conclusion']), ('in_progress', None))
                    self.assertTrue(all(method == 'GET' for method, _, _ in self.gh.calls + self.asc.calls))

    def test_cancelled_current_check_is_not_overwritten_with_success(self):
        self.gh.check.update(status='in_progress', conclusion=None)
        active = copy.deepcopy(self.gh.check)
        cancelled = copy.deepcopy(self.gh.check)
        cancelled.update(status='completed', conclusion='cancelled')
        self.gh.check_reads = [copy.deepcopy(active), copy.deepcopy(active), cancelled]
        with self.assertRaises(r.Failure):
            p.run(self.gh, self.asc, 'owner/repo', SHA, 123, 1, PREFLIGHT, resume_check_id=9)
        self.assertEqual(self.gh.check.get('status'), 'in_progress')
        self.assertIsNone(self.gh.check.get('conclusion'))
        self.assertFalse(any(method == 'PATCH' for method, _, _ in self.gh.calls))
        self.assertFalse(any(method == 'POST' for method, _, _ in self.asc.calls))

    def test_complete_service_evidence_authorizes_the_tested_sha_even_if_main_advanced(self):
        self.assertEqual(self.verify()['source_sha'], SHA)
        self.assertFalse(any(method != 'GET' for method, _, _ in self.gh.calls))

    def test_github_check_run_uses_started_at_without_created_at(self):
        self.gh.check['started_at'] = TIME
        self.gh.check.pop('created_at', None)
        self.assertEqual(self.verify()['source_sha'], SHA)

    def test_missing_invalid_or_predating_check_start_is_rejected(self):
        for value in (None, 'invalid', '2026-10-30T08:00:00', '2026-10-29T08:00:00Z'):
            with self.subTest(value=value):
                self.gh.check['started_at'] = value
                with self.assertRaises(r.Failure): self.verify()

    def test_cloud_failure_or_wrong_source_never_uses_a_cached_green_check(self):
        for field, value in [('completionStatus', 'FAILED'), ('executionProgress', 'RUNNING'),
                             ('sourceCommit', {'commitSha': OTHER_SHA}), ('createdDate', '2026-10-29T08:00:00Z')]:
            with self.subTest(field=field):
                self.asc = EvidenceASC()
                self.asc.build['attributes'][field] = value
                with self.assertRaises(r.Failure): self.verify()

    def test_missing_skipped_optional_or_failed_native_action_blocks_tagging(self):
        for mutation in ('missing', 'skipped', 'optional', 'wrong_type'):
            with self.subTest(mutation=mutation):
                self.asc = EvidenceASC()
                if mutation == 'missing': self.asc.actions = []
                if mutation == 'skipped': self.asc.actions[0]['attributes']['completionStatus'] = 'SKIPPED'
                if mutation == 'optional': self.asc.actions[0]['attributes']['isRequiredToPass'] = False
                if mutation == 'wrong_type': self.asc.actions[0]['attributes']['actionType'] = 'ARCHIVE'
                with self.assertRaises(r.Failure): self.verify()

    def test_other_repo_branch_attempt_or_portable_test_failure_blocks_tagging(self):
        for mutation in ('repo', 'branch', 'attempt', 'sha', 'skipped', 'missing_step', 'wrong_job_attempt'):
            with self.subTest(mutation=mutation):
                self.gh = EvidenceGitHub()
                if mutation == 'repo': self.gh.run['head_repository']['full_name'] = 'foreign/repo'
                if mutation == 'branch': self.gh.run['head_branch'] = 'feature'
                if mutation == 'attempt': self.gh.run['run_attempt'] = 2
                if mutation == 'sha': self.gh.run['head_sha'] = OTHER_SHA
                if mutation == 'skipped': self.gh.job['steps'][0]['conclusion'] = 'skipped'
                if mutation == 'missing_step': self.gh.job['steps'] = []
                if mutation == 'wrong_job_attempt': self.gh.job['run_attempt'] = 2
                with self.assertRaises(r.Failure): self.verify()

    def test_running_portable_step_can_settle_before_starting_preflight(self):
        original = self.gh.send
        observations = iter([{'name': p.PORTABLE_STEP, 'status': 'in_progress', 'conclusion': None},
                             {'name': p.PORTABLE_STEP, 'status': 'completed', 'conclusion': 'success'}])
        def send(method, path, body=None):
            result = original(method, path, body)
            if '/attempts/1/jobs' in path:
                result['jobs'][0]['steps'] = [next(observations)]
            return result
        self.gh.send = send
        from unittest.mock import patch
        with patch.object(p.time, 'sleep'):
            self.assertEqual(p.context(self.gh, 'owner/repo', SHA, 123, 1)['head_sha'], SHA)

    def test_unsettled_portable_step_never_authorizes_preflight(self):
        self.gh.job['steps'][0].update(status='in_progress', conclusion=None)
        from unittest.mock import patch
        with patch.object(p.time, 'sleep') as sleep:
            with self.assertRaises(r.Failure):
                p.context(self.gh, 'owner/repo', SHA, 123, 1)
        self.assertEqual(sleep.call_count, 10)
        self.assertFalse(any(method != 'GET' for method, _, _ in self.gh.calls))

    def test_newer_failed_check_cannot_be_bypassed_by_selecting_old_success(self):
        self.gh.checks.append(dict(self.gh.check, id=10, conclusion='failure'))
        with self.assertRaises(r.Failure): self.verify()

    def test_moved_candidate_branch_is_rejected(self):
        self.gh.candidate_sha = OTHER_SHA
        with self.assertRaises(r.Failure): self.verify()

    def test_new_candidate_index_may_settle_without_creating_any_version(self):
        original = self.asc.pages
        observations = [False, False, True]
        def pages(path):
            if '/gitReferences?' in path and not observations.pop(0): return iter([])
            return original(path)
        self.asc.pages = pages
        original_send = self.asc.send
        def send(method, path, body=None):
            result = original_send(method, path, body)
            if path.endswith('/repository'):
                result['data']['attributes'] = {'ownerName': 'owner', 'repositoryName': 'repo'}
            return result
        self.asc.send = send
        clock = FakeClock()
        self.assertEqual(p.candidate_reference(self.gh, self.asc, self.gh.state,
                                               clock=clock.clock, sleep=clock.sleep), 'git-candidate')
        self.assertEqual(clock.sleeps, [10, 10])
        self.assertEqual(self.gh.releases, [])

    def test_provisional_source_metadata_settles_on_the_bound_build(self):
        provisional = copy.deepcopy(self.asc.build)
        provisional['attributes'].update(sourceCommit={'commitSha': OTHER_SHA}, executionProgress='PENDING', completionStatus=None)
        self.asc.build_reads = [provisional, copy.deepcopy(self.asc.build)]
        clock = FakeClock()
        p.settle_source(self.gh, self.asc, self.gh.state, clock=clock.clock, sleep=clock.sleep)
        self.assertEqual(clock.sleeps, [10])
        self.assertFalse(any(method == 'POST' for method, _, _ in self.asc.calls))

    def test_source_settling_refuses_a_changed_receipt_without_another_cloud_start(self):
        self.gh.state['build_id'] = PREFLIGHT
        self.gh.check.update(status='in_progress', conclusion=None)
        self.gh.encode()
        with self.assertRaises(r.Failure): p.settle_source(self.gh, self.asc, dict(self.gh.state, build_id=BUILD))
        self.assertFalse(any(method == 'POST' for method, _, _ in self.asc.calls))

    def test_prepare_checks_cloud_before_any_version_mutation(self):
        self.asc.build['attributes']['completionStatus'] = 'FAILED'
        with self.assertRaises(r.Failure):
            r.prepare(self.gh, 'owner/repo', SHA, WORKFLOW, asc=self.asc,
                      preflight_check_id=9, preflight_workflow_id=PREFLIGHT)
        self.assertFalse(any(method != 'GET' for method, _, _ in self.gh.calls))

    def test_successful_prepare_binds_receipt_to_the_exact_tag_source(self):
        state = r.prepare(self.gh, 'owner/repo', SHA, WORKFLOW, asc=self.asc,
                          preflight_check_id=9, preflight_workflow_id=PREFLIGHT)
        self.assertEqual((state['schema'], state['preflight_check_id'], state['source_sha']), (2, 9, SHA))
        self.assertEqual(self.gh.tag_sha, SHA)
        saved = r.parse_reservation(self.gh.releases[0])
        self.assertEqual(saved['preflight_workflow_id'], PREFLIGHT)

    def test_resume_preserves_original_tested_source_when_orchestration_main_advanced(self):
        state = r.prepare(self.gh, 'owner/repo', SHA, WORKFLOW, asc=self.asc,
                          preflight_check_id=9, preflight_workflow_id=PREFLIGHT)
        result = r.prepare(self.gh, 'owner/repo', OTHER_SHA, WORKFLOW, resume_reserved=True, asc=self.asc,
                           preflight_workflow_id=PREFLIGHT, reserved_tag='v0.1.21')
        self.assertEqual(result, state)
        self.assertEqual(self.gh.tag_sha, SHA)
        self.assertEqual(len(self.gh.releases), 1)

    def test_distribution_publish_rechecks_native_preflight(self):
        state = r.prepare(self.gh, 'owner/repo', SHA, WORKFLOW, asc=self.asc,
                          preflight_check_id=9, preflight_workflow_id=PREFLIGHT)
        self.asc.build['attributes']['completionStatus'] = 'FAILED'
        with self.assertRaisesRegex(r.Failure, 'Native preflight Cloud'):
            r.publish(self.gh, self.asc, state)
        self.assertTrue(self.gh.releases[0]['draft'])

    def test_version_selection_skips_failed_drafts_and_existing_tags_without_rewriting_them(self):
        self.gh.releases = [{'id': 70, 'tag_name': 'v0.1.11', 'draft': False, 'prerelease': False},
                            {'id': 71, 'tag_name': 'v0.1.21', 'draft': True, 'prerelease': False,
                             'target_commitish': OTHER_SHA, 'body': 'Preserve failed release'}]
        self.gh.tag_sha = OTHER_SHA
        original = self.gh.send
        def send(method, path, body=None):
            if path.endswith('/git/ref/tags/v0.1.22'):
                return {'object': {'type': 'commit', 'sha': OTHER_SHA}}
            if path.endswith('/git/ref/tags/v0.1.23') and self.gh.tag_sha == OTHER_SHA:
                raise r.APIError('GitHub', 'GET', 404)
            return original(method, path, body)
        self.gh.send = send
        state = r.prepare(self.gh, 'owner/repo', SHA, WORKFLOW, asc=self.asc,
                          preflight_check_id=9, preflight_workflow_id=PREFLIGHT)
        self.assertEqual(state['tag'], 'v0.1.23')
        self.assertEqual(self.gh.releases[1]['target_commitish'], OTHER_SHA)
        self.assertEqual(self.gh.releases[1]['body'], 'Preserve failed release')

    def test_ambiguous_start_keeps_intent_and_never_blindly_posts_again(self):
        self.gh.checks = []
        self.asc.start_error = True
        with self.assertRaises(r.Failure):
            p.run(self.gh, self.asc, 'owner/repo', SHA, 123, 1, PREFLIGHT)
        self.assertEqual(p.parse(self.gh.check)['start_status'], 'starting')
        with self.assertRaises(r.Failure):
            p.run(self.gh, self.asc, 'owner/repo', SHA, 123, 1, PREFLIGHT)
        self.assertEqual(sum(method == 'POST' for method, _, _ in self.asc.calls), 1)
        self.assertIsNone(self.gh.tag_sha)
        self.assertEqual(self.gh.releases, [])

    def test_check_creation_survives_a_lost_first_patch(self):
        self.gh.checks = []
        original = self.gh.send
        failed = False
        def send(method, path, body=None):
            nonlocal failed
            if method == 'PATCH' and '/check-runs/' in path and not failed:
                failed = True
                raise r.Failure('First check update response lost')
            return original(method, path, body)
        self.gh.send = send
        with self.assertRaises(r.Failure): p.run(self.gh, self.asc, 'owner/repo', SHA, 123, 1, PREFLIGHT)
        self.assertEqual(p.parse(self.gh.check)['start_status'], 'new')
        self.assertEqual(p.run(self.gh, self.asc, 'owner/repo', SHA, 123, 1, PREFLIGHT), 9)
        self.assertEqual(sum(method == 'POST' for method, _, _ in self.asc.calls), 1)

    def test_old_cloud_result_does_not_leave_a_successful_check(self):
        self.gh.check.update(status='in_progress', conclusion=None)
        self.asc.build['attributes']['createdDate'] = '2026-10-29T08:00:00Z'
        with self.assertRaises(r.Failure):
            p.run(self.gh, self.asc, 'owner/repo', SHA, 123, 1, PREFLIGHT, resume_check_id=9)
        self.assertNotEqual(self.gh.check.get('conclusion'), 'success')

    def test_explicit_recovery_binds_the_known_build_without_another_post(self):
        self.gh.state.update(start_status='starting', build_id=None)
        self.gh.check.update(status='in_progress', conclusion=None)
        self.gh.encode()
        result = p.run(self.gh, self.asc, 'owner/repo', SHA, 123, 1, PREFLIGHT,
                       resume_check_id=9, recover_build_id=BUILD)
        self.assertEqual(result, 9)
        self.assertFalse(any(method == 'POST' for method, _, _ in self.asc.calls))
        self.assertEqual(self.verify()['build_id'], BUILD)

    def test_resume_completed_bound_build_validates_without_another_cloud_start(self):
        self.gh.check.update(status='in_progress', conclusion=None)
        result = p.run(self.gh, self.asc, 'owner/repo', SHA, 123, 1, PREFLIGHT, resume_check_id=9)
        self.assertEqual(result, 9)
        self.assertEqual(self.verify()['source_sha'], SHA)
        self.assertEqual(self.gh.check['conclusion'], 'success')
        self.assertFalse(any(method == 'POST' for method, _, _ in self.asc.calls))

    def test_resume_already_successful_check_keeps_its_success_semantics(self):
        result = p.run(self.gh, self.asc, 'owner/repo', SHA, 123, 1, PREFLIGHT, resume_check_id=9)
        self.assertEqual(result, 9)
        self.assertEqual((self.gh.check['status'], self.gh.check['conclusion']), ('completed', 'success'))
        self.assertFalse(any(method == 'PATCH' for method, _, _ in self.gh.calls))
        self.assertFalse(any(method == 'POST' for method, _, _ in self.asc.calls))

    def test_legacy_release_recovery_rejects_an_unstarted_check_before_any_write(self):
        self.gh.state.pop('purpose')
        self.gh.state.update(start_status='new', build_id=None)
        self.gh.check.update(status='in_progress', conclusion=None)
        self.gh.encode()
        with self.assertRaisesRegex(r.Failure, 'Cloud start is unbound'):
            p.run(self.gh, self.asc, 'owner/repo', SHA, 123, 1, PREFLIGHT,
                  resume_check_id=9, recover_build_id=BUILD)
        self.assertFalse(any(method == 'POST' for method, _, _ in self.gh.calls))
        self.assertFalse(any(method == 'POST' for method, _, _ in self.asc.calls))

    def test_legacy_release_recovery_still_binds_a_starting_check(self):
        self.gh.state.pop('purpose')
        self.gh.state.update(start_status='starting', build_id=None)
        self.gh.check.update(status='in_progress', conclusion=None)
        self.gh.encode()
        result = p.run(self.gh, self.asc, 'owner/repo', SHA, 123, 1, PREFLIGHT,
                       resume_check_id=9, recover_build_id=BUILD)
        self.assertEqual(result, 9)
        self.assertEqual(p.parse(self.gh.check)['purpose'], 'release')
        self.assertFalse(any(method == 'POST' for method, _, _ in self.asc.calls))


class BuildPreflightTests(unittest.TestCase):
    def setUp(self):
        self.assertIsNotNone(p, 'The native preflight authorization gate is missing')
        self.gh, self.asc = BuildPreflightGitHub(), EvidenceASC()

    def build_verify(self):
        return p.verify(self.gh, self.asc, 'owner/repo', SHA, 9, PREFLIGHT,
                        purpose='build-preflight')

    def build_run(self, **arguments):
        return p.run(self.gh, self.asc, 'owner/repo', SHA, 123, 1, PREFLIGHT,
                     purpose='build-preflight', **arguments)

    def test_build_preflight_receipt_is_never_release_authorization(self):
        self.assertEqual(self.build_verify()['purpose'], 'build-preflight')
        with self.assertRaises(r.Failure):
            p.verify(self.gh, self.asc, 'owner/repo', SHA, 9, PREFLIGHT)
        with self.assertRaises(r.Failure):
            r.prepare(self.gh, 'owner/repo', SHA, WORKFLOW, asc=self.asc,
                      preflight_check_id=9, preflight_workflow_id=PREFLIGHT)
        self.assertFalse(any(method != 'GET' for method, _, _ in self.gh.calls))
        self.assertIsNone(self.gh.tag_sha)
        self.assertEqual(self.gh.releases, [])

    def test_legacy_purpose_less_receipt_remains_release_authorization(self):
        self.gh.state.pop('purpose')
        self.gh.job['name'] = 'release'
        self.gh.check['external_id'] = 'muxhaven-preflight:123:1'
        self.gh.encode()
        self.assertEqual(p.verify(self.gh, self.asc, 'owner/repo', SHA, 9, PREFLIGHT)['source_sha'], SHA)
        with self.assertRaises(r.Failure):
            p.verify(self.gh, self.asc, 'owner/repo', SHA, 9, PREFLIGHT, purpose='build-preflight')

    def test_build_preflight_requires_the_exact_dispatch_source(self):
        for expected in (None, OTHER_SHA, 'a' * 39, 'A' * 40):
            with self.subTest(expected=expected), self.assertRaises(r.Failure):
                self.build_run(expected_source_sha=expected)
            self.assertFalse(any(method != 'GET' for method, _, _ in self.asc.calls))
        self.assertEqual(self.build_run(expected_source_sha=SHA, resume_check_id=9), 9)
        self.assertFalse(any(method == 'POST' for method, _, _ in self.asc.calls))

    def test_build_preflight_recovery_cannot_substitute_another_source(self):
        self.gh.run['head_sha'] = OTHER_SHA
        self.gh.check['head_sha'] = SHA
        with self.assertRaises(r.Failure):
            p.run(self.gh, self.asc, 'owner/repo', OTHER_SHA, 123, 1, PREFLIGHT,
                  resume_check_id=9, purpose='build-preflight', expected_source_sha=OTHER_SHA)
        self.assertFalse(any(method == 'POST' for method, _, _ in self.asc.calls))

    def test_build_preflight_context_requires_the_separate_job(self):
        self.gh.job['name'] = 'release'
        with self.assertRaises(r.Failure):
            p.context(self.gh, 'owner/repo', SHA, 123, 1, purpose='build-preflight')
        self.gh.job['name'] = 'build-preflight'
        self.assertEqual(p.context(self.gh, 'owner/repo', SHA, 123, 1,
                                   purpose='build-preflight')['head_sha'], SHA)

    def test_build_check_does_not_shadow_release_evidence(self):
        release_gh = EvidenceGitHub()
        release_gh.checks.append(dict(release_gh.check, id=10,
                                      external_id='muxhaven-build-preflight:123:1'))
        self.assertEqual(p.verify(release_gh, self.asc, 'owner/repo', SHA, 9, PREFLIGHT)['source_sha'], SHA)
        self.gh.checks.append(dict(self.gh.check, id=11,
                                   external_id='muxhaven-preflight:123:1'))
        self.assertEqual(self.build_verify()['source_sha'], SHA)

    def test_unresolved_build_check_never_blocks_release_preflight(self):
        self.gh = EvidenceGitHub()
        self.gh.checks = [dict(self.gh.check, id=10, status='in_progress', conclusion=None,
                               external_id='muxhaven-build-preflight:123:1')]
        self.assertEqual(p.run(self.gh, self.asc, 'owner/repo', SHA, 123, 1, PREFLIGHT), 9)
        self.assertEqual(self.gh.check['external_id'], 'muxhaven-preflight:123:1')

    def test_recorded_same_sha_never_starts_a_second_build(self):
        self.gh.state.update(run_id=120, source_ref='refs/heads/release-candidates/120-1')
        self.gh.check['external_id'] = 'muxhaven-build-preflight:120:1'
        self.gh.encode()
        with self.assertRaisesRegex(r.Failure, 'already recorded'):
            self.build_run(expected_source_sha=SHA)
        self.assertFalse(any(method == 'POST' for method, _, _ in self.gh.calls))
        self.assertFalse(any(method == 'POST' for method, _, _ in self.asc.calls))

    def test_recovery_requires_a_starting_check_before_any_write(self):
        self.gh.state.update(start_status='new', build_id=None)
        self.gh.check.update(status='in_progress', conclusion=None)
        self.gh.encode()
        with self.assertRaisesRegex(r.Failure, 'Cloud start is unbound'):
            self.build_run(resume_check_id=9, recover_build_id=BUILD,
                           expected_source_sha=SHA)
        self.assertFalse(any(method == 'POST' for method, _, _ in self.gh.calls))
        self.assertFalse(any(method == 'POST' for method, _, _ in self.asc.calls))


if __name__ == '__main__':
    unittest.main()
