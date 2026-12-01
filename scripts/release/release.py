#!/usr/bin/env python3
"""Reserve v0.1.x, orchestrate Xcode Cloud, verify bytes, and publish last.

Requires Python 3.9+ and OpenSSL. Native builds/signing run only in Xcode Cloud.
The GitHub draft stores the durable reservation, including ambiguous POST intent.
"""
import argparse
import base64
import collections
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid

if __name__ == '__main__':
    sys.modules['release'] = sys.modules[__name__]

TAG = re.compile(r'v0\.1\.(0|[1-9][0-9]*)', re.ASCII)
SHA = re.compile(r'[0-9a-f]{40}', re.ASCII)
REPO = re.compile(r'[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+', re.ASCII)
TEAM = 'XD63JV858G'
MAX_DMG = 2 * 1024 ** 3
MAX_JSON = 2 * 1024 ** 2
# v0.1.20 is the highest archived published release; never reuse archived versions.
VERSION_FLOOR = 20
MARKER = '<!-- muxhaven-release-reservation:'
AUTOMATIC = ('branchStartCondition', 'tagStartCondition', 'pullRequestStartCondition', 'scheduledStartCondition')
CORE_STATE = ('schema', 'repository', 'tag', 'version', 'source_sha', 'workflow_id', 'release_id',
              'preflight_check_id', 'preflight_workflow_id')
ASSET_HOSTS = {'api.github.com', 'release-assets.githubusercontent.com', 'objects.githubusercontent.com'}


class Failure(Exception):
    """A bounded, nonsecret explanation suitable for CI logs."""


class APIError(Failure):
    def __init__(self, service, method, status):
        self.status = status
        super().__init__(f'{method} {service} returned HTTP {status}')


def require(condition, message):
    if not condition:
        raise Failure(message)


def resource_id(value):
    try:
        return isinstance(value, str) and str(uuid.UUID(value)) == value.lower()
    except (ValueError, AttributeError):
        return False


def version_for_tag(tag):
    require(isinstance(tag, str) and TAG.fullmatch(tag), 'Release tag must be canonical v0.1.x')
    return tag[1:]


def next_tag(releases):
    patches = [int(TAG.fullmatch(item.get('tag_name', '')).group(1)) for item in releases
               if item.get('draft') is False and item.get('prerelease') is False
               and isinstance(item.get('tag_name'), str) and TAG.fullmatch(item['tag_name'])]
    return 'v0.1.' + str(max(patches + [VERSION_FLOOR]) + 1)


def checked_url(origin, path):
    require(isinstance(path, str) and len(path) <= 16384 and
            all(32 < ord(char) < 127 for char in path) and '\\' not in path,
            'Unsafe API destination')
    url = origin + path if path.startswith('/') else path
    parsed = urllib.parse.urlsplit(url)
    require(parsed.scheme == 'https' and parsed.netloc == urllib.parse.urlsplit(origin).netloc
            and not parsed.username and not parsed.password and not parsed.fragment,
            'API pagination must stay on the authenticated API origin')
    return url


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


