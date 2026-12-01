#!/usr/bin/env python3
"""Run native preflight without reserving a release version; verify service evidence."""
import argparse
from collections import Counter
import copy
from datetime import datetime
import json
import os
import re
import time
import urllib.parse

import release as r

NAME = 'release-native-preflight'
MARKER = '<!-- muxhaven-preflight:'
PORTABLE_STEP = 'Run portable release suites'


def timestamp(value):
    try:
        result = datetime.fromisoformat(value.replace('Z', '+00:00'))
    except (AttributeError, TypeError, ValueError):
        raise r.Failure('Missing or invalid preflight timestamp') from None
    r.require(result.tzinfo is not None, 'Preflight timestamp requires a timezone')
    return result


def records(gh, path, key):
    found, total = [], None
    for page in range(1, 21):
        payload = gh.send('GET', path + ('&' if '?' in path else '?') + f'per_page=100&page={page}')
        count, batch = payload.get('total_count'), payload.get(key)
        r.require(type(count) is int and count >= 0 and isinstance(batch, list)
                  and (total is None or total == count), 'Incomplete or changing GitHub preflight evidence')
        total = count
        r.require(len(batch) == min(100, max(0, total - len(found))), 'Incomplete GitHub preflight page')
        r.require(all(isinstance(item, dict) for item in batch), 'Invalid GitHub preflight record')
        found.extend(batch)
        if len(found) == total:
            return found
    raise r.Failure('Preflight evidence pagination limit reached')


def external_prefix(purpose):
    r.require(purpose in ('release', 'build-preflight'), 'Invalid preflight purpose')
    return 'muxhaven-build-preflight' if purpose == 'build-preflight' else 'muxhaven-preflight'


def external_id(purpose, run_id, attempt):
    return f'{external_prefix(purpose)}:{run_id}:{attempt}'


def context(gh, repository, sha, run_id, attempt, *, purpose='release'):
    r.require(purpose in ('release', 'build-preflight'), 'Invalid preflight purpose')
    r.require(isinstance(repository, str) and r.REPO.fullmatch(repository)
              and isinstance(sha, str) and r.SHA.fullmatch(sha), 'Invalid preflight repository or source SHA')
    r.require(type(run_id) is int and run_id > 0 and type(attempt) is int and attempt > 0,
              'Invalid preflight run/attempt')
    base = f'/repos/{repository}/actions/runs/{run_id}'
    run = gh.send('GET', base)
    r.require(run.get('id') == run_id and run.get('run_attempt') == attempt
              and run.get('head_sha') == sha and run.get('event') == 'workflow_dispatch'
              and run.get('path') == '.github/workflows/release.yml' and run.get('head_branch') == 'main'
              and (run.get('head_repository') or {}).get('full_name', '').lower() == repository.lower(),
              'Preflight must belong to this repository main and the exact source/run attempt')
    for observation in range(11):
        jobs = records(gh, base + f'/attempts/{attempt}/jobs', 'jobs')
        jobs = [job for job in jobs if job.get('name') == purpose]
        r.require(len(jobs) == 1 and jobs[0].get('run_id') == run_id and jobs[0].get('run_attempt') == attempt,
                  'Preflight job belongs to another run attempt')
        steps = [step for step in jobs[0].get('steps', []) if step.get('name') == PORTABLE_STEP]
        r.require(len(steps) == 1, 'Portable release suites have not succeeded in this attempt')
        step = steps[0]
        if step.get('status') == 'completed' and step.get('conclusion') == 'success':
            break
        r.require(step.get('status') in ('queued', 'in_progress') and step.get('conclusion') is None
                  and observation < 10, 'Portable release suites have not succeeded in this attempt')
        time.sleep(2)
    comparison = gh.send('GET', f'/repos/{repository}/compare/{sha}...main')
    r.require(comparison.get('status') in ('ahead', 'identical'), 'Tested source is no longer an ancestor of main')
    return run