class JsonAPI:
    def __init__(self, origin, token_provider, service):
        self.origin, self.token_provider, self.service = origin, token_provider, service
        # Do not inherit proxy credentials, cookies, or implicit redirect behavior.
        self.opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())

    def _exchange(self, url, method, headers, body, limit, sink=None):
        request = urllib.request.Request(url, data=body, headers=headers, method=method)
        deadline = time.monotonic() + (1800 if sink is not None else 120)
        try:
            try:
                response = self.opener.open(request, timeout=60)
            except urllib.error.HTTPError as error:
                response = error
            with response:
                status, response_headers = response.code, dict(response.headers)
                if status != 200 and not 200 <= status < 300:
                    # Error bodies and signed redirect URLs never enter logs.
                    return status, response_headers, b''
                count, chunks = 0, []
                while True:
                    require(time.monotonic() < deadline, 'HTTP transfer time limit reached')
                    chunk = response.read(min(1024 * 1024, limit - count + 1))
                    if not chunk:
                        break
                    count += len(chunk)
                    require(count <= limit, 'HTTP response exceeds byte limit')
                    if sink is None:
                        chunks.append(chunk)
                    else:
                        sink(chunk)
                return status, response_headers, b''.join(chunks)
        except Failure:
            raise
        except (OSError, urllib.error.URLError, http.client.HTTPException, TimeoutError):
            raise Failure(f'{method} {self.service} connection failed; mutation outcome may be unknown') from None

    def page(self, path):
        return self._json('GET', path)

    def send(self, method, path, body=None):
        return self._json(method, path, body)[0]

    def _json(self, method, path, body=None):
        url = checked_url(self.origin, path)
        payload = None if body is None else json.dumps(body, separators=(',', ':')).encode()
        attempts = 3 if method == 'GET' else 1
        for attempt in range(attempts):
            if attempt:
                time.sleep(5 * attempt)
            headers = {'Authorization': 'Bearer ' + self.token_provider(), 'Accept': 'application/json',
                       'Accept-Encoding': 'identity', 'Content-Type': 'application/json',
                       'User-Agent': 'MuxHaven-Release-CI'}
            if self.service == 'GitHub':
                headers['X-GitHub-Api-Version'] = '2022-11-28'
            try:
                status, response_headers, data = self._exchange(url, method, headers, payload, MAX_JSON)
            except Failure:
                if attempt + 1 == attempts:
                    raise
                continue
            if 200 <= status < 300:
                if method == 'DELETE' and status == 204 and not data:
                    return None, ''
                try:
                    return json.loads(data), response_headers.get('Link', response_headers.get('link', ''))
                except (ValueError, UnicodeDecodeError):
                    raise Failure(f'{self.service} returned invalid JSON') from None
            if (status < 500 and status != 429) or attempt + 1 == attempts:
                raise APIError(self.service, method, status)
        raise Failure(f'{method} {self.service} unavailable')

    def pages(self, path):
        seen = set()
        while path:
            url = checked_url(self.origin, path)
            require(url not in seen and len(seen) < 100, 'API pagination cycle or page limit reached')
            seen.add(url)
            payload, link = self.page(path)
            if isinstance(payload, dict):
                data = payload.get('data')
                path = payload.get('links', {}).get('next')
            else:
                data = payload
                next_links = re.findall(r'<([^>]+)>;\s*rel="next"', link)
                require(len(next_links) <= 1, 'API returned ambiguous next page')
                path = next_links[0] if next_links else None
            require(isinstance(data, list), 'API list response is invalid')
            yield from data

    def download_asset(self, repository, asset, limit, sink=None):
        require(self.origin == 'https://api.github.com' and REPO.fullmatch(repository), 'Invalid asset API origin')
        require(type(asset.get('id')) is int and asset['id'] > 0, 'Invalid release asset ID')
        url = self.origin + f"/repos/{repository}/releases/assets/{asset['id']}"
        for redirects in range(4):
            require(isinstance(url, str) and len(url) <= 16384 and '\\' not in url
                    and all(32 < ord(c) < 127 for c in url), 'Unsafe asset destination')
            parsed = urllib.parse.urlsplit(url)
            require(parsed.scheme == 'https' and parsed.hostname in ASSET_HOSTS
                    and parsed.port in (None, 443) and not parsed.username and not parsed.password
                    and not parsed.fragment, 'Asset redirect is outside GitHub download hosts')
            headers = {'Accept': 'application/octet-stream', 'Accept-Encoding': 'identity',
                       'User-Agent': 'MuxHaven-Release-CI'}
            # The bearer token is used only on the initial, fixed asset API endpoint.
            if redirects == 0:
                headers['Authorization'] = 'Bearer ' + self.token_provider()
                headers['X-GitHub-Api-Version'] = '2022-11-28'
            status, response_headers, data = self._exchange(url, 'GET', headers, None, limit, sink)
            if status == 200:
                return data
            require(status in (301, 302, 303, 307, 308), 'Release asset download failed')
            location = response_headers.get('Location', response_headers.get('location'))
            require(isinstance(location, str) and all(32 < ord(c) < 127 for c in location)
                    and '\\' not in location, 'Unsafe asset redirect')
            url = urllib.parse.urljoin(url, location)
        raise Failure('Release asset redirect limit reached')

    def digest_asset(self, repository, asset, size):
        digest, count = hashlib.sha256(), 0
        def consume(chunk):
            nonlocal count
            count += len(chunk)
            digest.update(chunk)
        self.download_asset(repository, asset, size, sink=consume)
        return count, digest.hexdigest()


def tag_sha(gh, repository, tag):
    version_for_tag(tag)
    try:
        obj = gh.send('GET', f'/repos/{repository}/git/ref/tags/{tag}')['object']
    except APIError as error:
        if error.status == 404:
            return None
        raise
    seen = set()
    for _ in range(5):
        sha = obj.get('sha')
        require(isinstance(sha, str) and SHA.fullmatch(sha) and sha not in seen, 'Invalid or cyclic Git tag')
        seen.add(sha)
        if obj.get('type') == 'commit':
            return sha
        require(obj.get('type') == 'tag', 'Release tag does not refer to a commit')
        obj = gh.send('GET', f'/repos/{repository}/git/tags/{sha}')['object']
    raise Failure('Release tag nesting limit reached')


def reservation_body(state):
    durable = {key: value for key, value in state.items() if key != 'cloud_succeeded'}
    return ('MuxHaven ' + state['version'] + '\n\n'
            'macOS 26.0 or newer, Apple Silicon (arm64). Drag MuxHaven to Applications. '
            'Before replacing an existing installation, end active sessions and fully stop '
            'the background Host; quitting the window alone does not stop it.\n\n' +
            MARKER + json.dumps(durable, sort_keys=True, separators=(',', ':')) + ' -->\n')


def parse_reservation(release):
    body = release.get('body') or ''
    require(isinstance(body, str) and body.count(MARKER) == 1, 'Existing draft is not a release CI reservation')
    try:
        raw, remainder = body.split(MARKER, 1)[1].split(' -->', 1)
        state = json.loads(raw)
    except (ValueError, TypeError):
        raise Failure('Invalid release reservation metadata') from None
    require(isinstance(state, dict), 'Invalid release reservation metadata')
    # A POST may have created the draft before its response/ID-binding PATCH
    # reached Tokyo. The draft's own server ID safely completes that reservation.
    if state.get('release_id') == 0:
        state['release_id'] = release.get('id')
    validate_state(state)
    return state


def validate_state(state):
    require(type(state.get('schema')) is int and state['schema'] in (1, 2), 'Invalid release state schema')
    if state['schema'] == 2:
        require(type(state.get('preflight_check_id')) is int and state['preflight_check_id'] > 0
                and resource_id(state.get('preflight_workflow_id')), 'Missing release preflight identity')
    require(isinstance(state.get('repository'), str) and REPO.fullmatch(state['repository']), 'Invalid repository')
    require(state.get('version') == version_for_tag(state.get('tag')), 'Release state version mismatch')
    require(isinstance(state.get('source_sha'), str) and SHA.fullmatch(state['source_sha']), 'Source must be a full lowercase commit SHA')
    require(resource_id(state.get('workflow_id')), 'Invalid Xcode Cloud workflow ID')
    require(type(state.get('release_id')) is int and state['release_id'] > 0, 'Invalid GitHub release ID')
    require(state.get('start_status') in ('new', 'starting', 'started'), 'Invalid release start state')
    require(state.get('build_id') is None or resource_id(state['build_id']), 'Invalid Cloud build ID')
    if state['start_status'] == 'started':
        require(resource_id(state.get('build_id')), 'Started state is missing its Cloud build ID')


def verify_draft(gh, state, allow_untagged=False):
    validate_state(state)
    release = gh.send('GET', f"/repos/{state['repository']}/releases/{state['release_id']}")
    release_tag = release.get('tag_name')
    placeholder = isinstance(release_tag, str) and re.fullmatch(r'untagged-[0-9a-f]{20}', release_tag)
    require(release.get('draft') is True and release.get('prerelease') is False
            and (release_tag == state['tag'] or (allow_untagged and placeholder))
            and release.get('target_commitish') == state['source_sha'],
            'Reserved draft changed or was published outside release CI')
    saved = parse_reservation(release)
    require(all(saved.get(key) == state.get(key) for key in CORE_STATE), 'Reservation identity mismatch')
    require(tag_sha(gh, state['repository'], state['tag']) == state['source_sha'], 'Reserved source tag moved or disappeared')
    return saved


def release_identity(state, draft=True):
    return {'tag_name': state['tag'], 'target_commitish': state['source_sha'],
            'draft': draft, 'prerelease': False}


def persist_reservation(gh, state, allow_untagged=False):
    verify_draft(gh, state, allow_untagged=allow_untagged)
    # GitHub can reset a draft to an untagged placeholder on a body-only PATCH.
    # Always send its tag and target explicitly, including during publication.
    body = dict(release_identity(state), body=reservation_body(state))
    gh.send('PATCH', f"/repos/{state['repository']}/releases/{state['release_id']}", body)
    verify_draft(gh, state)


def _reserve(gh, repository, sha, workflow_id, resume_reserved=False, *, tag=None, preflight=None):
    require(isinstance(repository, str) and REPO.fullmatch(repository), 'Invalid GitHub repository')
    require(isinstance(sha, str) and SHA.fullmatch(sha), 'Source must be a full lowercase commit SHA')
    require(resource_id(workflow_id), 'Invalid Xcode Cloud workflow ID')
    releases = list(gh.pages(f'/repos/{repository}/releases?per_page=100'))
    tag = tag or next_tag(releases)
    version_for_tag(tag)
    matches = []
    for item in releases:
        if item.get('tag_name') == tag:
            matches.append(item)
        elif item.get('draft') is True and MARKER in (item.get('body') or ''):
            # A metadata update can hide an owned draft behind GitHub's
            # untagged placeholder. Detect it before creating a duplicate.
            if parse_reservation(item)['tag'] == tag:
                matches.append(item)
    require(len(matches) <= 1, 'Multiple releases reserve the same version')
    if matches:
        release = matches[0]
        require(release.get('draft') is True and release.get('prerelease') is False,
                'Version is reserved by a conflicting release')
        state = parse_reservation(release)
        require(state['workflow_id'] == workflow_id
                and state['repository'] == repository and state['release_id'] == release.get('id')
                and state['tag'] == tag, 'Draft reservation belongs to a different source or workflow')
        if preflight:
            require(state.get('schema') == 2 and state.get('preflight_check_id') == preflight['check_id']
                    and state.get('preflight_workflow_id') == preflight['workflow_id'],
                    'Existing reservation has different preflight evidence')
        require(resume_reserved or state['source_sha'] == sha,
                'Draft reserves another source SHA; use explicit resume-reserved-release only to build its original source')
        require(release.get('tag_name') == tag or resume_reserved,
                'Owned untagged draft requires explicit resume-reserved-release to repair its release association')
        verify_draft(gh, state, allow_untagged=resume_reserved)
        if release.get('tag_name') != tag:
            persist_reservation(gh, state, allow_untagged=True)
        return state
    require(not resume_reserved, 'No owned next-version draft reservation exists to resume')
    existing_sha = tag_sha(gh, repository, tag)
    require(existing_sha is None or existing_sha == sha, 'Release tag already refers to another source commit')
    if existing_sha is None:
        gh.send('POST', f'/repos/{repository}/git/refs', {'ref': 'refs/tags/' + tag, 'sha': sha})
    state = dict(schema=1, repository=repository, tag=tag, version=version_for_tag(tag),
                 source_sha=sha, workflow_id=workflow_id, release_id=0, start_status='new', build_id=None)
    if preflight:
        state.update(schema=2, preflight_check_id=preflight['check_id'], preflight_workflow_id=preflight['workflow_id'])
    # POST cannot know the generated release ID. Store a provisional marker, then
    # immediately bind the returned ID. A retry can bind an interrupted draft
    # only after its exact source, workflow, tag, and repository all match.
    release = gh.send('POST', f'/repos/{repository}/releases', {
        'tag_name': tag, 'target_commitish': sha, 'name': 'MuxHaven ' + state['version'],
        'draft': True, 'prerelease': False, 'body': reservation_body(state)})
    require(type(release.get('id')) is int and release['id'] > 0, 'GitHub did not return a release ID')
    state['release_id'] = release['id']
    persist_reservation(gh, state)
    return state