def parse(check):
    summary = (check.get('output') or {}).get('summary', '')
    r.require(isinstance(summary, str) and len(summary) <= 16384 and summary.count(MARKER) == 1,
              'Missing native preflight receipt')
    try:
        state = json.loads(summary.split(MARKER, 1)[1].split(' -->', 1)[0])
    except (ValueError, TypeError):
        raise r.Failure('Invalid native preflight receipt') from None
    r.require(isinstance(state, dict) and type(state.get('schema')) is int and state['schema'] == 1,
              'Invalid native preflight schema')
    state.setdefault('purpose', 'release')
    r.require(state['purpose'] in ('release', 'build-preflight'), 'Invalid native preflight purpose')
    if state.get('check_id') == 0:
        state['check_id'] = check.get('id')
    r.require(type(state.get('check_id')) is int and check.get('id') == state['check_id']
              and check.get('name') == NAME and check.get('head_sha') == state.get('source_sha')
              and (check.get('app') or {}).get('slug') == 'github-actions'
              and check.get('external_id') == external_id(state['purpose'], state.get('run_id'),
                                                          state.get('run_attempt')),
              'Native preflight check identity mismatch')
    r.require(state.get('source_ref') == f"refs/heads/release-candidates/{state.get('run_id')}-{state.get('run_attempt')}"
              and r.resource_id(state.get('workflow_id'))
              and state.get('start_status') in ('new', 'starting', 'started'), 'Invalid preflight source/workflow')
    return state


def checks(gh, repository, sha):
    return records(gh, f'/repos/{repository}/commits/{sha}/check-runs?check_name={NAME}&filter=all', 'check_runs')


def check_source(gh, state):
    ref = state['source_ref'].removeprefix('refs/')
    value = gh.send('GET', f"/repos/{state['repository']}/git/ref/{ref}")['object']
    r.require(value.get('type') == 'commit' and value.get('sha') == state['source_sha'],
              'Preflight candidate branch moved or disappeared')


def completed_build(asc, state):
    r.require(state.get('start_status') == 'started' and r.resource_id(state.get('build_id'))
              and state.get('expected_actions') == ['BUILD'], 'Native preflight has no bound BUILD result')
    build = r.read_build(asc, state['build_id'])
    r.verify_build(build, state, require_sha=True)
    attrs = build.get('attributes', {})
    r.require(attrs.get('executionProgress') == 'COMPLETE' and attrs.get('completionStatus') == 'SUCCEEDED',
              'Native preflight Cloud build has not succeeded')
    actions = list(asc.pages(f"/v1/ciBuildRuns/{state['build_id']}/actions?limit=200"))
    actual = []
    for action in actions:
        attrs = action.get('attributes', {})
        r.require(attrs.get('isRequiredToPass') is True and attrs.get('executionProgress') == 'COMPLETE'
                  and attrs.get('completionStatus') == 'SUCCEEDED', 'Native preflight action failed, skipped, or optional')
        actual.append(attrs.get('actionType'))
    r.require(Counter(actual) == Counter(['BUILD']), 'Native preflight requires exactly one successful BUILD action')
    return build


def candidate_reference(gh, asc, state, *, timeout=180, clock=time.monotonic, sleep=time.sleep):
    """Allow only a new, absent SCM index entry to settle; never accept a moved ref."""
    deadline = clock() + timeout
    while clock() < deadline:
        check_source(gh, state)
        reference = r.cloud_reference(asc, state, allow_missing=True)
        if reference is not None:
            return reference
        print('Awaiting candidate branch in the Cloud source index', flush=True)
        sleep(min(10, max(0, deadline - clock())))
    raise r.Failure('Cloud candidate source did not index in time; resume the original preflight check')


RECEIPT_IDENTITY = ('schema', 'repository', 'source_sha', 'run_id', 'run_attempt',
                    'workflow_id', 'source_ref', 'purpose', 'expected_actions', 'check_id')


def _active_check(check):
    return check.get('status') == 'in_progress' and check.get('conclusion') is None


def _successful_check(check):
    return check.get('status') == 'completed' and check.get('conclusion') == 'success'


def _replaced_receipt(saved, state, previous):
    """Only the exact pre-binding receipt written by this run may be stale."""
    return (saved.get('start_status') in ('new', 'starting')
            and saved.get('build_id') is None
            and all(saved.get(key) == state.get(key) for key in RECEIPT_IDENTITY)
            and any(saved == prior for prior in previous))


def _bound_receipt(check, state):
    return json.dumps(parse(check), sort_keys=True) == json.dumps(state, sort_keys=True)