def prepare(gh, repository, sha, workflow_id, resume_reserved=False, *, asc=None,
            preflight_check_id=None, preflight_workflow_id=None, reserved_tag=None):
    """The only CLI reservation path: verify native tests before the first write."""
    import preflight
    require(resource_id(workflow_id) and asc is not None, 'Release requires native preflight service verification')
    releases = list(gh.pages(f'/repos/{repository}/releases?per_page=100'))
    if resume_reserved:
        version_for_tag(reserved_tag)
        matches = [parse_reservation(item) for item in releases
                   if item.get('draft') is True and MARKER in (item.get('body') or '')
                   and parse_reservation(item)['tag'] == reserved_tag]
        require(len(matches) == 1, 'Resume requires exactly one owned draft for the explicit reserved tag')
        saved = matches[0]
        require(saved['repository'] == repository and saved['workflow_id'] == workflow_id
                and saved['schema'] == 2, 'Legacy or foreign reservation cannot bypass native preflight')
        verify_draft(gh, saved, allow_untagged=True)
        sha, preflight_check_id = saved['source_sha'], saved['preflight_check_id']
    else:
        require(reserved_tag is None, 'A reserved tag is only valid in explicit resume mode')
    proof = preflight.verify(gh, asc, repository, sha, preflight_check_id, preflight_workflow_id)
    # Check the distribution configuration before reserving a version, too.
    validate_workflow(asc.send('GET', f'/v1/ciWorkflows/{workflow_id}?include=xcodeVersion'), workflow_id)
    if resume_reserved:
        return _reserve(gh, repository, sha, workflow_id, True, tag=reserved_tag, preflight=proof)
    occupied = {item.get('tag_name') for item in releases}
    occupied.update(parse_reservation(item)['tag'] for item in releases if MARKER in (item.get('body') or ''))
    tag = next_tag(releases)
    for _ in range(1000):
        if tag not in occupied and tag_sha(gh, repository, tag) is None:
            return _reserve(gh, repository, sha, workflow_id, tag=tag, preflight=proof)
        tag = 'v0.1.' + str(int(tag.split('.')[-1]) + 1)
    raise Failure('No unoccupied release patch within the selection budget')


def verify_release_preflight(gh, asc, state, workflow_id):
    import preflight
    require(state.get('schema') == 2 and state.get('preflight_workflow_id') == workflow_id,
            'Legacy or changed release preflight is not authorized')
    return preflight.verify(gh, asc, state['repository'], state['source_sha'], state['preflight_check_id'], workflow_id)


def validate_workflow(payload, workflow_id, *, preflight=False):
    data = payload.get('data', {})
    attrs = data.get('attributes', {})
    require(data.get('id') == workflow_id and attrs.get('isEnabled') is True and attrs.get('clean') is True,
            'Xcode Cloud workflow must match the configured ID and enable clean builds')
    require(all(key in attrs and attrs[key] is None for key in AUTOMATIC), 'Cloud release workflow must have no automatic triggers')
    actions = attrs.get('actions')
    require(isinstance(actions, list) and actions, 'Cloud release workflow has no actions')
    scheme = 'MuxHavenRelease'
    require(all(isinstance(action, dict) and action.get('isRequiredToPass') is True
                and action.get('platform') == 'MACOS' and action.get('scheme') == scheme
                and action.get('destination') in (None, 'ANY_MAC')
                and action.get('actionType') in ('ARCHIVE', 'TEST', 'ANALYZE', 'BUILD') for action in actions),
            'Every Cloud action must be required, macOS, and use MuxHavenRelease')
    required = [action['actionType'] for action in actions]
    require(required == ['BUILD'] if preflight else required.count('ARCHIVE') == 1,
            'Cloud requires exactly one required preflight Build or distribution Archive action')
    version_id = data.get('relationships', {}).get('xcodeVersion', {}).get('data', {}).get('id')
    versions = [item for item in payload.get('included', [])
                if item.get('type') == 'ciXcodeVersions' and item.get('id') == version_id]
    require(len(versions) == 1, 'Cloud workflow does not resolve its pinned Xcode version')
    version = versions[0].get('attributes', {})
    require((version.get('version') == '26.3' and version.get('name') in ('Xcode 26.3', '26.3'))
            or (version.get('version') == '17C529' and version.get('name') == 'Xcode 26.3'),
            'Cloud release workflow must pin Xcode 26.3 (17C529)')
    return required


def cloud_reference(asc, state, *, allow_missing=False):
    repository_data = asc.send('GET', f"/v1/ciWorkflows/{state['workflow_id']}/repository")['data']
    repository = repository_data['id']
    require(isinstance(repository, str) and re.fullmatch(r'[A-Za-z0-9-]+', repository), 'Invalid Cloud repository ID')
    references = named = canonical = deleted = unknown_status = 0
    matches = []
    source_ref = state.get('source_ref', 'refs/tags/' + state.get('tag', ''))
    for item in asc.pages(f'/v1/scmRepositories/{repository}/gitReferences?limit=200'):
        references += 1
        attrs = item.get('attributes', {})
        named += attrs.get('name') == source_ref.rsplit('/', 1)[-1]
        if attrs.get('canonicalName') != source_ref:
            continue
        canonical += 1
        if attrs.get('isDeleted') is False:
            matches.append(item)
        elif attrs.get('isDeleted') is True:
            deleted += 1
        else:
            unknown_status += 1
    if len(matches) != 1:
        attrs = repository_data.get('attributes', {})
        owner, name = attrs.get('ownerName'), attrs.get('repositoryName')
        identity = ('match' if (owner + '/' + name).lower() == state['repository'].lower() else 'mismatch') \
            if isinstance(owner, str) and isinstance(name, str) else 'unknown'
        if allow_missing and canonical == 0 and named == 0 and identity == 'match':
            return None
        # Counts distinguish a stale index from a rejected reference without
        # exposing private branch names, arbitrary provider strings, or payloads.
        raise Failure('Xcode Cloud reserved tag is not uniquely active; '
                      f'repository={repository[:64]}, identity={identity}, references={references}, '
                      f'named={named}, canonical={canonical}, active={len(matches)}, '
                      f'deleted={deleted}, unknown_status={unknown_status}')
    require(isinstance(matches[0].get('id'), str) and re.fullmatch(r'[A-Za-z0-9-]+', matches[0]['id']), 'Invalid Cloud source reference')
    return matches[0]['id']


def verify_build_identity(build, state):
    require(build.get('id') == state['build_id'], 'Cloud returned the wrong build ID')
    relationships = build.get('relationships', {})
    require(relationships.get('workflow', {}).get('data', {}).get('id') == state['workflow_id'], 'Cloud build belongs to a different workflow')
    require(relationships.get('sourceBranchOrTag', {}).get('data', {}).get('id') == state.get('source_ref_id'),
            'Cloud build used a different source reference')


def verify_build(build, state, require_sha=False):
    verify_build_identity(build, state)
    commit = build.get('attributes', {}).get('sourceCommit') or {}
    sha = commit.get('commitSha')
    require(sha == state['source_sha'] if require_sha else sha in (None, state['source_sha']),
            'Cloud build source SHA differs from the reserved source')


def read_build(asc, build_id):
    # Linkage data is not guaranteed unless these relationships are included.
    return asc.send('GET', '/v1/ciBuildRuns/' + build_id + '?include=workflow,sourceBranchOrTag')['data']


def source_metadata_matches(build, state):
    """A provisional SHA is unverified, never evidence of the built source."""
    verify_build_identity(build, state)
    attrs = build.get('attributes', {})
    commit = attrs.get('sourceCommit') or {}
    require(isinstance(commit, dict), 'Cloud source metadata is invalid')
    sha = commit.get('commitSha')
    if sha == state['source_sha']:
        return True
    require(attrs.get('executionProgress') in ('PENDING', 'RUNNING') and attrs.get('completionStatus') is None,
            'Cloud build source SHA differs from the reserved source in terminal metadata')
    require(sha is None or (isinstance(sha, str) and (sha == '' or SHA.fullmatch(sha))),
            'Cloud source metadata SHA is invalid')
    return False


def settle_source_metadata(gh, asc, state, *, timeout=180, poll=10, clock=time.monotonic,
                           sleep=time.sleep, initial_build=None):
    """Read only the bound build until its provisional commit metadata settles."""
    require(0 < timeout <= 180 and 0 < poll <= 10, 'Invalid Cloud source metadata polling budget')
    deadline, announced = clock() + timeout, False
    while True:
        require(clock() < deadline, 'Cloud source metadata did not settle within the polling budget; bound build preserved')
        build = initial_build if initial_build is not None else read_build(asc, state['build_id'])
        initial_build = None
        verify_build_identity(build, state)  # Wrong workflow/ref/ID never gets a grace period.
        saved = verify_draft(gh, state)
        require(saved.get('start_status') == 'started' and
                all(saved.get(key) == state.get(key) for key in ('build_id', 'source_ref_id', 'expected_actions')),
                'Bound Cloud build reservation changed during metadata settling')
        matches = source_metadata_matches(build, state)
        require(clock() < deadline, 'Cloud source metadata did not settle within the polling budget; bound build preserved')
        if matches:
            verify_build(build, state, require_sha=True)
            return build
        if not announced:
            print('Awaiting exact reserved source SHA in provisional Cloud metadata', flush=True)
            announced = True
        sleep(min(poll, max(0, deadline - clock())))