def settle_source(gh, asc, state, *, previous=(), timeout=180, clock=time.monotonic,
                  sleep=time.sleep):
    """Wait for the exact bound receipt before reading the build's source metadata."""
    deadline = clock() + timeout
    while clock() < deadline:
        check_source(gh, state)
        check = gh.send('GET', f"/repos/{state['repository']}/check-runs/{state['check_id']}")
        saved = parse(check)
        if saved != state:
            r.require(_active_check(check),
                      'Preflight check was cancelled or revoked while source metadata was settling')
            r.require(_replaced_receipt(saved, state, previous),
                      'Preflight receipt changed while source metadata was settling')
            print('Awaiting exact preflight receipt after Cloud build binding', flush=True)
            sleep(min(10, max(0, deadline - clock())))
            continue
        r.require(_active_check(check) or _successful_check(check),
                  'Preflight check was cancelled or revoked while source metadata was settling')
        if r.source_metadata_matches(r.read_build(asc, state['build_id']), state):
            check_source(gh, state)
            return
        print('Awaiting exact candidate SHA in provisional Cloud metadata', flush=True)
        sleep(min(10, max(0, deadline - clock())))
    raise r.Failure('Preflight source metadata did not settle; resume its bound check/build')


def verify(gh, asc, repository, sha, check_id, workflow_id, *, purpose='release'):
    return _verify(gh, asc, repository, sha, check_id, workflow_id,
                   require_success=True, purpose=purpose)


def _verify(gh, asc, repository, sha, check_id, workflow_id, *, require_success, purpose='release'):
    r.require(type(check_id) is int and check_id > 0 and r.resource_id(workflow_id),
              'A successful native preflight check and configured workflow are required')
    check = gh.send('GET', f'/repos/{repository}/check-runs/{check_id}')
    state = parse(check)
    r.require(state.get('repository') == repository and state.get('source_sha') == sha
              and state.get('workflow_id') == workflow_id, 'Preflight receipt belongs to another source or workflow')
    r.require(state['purpose'] == purpose, 'Preflight receipt belongs to another dispatch purpose')
    run = context(gh, repository, sha, state['run_id'], state['run_attempt'], purpose=purpose)
    prefix = external_prefix(purpose) + ':'
    latest = [item for item in checks(gh, repository, sha)
              if item.get('name') == NAME and item.get('head_sha') == sha
              and (item.get('app') or {}).get('slug') == 'github-actions'
              and isinstance(item.get('external_id'), str)
              and item['external_id'].startswith(prefix)]
    r.require(latest and all(type(item.get('id')) is int for item in latest)
              and max(item['id'] for item in latest) == check_id, 'A newer native preflight exists for this source')
    r.require((check.get('status') == 'completed' and check.get('conclusion') == 'success') if require_success
              else check.get('status') == 'in_progress' and check.get('conclusion') is None,
              'Native preflight check has not succeeded')
    r.require(timestamp(check.get('started_at')) >= timestamp(run.get('run_started_at')),
              'Native preflight predates this run attempt')
    check_source(gh, state)
    r.validate_workflow(asc.send('GET', f'/v1/ciWorkflows/{workflow_id}?include=xcodeVersion'), workflow_id, preflight=True)
    r.require(r.cloud_reference(asc, state) == state.get('source_ref_id'), 'Cloud preflight source reference changed')
    build = completed_build(asc, state)
    r.require(timestamp(build['attributes'].get('createdDate')) >= timestamp(check.get('started_at')),
              'Cloud result predates this preflight request')
    return state


def save(gh, state, *, conclusion=None):
    body = {'status': 'completed' if conclusion else 'in_progress',
            'output': {'title': 'Native release preflight',
                       'summary': MARKER + json.dumps(state, sort_keys=True, separators=(',', ':')) + ' -->'}}
    if conclusion:
        body['conclusion'] = conclusion
    gh.send('PATCH', f"/repos/{state['repository']}/check-runs/{state['check_id']}", body)


def run(gh, asc, repository, sha, run_id, attempt, workflow_id, *, resume_check_id=None,
        recover_build_id=None, purpose='release', expected_source_sha=None):
    r.require(purpose in ('release', 'build-preflight'), 'Invalid preflight purpose')
    r.require(expected_source_sha is None or (isinstance(expected_source_sha, str)
              and r.SHA.fullmatch(expected_source_sha)), 'Invalid expected source SHA')
    r.require(expected_source_sha is None or expected_source_sha == sha,
              'Expected source SHA differs from the dispatch source')
    r.require(purpose != 'build-preflight' or expected_source_sha,
              'Build preflight requires its exact expected source SHA')
    context(gh, repository, sha, run_id, attempt, purpose=purpose)
    r.require(r.resource_id(workflow_id), 'Missing or invalid Xcode Cloud preflight workflow ID')
    r.require(not recover_build_id or resume_check_id, 'Build recovery requires its original preflight check ID')
    r.validate_workflow(asc.send('GET', f'/v1/ciWorkflows/{workflow_id}?include=xcodeVersion'), workflow_id, preflight=True)
    existing = [item for item in checks(gh, repository, sha)
                if isinstance(item.get('external_id'), str)
                and item['external_id'].startswith(external_prefix(purpose) + ':')]
    if resume_check_id:
        state = parse(gh.send('GET', f'/repos/{repository}/check-runs/{resume_check_id}'))
        r.require(state['repository'] == repository and state['workflow_id'] == workflow_id
                  and state['purpose'] == purpose,
                  'Recovered preflight belongs to another source, workflow or dispatch purpose')
        r.require(expected_source_sha is None or state['source_sha'] == expected_source_sha,
                  'Recovered preflight source differs from expected_source_sha')
        sha = state['source_sha']
        context(gh, repository, sha, state['run_id'], state['run_attempt'], purpose=purpose)
    else:
        owned = [item for item in existing if item.get('external_id') == external_id(purpose, run_id, attempt)]
        r.require(len(owned) <= 1, 'Ambiguous native preflight checks')
        foreign = [item for item in existing
                   if item.get('external_id') != external_id(purpose, run_id, attempt)]
        r.require(purpose != 'build-preflight' or not foreign,
                  'A nonpublishing preflight is already recorded for this source; resume its check instead')
        if owned:
            state = parse(owned[0])
            r.require(state['purpose'] == purpose,
                      'This run attempt already started another dispatch purpose')
            r.require(expected_source_sha is None or state['source_sha'] == expected_source_sha,
                      'Existing preflight source differs from expected_source_sha')
        else:
            r.require(all(item.get('status') == 'completed' for item in existing),
                      'An earlier native preflight is unresolved; inspect its check/build before starting another')
            state = dict(schema=1, repository=repository, source_sha=sha, run_id=run_id, run_attempt=attempt,
                         workflow_id=workflow_id, source_ref=f'refs/heads/release-candidates/{run_id}-{attempt}',
                         purpose=purpose, start_status='new', build_id=None,
                         expected_actions=['BUILD'], check_id=0)
            check = gh.send('POST', f'/repos/{repository}/check-runs', {
                'name': NAME, 'head_sha': sha, 'external_id': external_id(purpose, run_id, attempt),
                'status': 'in_progress', 'output': {'title': 'Native release preflight',
                    'summary': MARKER + json.dumps(state, sort_keys=True, separators=(',', ':')) + ' -->'}})
            r.require(type(check.get('id')) is int and check['id'] > 0, 'Missing preflight check ID')
            state['check_id'] = check['id']
            print(f"Native preflight check {state['check_id']} source {sha}", flush=True)
            save(gh, state)
    if recover_build_id:
        r.require(state['start_status'] == 'starting',
                  'Build recovery requires a preflight check whose Cloud start is unbound')
    previous = []
    if state['start_status'] == 'new':
        previous.append(copy.deepcopy(state))
        try:
            check_source(gh, state)
        except r.APIError as error:
            if error.status != 404:
                raise
            gh.send('POST', f'/repos/{repository}/git/refs', {'ref': state['source_ref'], 'sha': sha})
            check_source(gh, state)
        state['source_ref_id'] = candidate_reference(gh, asc, state)
        state['start_status'] = 'starting'
        save(gh, state)  # Durable intent precedes the non-idempotent, paid Cloud POST.
        previous.append(copy.deepcopy(state))
        build = asc.send('POST', '/v1/ciBuildRuns', {'data': {'type': 'ciBuildRuns', 'attributes': {'clean': True},
            'relationships': {'workflow': {'data': {'type': 'ciWorkflows', 'id': workflow_id}},
                              'sourceBranchOrTag': {'data': {'type': 'scmGitReferences', 'id': state['source_ref_id']}}}}})['data']
        r.require(r.resource_id(build.get('id')), 'Cloud start has no build ID; inspect Cloud before recovery')
        state.update(build_id=build['id'], start_status='started')
        print('Native preflight Cloud build ' + state['build_id'], flush=True)
        save(gh, state)
    elif state['start_status'] == 'starting':
        r.require(r.resource_id(recover_build_id), 'Cloud start outcome is unknown; recover this check with the exact build ID')
        previous.append(copy.deepcopy(state))
        candidate = dict(state, build_id=recover_build_id)
        r.source_metadata_matches(r.read_build(asc, recover_build_id), candidate)
        state.update(build_id=recover_build_id, start_status='started')
        save(gh, state)
    else:
        r.require(not recover_build_id, 'This check already has a bound Cloud build')
    check_source(gh, state)
    # A stale/revoked receipt or unverified metadata is recoverable. Never
    # reinterpret it as a Cloud result or write a terminal conclusion for it.
    settle_source(gh, asc, state, previous=previous)
    try:
        r.wait_for_build(asc, state.copy())  # Keep the waiter's cloud_succeeded flag out of the receipt.
    except r.Failure:
        # Only a conclusive terminal build frees the next attempt. An unknown
        # connection/start/timeout keeps the check active for explicit recovery.
        try:
            build = r.read_build(asc, state['build_id'])
        except r.Failure:
            raise r.Failure('Native preflight outcome remains unknown; original check/build preserved') from None
        attrs = build.get('attributes', {})
        if (attrs.get('executionProgress') == 'COMPLETE'
                and attrs.get('completionStatus') in ('FAILED', 'ERRORED', 'CANCELED')):
            ref_id = state.get('source_ref_id')
            r.require(isinstance(ref_id, str) and ref_id, 'Native preflight has no bound Cloud source reference')
            r.verify_build(build, state, require_sha=True)
            current = gh.send('GET', f"/repos/{repository}/check-runs/{state['check_id']}")
            r.require(_active_check(current) and _bound_receipt(current, state),
                      'Preflight check was cancelled or revoked before its Cloud failure was recorded')
            save(gh, state, conclusion='failure')
        raise
    current = gh.send('GET', f"/repos/{repository}/check-runs/{state['check_id']}")
    if _successful_check(current):
        verify(gh, asc, repository, sha, state['check_id'], workflow_id, purpose=purpose)
        return state['check_id']
    r.require(_active_check(current),
              'Preflight check was cancelled or revoked before success was recorded')
    _verify(gh, asc, repository, sha, state['check_id'], workflow_id,
            require_success=False, purpose=purpose)
    current = gh.send('GET', f"/repos/{repository}/check-runs/{state['check_id']}")
    r.require(_active_check(current) and _bound_receipt(current, state),
              'Preflight check was cancelled or revoked before success was recorded')
    save(gh, state, conclusion='success')
    verify(gh, asc, repository, sha, state['check_id'], workflow_id, purpose=purpose)
    return state['check_id']


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--resume-check-id', type=int)
    parser.add_argument('--recover-build-id')
    parser.add_argument('--purpose', choices=('release', 'build-preflight'), default='release')
    parser.add_argument('--expected-source-sha')
    args = parser.parse_args()
    try:
        gh = r.JsonAPI('https://api.github.com', lambda: r.required_env('GITHUB_TOKEN'), 'GitHub')
        asc = r.JsonAPI('https://api.appstoreconnect.apple.com', r.asc_token, 'App Store Connect')
        check_id = run(gh, asc, r.required_env('GITHUB_REPOSITORY'), r.required_env('GITHUB_SHA'),
                       int(r.required_env('GITHUB_RUN_ID')), int(r.required_env('GITHUB_RUN_ATTEMPT')),
                       r.required_env('XCODE_CLOUD_PREFLIGHT_WORKFLOW_ID'),
                       resume_check_id=args.resume_check_id, recover_build_id=args.recover_build_id,
                       purpose=args.purpose, expected_source_sha=args.expected_source_sha)
        if os.environ.get('GITHUB_OUTPUT'):
            state = parse(gh.send('GET', f"/repos/{r.required_env('GITHUB_REPOSITORY')}/check-runs/{check_id}"))
            with open(os.environ['GITHUB_OUTPUT'], 'a') as output:
                output.write(f"check_id={check_id}\nsource_sha={state['source_sha']}\n")
        print(f'Native release preflight succeeded: check {check_id}; no version reserved', flush=True)
        return 0
    except r.Failure as error:
        print('Native preflight stopped: ' + str(error) + '; no release version reserved', flush=True)
        return 1
    except (OSError, ValueError, KeyError, TypeError):
        print('Native preflight stopped: invalid local configuration or API response; no release version reserved', flush=True)
        return 1


if __name__ == '__main__':
    raise SystemExit(main())