def clear_failed_build_assets(gh, state):
    """Explicit failed-build recovery only; interrupted cleanup is resumable.

    The caller has verified a completed unsuccessful Cloud build at the reserved
    SHA/workflow/ref. Keep that build reservation until cleanup fully completes.
    """
    repository = state['repository']
    assets = list(gh.pages(f"/repos/{repository}/releases/{state['release_id']}/assets?per_page=100"))
    allowed = {f"MuxHaven-{state['version']}-macOS-arm64.dmg", 'release-manifest.json', 'SHA256SUMS'}
    names, ids = [asset.get('name') for asset in assets], [asset.get('id') for asset in assets]
    require(all(isinstance(name, str) and name in allowed for name in names)
            and len(names) == len(set(names)), 'Retry cleanup refuses unknown or duplicate draft asset names')
    require(all(type(asset_id) is int and asset_id > 0 for asset_id in ids) and len(ids) == len(set(ids)),
            'Retry cleanup refuses invalid or duplicate draft asset IDs')
    # Validate the entire set before deleting anything, then check ownership and
    # unpublished status again immediately before each irreversible DELETE.
    for asset in assets:
        saved = verify_draft(gh, state)
        require(saved.get('build_id') == state['build_id'] and saved.get('start_status') == 'started',
                'Retry cleanup refuses a changed build reservation')
        gh.send('DELETE', f"/repos/{repository}/releases/assets/{asset['id']}")


def start(gh, asc, state, recover_build_id=None, retry_failed=False, *, settle_timeout=180,
          settle_poll=10, clock=time.monotonic, sleep=time.sleep):
    if state.get('schema') == 2:
        verify_release_preflight(gh, asc, state, state['preflight_workflow_id'])
    require(not (recover_build_id and retry_failed), 'Choose build recovery or failed-build retry, not both')
    saved = verify_draft(gh, state)
    require(saved.get('build_id') == state.get('build_id') and saved.get('start_status') == state.get('start_status'),
            'Local state is stale; run prepare again')
    expected_actions = validate_workflow(asc.send('GET', f"/v1/ciWorkflows/{state['workflow_id']}?include=xcodeVersion"), state['workflow_id'])
    source_ref_id = cloud_reference(asc, state)
    if saved['start_status'] != 'new':
        require(saved.get('expected_actions') == expected_actions and saved.get('source_ref_id') == source_ref_id,
                'Cloud workflow action/source contract changed after the reserved build started')
    state['expected_actions'], state['source_ref_id'] = expected_actions, source_ref_id
    if recover_build_id:
        require(state['start_status'] == 'starting' and resource_id(recover_build_id), 'Recovery requires an ambiguous start and a valid build ID')
        recovered = dict(state, build_id=recover_build_id)
        build = read_build(asc, recover_build_id)
        source_metadata_matches(build, recovered)  # Strict identity and terminal mismatch rejection before binding.
        state.update(build_id=recover_build_id, start_status='started')
        persist_reservation(gh, state)
        settle_source_metadata(gh, asc, state, timeout=settle_timeout, poll=settle_poll, clock=clock,
                               sleep=sleep, initial_build=build)
        return
    require(state['start_status'] != 'starting',
            'Cloud start outcome is unknown; inspect App Store Connect and recover with its exact build ID; never blindly retry POST')
    require(not retry_failed or state.get('build_id'), 'Explicit retry requires an existing completed failed Cloud build')
    if state.get('build_id'):
        build = settle_source_metadata(gh, asc, state, timeout=settle_timeout, poll=settle_poll,
                                       clock=clock, sleep=sleep)
        if not retry_failed:
            return
        attrs = build.get('attributes', {})
        require(attrs.get('executionProgress') == 'COMPLETE' and attrs.get('completionStatus') in ('FAILED', 'ERRORED', 'CANCELED'),
                'Explicit retry only accepts a completed failed/canceled Cloud build')
        verify_build(build, state, require_sha=True)
        clear_failed_build_assets(gh, state)
        state['previous_build_id'] = state['build_id']
    state.update(start_status='starting', build_id=None)
    persist_reservation(gh, state)  # Durable intent precedes the non-idempotent POST.
    build = asc.send('POST', '/v1/ciBuildRuns', {'data': {'type': 'ciBuildRuns', 'attributes': {}, 'relationships': {
        'workflow': {'data': {'type': 'ciWorkflows', 'id': state['workflow_id']}},
        'sourceBranchOrTag': {'data': {'type': 'scmGitReferences', 'id': state['source_ref_id']}}}}})['data']
    require(resource_id(build.get('id')), 'Cloud start response has no valid build ID; inspect Cloud before recovery')
    state.update(build_id=build['id'], start_status='started')
    # Save the returned build ID even if Apple already reports a source error.
    persist_reservation(gh, state)
    settle_source_metadata(gh, asc, state, timeout=settle_timeout, poll=settle_poll, clock=clock, sleep=sleep)


def wait(asc, state, timeout=7200, poll=30, clock=time.monotonic, sleep=time.sleep):
    validate_state(state)
    return wait_for_build(asc, state, timeout, poll, clock, sleep)


def wait_for_build(asc, state, timeout=7200, poll=30, clock=time.monotonic, sleep=time.sleep):
    require(state['start_status'] == 'started' and resource_id(state.get('build_id')), 'No Cloud build has been started')
    require(isinstance(state.get('expected_actions'), list) and state['expected_actions']
            and all(value in ('BUILD', 'ARCHIVE', 'TEST', 'ANALYZE') for value in state['expected_actions']),
            'Missing expected Cloud action contract')
    require(0 < timeout <= 10800 and 0 <= poll <= 60, 'Invalid Cloud polling budget')
    deadline, last_progress = clock() + timeout, None
    while True:
        require(clock() < deadline, 'Cloud build did not complete within the polling budget; the draft remains unpublished')
        build = read_build(asc, state['build_id'])
        verify_build(build, state)
        attrs = build.get('attributes', {})
        progress = attrs.get('executionProgress')
        require(progress in ('PENDING', 'RUNNING', 'COMPLETE'), 'Cloud returned an unknown execution progress')
        if progress != last_progress:
            print('Xcode Cloud progress: ' + progress, flush=True)
            last_progress = progress
        if progress == 'COMPLETE':
            verify_build(build, state, require_sha=True)
            require(attrs.get('completionStatus') == 'SUCCEEDED', 'Cloud build did not succeed; draft preserved for investigation')
            actions = list(asc.pages('/v1/ciBuildRuns/' + state['build_id'] + '/actions?limit=200'))
            actual = []
            for action in actions:
                a = action.get('attributes', {})
                require(a.get('isRequiredToPass') is True and a.get('executionProgress') == 'COMPLETE'
                        and a.get('completionStatus') == 'SUCCEEDED', 'A Cloud action was absent, skipped, optional, or unsuccessful')
                actual.append(a.get('actionType'))
            require(collections.Counter(actual) == collections.Counter(state['expected_actions']),
                    'Cloud build actions do not match the reserved required action contract')
            state['cloud_succeeded'] = True
            return
        sleep(min(poll, max(0, deadline - clock())))


def validate_manifest(manifest, sums, state):
    require(isinstance(manifest, dict) and type(manifest.get('schema')) is int and manifest['schema'] == 1,
            'Invalid release manifest schema')
    expected = {'version': version_for_tag(state['tag']), 'tag': state['tag'], 'commit': state['source_sha'],
                'build_id': state['build_id'], 'workflow_id': state['workflow_id'], 'team_id': TEAM,
                'min_macos': '26.0', 'architecture': 'arm64'}
    require(all(manifest.get(key) == value for key, value in expected.items()), 'Release manifest identity/platform mismatch')
    require(resource_id(manifest.get('notary_app_id')) and resource_id(manifest.get('notary_dmg_id')),
            'Manifest is missing accepted notary submission identities')
    dmg = manifest.get('dmg')
    require(isinstance(dmg, dict), 'Manifest has no DMG metadata')
    require(dmg.get('name') == f"MuxHaven-{state['version']}-macOS-arm64.dmg", 'Unexpected DMG filename')
    require(type(dmg.get('size')) is int and 0 < dmg['size'] <= MAX_DMG, 'Invalid or excessive DMG size')
    require(isinstance(dmg.get('sha256'), str) and re.fullmatch(r'[0-9a-f]{64}', dmg['sha256']), 'Invalid DMG checksum')
    require(sums == dmg['sha256'] + '  ' + dmg['name'] + '\n', 'SHA256SUMS differs from the release manifest')


def publish(gh, asc, state, download=None, digest_download=None):
    if state.get('schema') == 2:
        verify_release_preflight(gh, asc, state, state['preflight_workflow_id'])
    saved = verify_draft(gh, state)
    require(saved.get('start_status') == 'started' and
            all(saved.get(key) == state.get(key) for key in ('build_id', 'source_ref_id', 'expected_actions')),
            'Draft Cloud build identity/action contract changed')
    # Ignore any locally cached success flag and query the owning Cloud service.
    wait(asc, state, timeout=120, poll=10)
    repository = state['repository']
    assets = list(gh.pages(f"/repos/{repository}/releases/{state['release_id']}/assets?per_page=100"))
    names = [asset.get('name') for asset in assets]
    expected = {f"MuxHaven-{state['version']}-macOS-arm64.dmg", 'release-manifest.json', 'SHA256SUMS'}
    require(len(assets) == 3 and set(names) == expected, 'Draft must contain exactly the DMG, SHA256SUMS, and release manifest')
    by_name = {asset['name']: asset for asset in assets}
    download = download or (lambda asset, limit: gh.download_asset(repository, asset, limit))
    digest_download = digest_download or (lambda asset, size: gh.digest_asset(repository, asset, size))
    try:
        manifest = json.loads(download(by_name['release-manifest.json'], 65536))
        sums = download(by_name['SHA256SUMS'], 1024).decode('ascii')
    except (ValueError, UnicodeDecodeError):
        raise Failure('Release metadata asset encoding is invalid') from None
    validate_manifest(manifest, sums, state)
    dmg = manifest['dmg']
    asset = by_name[dmg['name']]
    require(type(asset.get('size')) is int and asset['size'] == dmg['size'], 'GitHub DMG size differs from manifest')
    count, digest = digest_download(asset, dmg['size'])
    require(count == dmg['size'] and digest == dmg['sha256'], 'Downloaded DMG bytes differ from manifest')
    verify_draft(gh, state)  # Reject a moved tag or changed draft after download.
    if state.get('schema') == 2:
        verify_release_preflight(gh, asc, state, state['preflight_workflow_id'])
    published = gh.send('PATCH', f"/repos/{repository}/releases/{state['release_id']}",
                        dict(release_identity(state, draft=False), make_latest='true'))
    require(published.get('id') == state['release_id'] and published.get('draft') is False
            and published.get('prerelease') is False and published.get('tag_name') == state['tag']
            and published.get('target_commitish') == state['source_sha'], 'Published release identity response differs from the reservation')
    print('Published ' + state['tag'] + ' after Cloud and download integrity verification', flush=True)


def save_state(path, state):
    path = Path(path)
    fd, name = tempfile.mkstemp(prefix='.' + path.name + '.', dir=path.parent)
    try:
        with os.fdopen(fd, 'w') as output:
            json.dump(state, output, sort_keys=True, indent=2)
            output.write('\n')
        os.replace(name, path)
    finally:
        if os.path.exists(name):
            os.unlink(name)


def asc_token():
    now = int(time.time())
    header = {'alg': 'ES256', 'kid': required_env('ASC_KEY_ID'), 'typ': 'JWT'}
    claims = {'iss': required_env('ASC_ISSUER_ID'), 'iat': now, 'exp': now + 900, 'aud': 'appstoreconnect-v1'}
    def encoded(value):
        return base64.urlsafe_b64encode(json.dumps(value, separators=(',', ':')).encode()).rstrip(b'=').decode()
    unsigned = encoded(header) + '.' + encoded(claims)
    with tempfile.TemporaryDirectory() as directory:
        key = Path(directory) / 'key.p8'
        key.touch(mode=0o600)
        key.write_text(required_env('ASC_PRIVATE_KEY'))
        try:
            signed = subprocess.run(['openssl', 'dgst', '-sha256', '-sign', str(key)],
                                    input=unsigned.encode(), capture_output=True, timeout=15)
        except (OSError, subprocess.TimeoutExpired):
            raise Failure('OpenSSL could not sign the App Store Connect token') from None
    require(signed.returncode == 0, 'OpenSSL could not sign the App Store Connect token')
    der = signed.stdout
    try:
        # ES256 P-256 signatures have two small DER INTEGERs in one short SEQUENCE.
        require(len(der) in range(68, 73) and der[0] == 0x30 and der[1] == len(der) - 2, 'Invalid ES256 signature')
        index, jose = 2, b''
        for _ in range(2):
            require(der[index] == 2 and 1 <= der[index + 1] <= 33, 'Invalid ES256 signature integer')
            length = der[index + 1]
            integer = der[index + 2:index + 2 + length].lstrip(b'\0')
            require(len(integer) <= 32, 'Invalid ES256 signature width')
            jose += integer.rjust(32, b'\0')
            index += 2 + length
        require(index == len(der), 'Invalid ES256 trailing signature data')
    except IndexError:
        raise Failure('Invalid ES256 signature') from None
    return unsigned + '.' + base64.urlsafe_b64encode(jose).rstrip(b'=').decode()


def required_env(name):
    value = os.environ.get(name)
    require(bool(value), 'Missing required configuration: ' + name)
    return value


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('command', choices=('prepare', 'start', 'wait', 'publish'))
    parser.add_argument('--state', default='release-state.json')
    parser.add_argument('--source-sha')
    parser.add_argument('--preflight-check-id', type=int)
    parser.add_argument('--reserved-tag')
    parser.add_argument('--resume-reserved-release', action='store_true', help=
                        'Resume the explicit --reserved-tag schema-2 owned draft at its original tested SHA; '
                        'allow newer orchestration code and repair an owned untagged draft association')
    parser.add_argument('--recover-build-id', default='')
    parser.add_argument('--retry-failed-build', action='store_true', help=
                        'After an exact-source completed failed Cloud build, delete only its known draft '
                        'DMG/checksum/manifest assets and start a new build; preserve the tag and draft')
    parser.add_argument('--timeout', type=int, default=7200)
    args = parser.parse_args()
    try:
        gh = JsonAPI('https://api.github.com', lambda: required_env('GITHUB_TOKEN'), 'GitHub')
        asc = JsonAPI('https://api.appstoreconnect.apple.com', asc_token, 'App Store Connect')
        preflight_workflow_id = required_env('XCODE_CLOUD_PREFLIGHT_WORKFLOW_ID')
        if args.command == 'prepare':
            state = prepare(gh, required_env('GITHUB_REPOSITORY'), args.source_sha or required_env('GITHUB_SHA'),
                            required_env('XCODE_CLOUD_WORKFLOW_ID'), resume_reserved=args.resume_reserved_release,
                            asc=asc, preflight_check_id=args.preflight_check_id,
                            preflight_workflow_id=preflight_workflow_id, reserved_tag=args.reserved_tag)
        else:
            with open(args.state) as source:
                state = json.load(source)
            validate_state(state)
            verify_release_preflight(gh, asc, state, preflight_workflow_id)
            if args.command == 'start':
                start(gh, asc, state, recover_build_id=args.recover_build_id or None, retry_failed=args.retry_failed_build)
            elif args.command == 'wait':
                wait(asc, state, timeout=args.timeout)
            else:
                publish(gh, asc, state)
        save_state(args.state, state)
        print(f"Release {state['tag']} source {state['source_sha']} phase {args.command} complete", flush=True)
        return 0
    except Failure as error:
        print('Release stopped: ' + str(error), flush=True)
    except (OSError, ValueError, KeyError, TypeError):
        print('Release stopped: local configuration or API response is invalid; draft preserved', flush=True)
    return 1


if __name__ == '__main__':
    raise SystemExit(main())
