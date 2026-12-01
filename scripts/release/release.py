#!/usr/bin/env python3
"""Reserve v0.1.x, verify the hosted build artifact, and publish last.

Requires Python 3.9+. Native builds, signing and notarization run
only in the GitHub-hosted macOS build job. The GitHub draft stores the durable
reservation, including an ambiguous create response that only its own server
identity can complete.
"""
import argparse
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import stat
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
import zipfile

if __name__ == '__main__':
    sys.modules['release'] = sys.modules[__name__]

CANONICAL_REPOSITORY = 'bigtomcat6/muxhaven'
CANONICAL_OWNER = 'bigtomcat6'
REPOSITORY_ID = 1478755517
CI_WORKFLOW_PATH = '.github/workflows/ci.yml'
CI_WORKFLOW_NAME = 'CI'
CI_JOB_NAMES = ('Linux portable', 'macOS Swift')
RELEASE_BUILD_JOB_NAME = 'Build signed DMG'
TAG = re.compile(r'v0\.1\.(0|[1-9][0-9]*)', re.ASCII)
SHA = re.compile(r'[0-9a-f]{40}', re.ASCII)
REPO = re.compile(r'[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+', re.ASCII)
TEAM = 'XD63JV858G'
MAX_DMG = 2 * 1024 ** 3
MAX_JSON = 2 * 1024 ** 2
MAX_ARTIFACT = MAX_DMG + 2 * 1024 ** 2
MAX_UNCOMPRESSED = MAX_ARTIFACT
# v0.1.20 is the archived build measured as CFBundleVersion 59. Never reuse it.
VERSION_FLOOR = 20
ARCHIVED_BUILD = 59
DRY_RUN_TAG = 'v0.1.21'
DRY_RUN_VERSION = '0.1.21'
MARKER = '<!-- muxhaven-release-reservation:'
CORE_STATE = ('schema', 'repository', 'tag', 'version', 'source_sha', 'release_id',
              'run_id', 'build_number')
ASSET_HOSTS = {'api.github.com', 'release-assets.githubusercontent.com', 'objects.githubusercontent.com'}
ARTIFACT_HOSTS = {'api.github.com', 'pipelines.actions.githubusercontent.com'}
# v4 Actions artifacts redirect from the API to signed Azure Blob storage URLs.
ARTIFACT_BLOB_HOST = re.compile(r'productionresultssa[0-9]{1,3}\.blob\.core\.windows\.net', re.ASCII)


class Failure(Exception):
    """A bounded, nonsecret explanation suitable for CI logs."""


class APIError(Failure):
    def __init__(self, service, method, status):
        self.status = status
        super().__init__(f'{method} {service} returned HTTP {status}')


def require(condition, message):
    if not condition:
        raise Failure(message)


def valid_uuid(value):
    try:
        return isinstance(value, str) and str(uuid.UUID(value)) == value.lower()
    except (ValueError, AttributeError):
        return False


def positive_int(value):
    return type(value) is int and value > 0


def version_for_tag(tag):
    require(isinstance(tag, str) and TAG.fullmatch(tag), 'Release tag must be canonical v0.1.x')
    return tag[1:]


def patch_for_tag(tag):
    version_for_tag(tag)
    return int(TAG.fullmatch(tag).group(1))


def build_number(tag):
    patch = patch_for_tag(tag)
    require(patch >= VERSION_FLOOR, 'Release version precedes the archived measured build')
    return ARCHIVED_BUILD + (patch - VERSION_FLOOR)


def next_tag(releases):
    patches = [patch_for_tag(item['tag_name']) for item in releases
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


def next_link(header):
    if not header:
        return None
    require(isinstance(header, str), 'API returned an invalid pagination header')
    links = re.findall(r'<([^>]+)>;\s*rel="next"', header)
    require(len(links) <= 1, 'API returned ambiguous next page')
    return links[0] if links else None


def allowed_asset_host(hostname):
    return hostname in ASSET_HOSTS


def allowed_artifact_host(hostname):
    return hostname in ARTIFACT_HOSTS or bool(ARTIFACT_BLOB_HOST.fullmatch(hostname))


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
            if isinstance(payload, dict) and 'data' in payload and 'links' in payload:
                # App Store Connect documented pagination shape.
                data = payload.get('data')
                path = payload.get('links', {}).get('next')
            elif isinstance(payload, dict):
                # GitHub documented list shapes: workflow_runs, jobs, artifacts.
                collections = [value for value in payload.values() if isinstance(value, list)]
                require(len(collections) == 1, 'API list response has no unique collection')
                data = collections[0]
                path = next_link(link)
            elif isinstance(payload, list):
                data = payload
                path = next_link(link)
            else:
                data = None
            require(isinstance(data, list), 'API list response is invalid')
            yield from data

    def _redirect_download(self, url, allowed_host, headers, limit, sink=None):
        for redirects in range(4):
            require(isinstance(url, str) and len(url) <= 16384 and '\\' not in url
                    and all(32 < ord(c) < 127 for c in url), 'Unsafe download destination')
            parsed = urllib.parse.urlsplit(url)
            require(parsed.scheme == 'https' and allowed_host((parsed.hostname or '').lower())
                    and parsed.port in (None, 443) and not parsed.username and not parsed.password
                    and not parsed.fragment, 'Download redirect is outside GitHub hosts')
            request_headers = dict(headers)
            # A bearer token is used only on the initial, fixed API endpoint.
            if redirects == 0:
                request_headers['Authorization'] = 'Bearer ' + self.token_provider()
                request_headers['X-GitHub-Api-Version'] = '2022-11-28'
            else:
                for key in list(request_headers):
                    if key.lower() in ('authorization', 'cookie', 'proxy-authorization'):
                        request_headers.pop(key)
            status, response_headers, data = self._exchange(
                url, 'GET', request_headers, None, limit, sink)
            if status == 200:
                return data
            require(status in (301, 302, 303, 307, 308), 'Download failed')
            location = response_headers.get('Location', response_headers.get('location'))
            require(isinstance(location, str) and all(32 < ord(c) < 127 for c in location)
                    and '\\' not in location, 'Unsafe download redirect')
            url = urllib.parse.urljoin(url, location)
        raise Failure('Download redirect limit reached')

    def download_asset(self, repository, asset, limit, sink=None):
        require(self.origin == 'https://api.github.com' and REPO.fullmatch(repository), 'Invalid asset API origin')
        require(positive_int(asset.get('id')), 'Invalid release asset ID')
        url = self.origin + f"/repos/{repository}/releases/assets/{asset['id']}"
        return self._redirect_download(url, allowed_asset_host, {
            'Accept': 'application/octet-stream', 'Accept-Encoding': 'identity',
            'User-Agent': 'MuxHaven-Release-CI'}, limit, sink)

    def digest_asset(self, repository, asset, size):
        digest, count = hashlib.sha256(), 0
        def consume(chunk):
            nonlocal count
            count += len(chunk)
            digest.update(chunk)
        self.download_asset(repository, asset, size, sink=consume)
        return count, digest.hexdigest()

    def download_artifact(self, repository, artifact, sink):
        require(self.origin == 'https://api.github.com' and REPO.fullmatch(repository),
                'Invalid artifact API origin')
        require(positive_int(artifact.get('id')), 'Invalid build artifact ID')
        url = self.origin + f"/repos/{repository}/actions/artifacts/{artifact['id']}/zip"
        self._redirect_download(url, allowed_artifact_host, {
            'Accept': 'application/octet-stream', 'Accept-Encoding': 'identity',
            'User-Agent': 'MuxHaven-Release-CI'}, MAX_ARTIFACT, sink)

    def upload_asset(self, repository, release_id, path, name, content_type):
        require(self.origin == 'https://api.github.com' and REPO.fullmatch(repository),
                'Invalid release upload origin')
        require(positive_int(release_id) and isinstance(name, str) and name and '/' not in name
                and '\\' not in name and len(name) <= 255, 'Invalid release asset identity')
        require(path.is_file() and not path.is_symlink(), 'Invalid release asset file')
        size = path.stat().st_size
        require(0 < size <= MAX_DMG, 'Invalid or excessive release asset size')
        url = ('https://uploads.github.com/repos/' + repository + '/releases/' +
               str(release_id) + '/assets?name=' + urllib.parse.quote(name, safe=''))
        headers = {'Accept': 'application/json', 'Accept-Encoding': 'identity',
                   'Content-Type': content_type, 'Content-Length': str(size),
                   'Authorization': 'Bearer ' + self.token_provider(),
                   'X-GitHub-Api-Version': '2022-11-28',
                   'User-Agent': 'MuxHaven-Release-CI'}
        try:
            with path.open('rb') as body:
                request = urllib.request.Request(url, data=body, headers=headers, method='POST')
                with self.opener.open(request, timeout=300) as response:
                    require(200 <= response.code < 300, 'GitHub release asset upload failed')
                    payload = response.read(MAX_JSON + 1)
            require(len(payload) <= MAX_JSON, 'Oversized GitHub upload response')
            return json.loads(payload)
        except APIError:
            raise
        except urllib.error.HTTPError as error:
            raise APIError('GitHub upload', 'POST', error.code) from None
        except (OSError, ValueError, urllib.error.URLError, http.client.HTTPException, TimeoutError):
            raise Failure('GitHub release asset upload failed; inspect the draft before retrying') from None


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
    durable = {key: value for key, value in state.items() if key != 'dry_run'}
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
    # reached the API. The draft's own server ID safely completes that reservation.
    if state.get('release_id') == 0:
        state['release_id'] = release.get('id')
    validate_state(state)
    return state


def validate_state(state):
    require(type(state.get('schema')) is int and state['schema'] == 3,
            'Legacy or invalid release state schema')
    require(state.get('repository') == CANONICAL_REPOSITORY, 'Invalid release repository')
    require(state.get('version') == version_for_tag(state.get('tag')), 'Release state version mismatch')
    require(isinstance(state.get('source_sha'), str) and SHA.fullmatch(state['source_sha']),
            'Source must be a full lowercase commit SHA')
    require(type(state.get('release_id')) is int and state['release_id'] > 0, 'Invalid GitHub release ID')
    require(positive_int(state.get('run_id')) and positive_int(state.get('run_attempt')),
            'Invalid release run identity')
    require(type(state.get('build_number')) is int
            and state['build_number'] == build_number(state['tag']), 'Invalid release build number')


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
    require(tag_sha(gh, state['repository'], state['tag']) == state['source_sha'],
            'Reserved source tag moved or disappeared')
    return saved


def release_identity(state, draft=True):
    return {'tag_name': state['tag'], 'target_commitish': state['source_sha'],
            'draft': draft, 'prerelease': False}


def persist_reservation(gh, state, allow_untagged=False, expected=None):
    verify_draft(gh, expected or state, allow_untagged=allow_untagged)
    # GitHub can reset a draft to an untagged placeholder on a body-only PATCH.
    # Always send its tag and target explicitly, including during publication.
    body = dict(release_identity(state), body=reservation_body(state))
    gh.send('PATCH', f"/repos/{state['repository']}/releases/{state['release_id']}", body)
    verify_draft(gh, state)


def _reserve(gh, repository, sha, run_id, run_attempt, resume_reserved=False, *, tag=None):
    require(repository == CANONICAL_REPOSITORY, 'Reservations require the canonical repository')
    require(isinstance(sha, str) and SHA.fullmatch(sha), 'Source must be a full lowercase commit SHA')
    require(positive_int(run_id) and positive_int(run_attempt), 'Invalid release run identity')
    releases = list(gh.pages(f'/repos/{repository}/releases?per_page=100'))
    if resume_reserved:
        require(isinstance(tag, str) and TAG.fullmatch(tag),
                'Resume requires an explicit canonical v0.1.x tag')
        matches = [parse_reservation(item) for item in releases
                   if item.get('draft') is True and MARKER in (item.get('body') or '')
                   and parse_reservation(item)['tag'] == tag]
        require(len(matches) == 1, 'Resume requires exactly one owned draft for the explicit reserved tag')
        saved = matches[0]
        require(saved['repository'] == repository and saved['schema'] == 3,
                'Legacy or foreign reservation cannot be resumed')
        verify_draft(gh, saved, allow_untagged=True)
        previous = dict(saved)
        saved.update(run_id=run_id, run_attempt=run_attempt)
        persist_reservation(gh, saved, allow_untagged=True, expected=previous)
        return saved
    if tag is not None:
        version_for_tag(tag)
    else:
        # Keep the numeric selection monotonic while skipping every occupied
        # tag, foreign draft and published prerelease without reassigning one.
        drafts = {}
        occupied = set()
        for item in releases:
            name = item.get('tag_name')
            if isinstance(name, str) and TAG.fullmatch(name):
                occupied.add(patch_for_tag(name))
            if item.get('draft') is True and MARKER in (item.get('body') or ''):
                saved = parse_reservation(item)
                drafts[saved['tag']] = saved
                occupied.add(patch_for_tag(saved['tag']))
        candidate = int(next_tag(releases).split('.')[-1])
        tag = None
        for _ in range(1000):
            candidate_tag = 'v0.1.' + str(candidate)
            saved = drafts.get(candidate_tag)
            if saved is not None:
                if (saved['repository'] == repository and saved['source_sha'] == sha
                        and saved['run_id'] == run_id
                        and saved['build_number'] == build_number(candidate_tag)):
                    tag = candidate_tag
                    break
                candidate += 1
                continue
            if candidate in occupied:
                candidate += 1
                continue
            existing_sha = tag_sha(gh, repository, candidate_tag)
            if existing_sha is None or existing_sha == sha:
                tag = candidate_tag
                break
            candidate += 1
        require(tag is not None, 'No unoccupied release patch within the selection budget')
    version = version_for_tag(tag)
    expected_build = build_number(tag)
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
        require(state['repository'] == repository and state['release_id'] == release.get('id')
                and state['tag'] == tag and state['source_sha'] == sha
                and state['build_number'] == expected_build,
                'Draft reservation belongs to a different source or run')
        require(state['run_id'] == run_id,
                'Draft reserves another workflow run; use explicit resume-tag to continue it')
        require(release.get('tag_name') == tag,
                'Owned untagged draft requires explicit resume-tag to repair its release association')
        verify_draft(gh, state)
        state['run_attempt'] = run_attempt
        persist_reservation(gh, state)
        return state
    existing_sha = tag_sha(gh, repository, tag)
    require(existing_sha is None or existing_sha == sha, 'Release tag already refers to another source commit')
    if existing_sha is None:
        gh.send('POST', f'/repos/{repository}/git/refs', {'ref': 'refs/tags/' + tag, 'sha': sha})
    state = dict(schema=3, repository=repository, tag=tag, version=version,
                 source_sha=sha, release_id=0, run_id=run_id, run_attempt=run_attempt,
                 build_number=expected_build)
    # POST cannot know the generated release ID. Store a provisional marker, then
    # immediately bind the returned ID. A retry can bind an interrupted draft
    # only after its exact source, tag, run and repository all match.
    release = gh.send('POST', f'/repos/{repository}/releases', {
        'tag_name': tag, 'target_commitish': sha, 'name': 'MuxHaven ' + version,
        'draft': True, 'prerelease': False, 'body': reservation_body(state)})
    require(type(release.get('id')) is int and release['id'] > 0, 'GitHub did not return a release ID')
    state['release_id'] = release['id']
    persist_reservation(gh, state)
    return state


def find_reserved(gh, repository, *, tag=None, sha=None, run_id=None, allow_untagged=False):
    require(repository == CANONICAL_REPOSITORY, 'Reservations require the canonical repository')
    require(tag is not None or sha is not None or run_id is not None,
            'Choose a reservation identity')
    if tag is not None:
        version_for_tag(tag)
    if sha is not None:
        require(isinstance(sha, str) and SHA.fullmatch(sha), 'Invalid reservation source SHA')
    if run_id is not None:
        require(positive_int(run_id), 'Invalid reservation run identity')
    releases = list(gh.pages(f'/repos/{repository}/releases?per_page=100'))
    matches = []
    for item in releases:
        if item.get('draft') is not True or MARKER not in (item.get('body') or ''):
            continue
        state = parse_reservation(item)
        if state['repository'] != repository:
            continue
        if tag is not None and state['tag'] != tag:
            continue
        if sha is not None and state['source_sha'] != sha:
            continue
        if run_id is not None and state['run_id'] != run_id:
            continue
        matches.append(state)
    require(len(matches) == 1, 'Expected exactly one owned draft reservation')
    verify_draft(gh, matches[0], allow_untagged=allow_untagged)
    return matches[0]


def validate_dispatch_environment(environment):
    require(environment.get('GITHUB_REPOSITORY') == CANONICAL_REPOSITORY,
            'Release requires the canonical repository')
    require(environment.get('GITHUB_EVENT_NAME') == 'workflow_dispatch',
            'Release requires a manual workflow dispatch')
    require(environment.get('GITHUB_REF') == 'refs/heads/main',
            'Release requires the canonical default branch')
    require(environment.get('GITHUB_ACTOR') == CANONICAL_OWNER
            and environment.get('GITHUB_TRIGGERING_ACTOR') == CANONICAL_OWNER,
            'Release requires the repository owner for both the original and triggering actor')
    sha = environment.get('GITHUB_SHA')
    require(isinstance(sha, str) and SHA.fullmatch(sha), 'Invalid dispatch source SHA')
    try:
        run_id = int(environment.get('GITHUB_RUN_ID', ''))
        run_attempt = int(environment.get('GITHUB_RUN_ATTEMPT', ''))
    except (TypeError, ValueError):
        raise Failure('Invalid release run identity') from None
    require(positive_int(run_id) and positive_int(run_attempt), 'Invalid release run identity')
    return {'repository': CANONICAL_REPOSITORY, 'sha': sha,
            'run_id': run_id, 'run_attempt': run_attempt}


def verify_ci(gh, repository, sha):
    """Require one successful push CI attempt with both exact-SHA jobs green."""
    require(repository == CANONICAL_REPOSITORY, 'CI verification requires the canonical repository')
    require(isinstance(sha, str) and SHA.fullmatch(sha), 'CI verification requires a full source SHA')
    workflow = gh.send('GET', f'/repos/{repository}/actions/workflows/ci.yml')
    require(positive_int(workflow.get('id')) and workflow.get('path') == CI_WORKFLOW_PATH
            and workflow.get('name') == CI_WORKFLOW_NAME and workflow.get('state') == 'active',
            'The canonical ci.yml workflow is missing, inactive, or unexpectedly named')
    runs = list(gh.pages(f'/repos/{repository}/actions/workflows/{workflow["id"]}/runs'
                         f'?branch=main&event=push&head_sha={sha}&per_page=100'))
    require(len(runs) == 1, 'Expected exactly one canonical main push CI run for the source SHA')
    run = runs[0]
    run_id = run.get('id')
    require(positive_int(run_id) and run.get('workflow_id') == workflow['id']
            and run.get('path') == CI_WORKFLOW_PATH, 'CI run does not resolve to the canonical workflow')
    require(run.get('event') == 'push' and run.get('head_branch') == 'main'
            and run.get('head_sha') == sha, 'CI run is not a canonical main push at the exact source SHA')
    require(run.get('status') == 'completed' and run.get('conclusion') == 'success',
            'CI run did not complete successfully')
    attempt = run.get('run_attempt')
    require(positive_int(attempt) and attempt <= 100,
            'CI run has an invalid successful attempt')
    for key in ('repository', 'head_repository'):
        identity = run.get(key)
        require(isinstance(identity, dict) and identity.get('id') == REPOSITORY_ID
                and identity.get('full_name') == repository,
                'CI run repository or head repository is not the canonical repository')
    jobs = list(gh.pages(f'/repos/{repository}/actions/runs/{run_id}/attempts/{attempt}/jobs?per_page=100'))
    require(len(jobs) == len(CI_JOB_NAMES) and {job.get('name') for job in jobs} == set(CI_JOB_NAMES),
            'CI attempt does not contain exactly the two required jobs')
    for job in jobs:
        require(job.get('status') == 'completed' and job.get('conclusion') == 'success'
                and job.get('head_sha') == sha and job.get('run_id') == run_id
                and job.get('run_attempt') == attempt,
                'A required CI job did not succeed in the same attempt')
    return run


def prepare(gh, environment, *, dry_run=False, resume_tag='', retry_failed_build=False):
    dispatch = validate_dispatch_environment(environment)
    require(dry_run in (True, False) and retry_failed_build in (True, False),
            'dry_run and retry_failed_build must be explicit booleans')
    if dry_run:
        require(not resume_tag and not retry_failed_build,
                'Dry run cannot resume a draft or retry publication')
        return dict(schema=3, repository=CANONICAL_REPOSITORY, tag=DRY_RUN_TAG,
                    version=DRY_RUN_VERSION, source_sha=dispatch['sha'], release_id=0,
                    run_id=dispatch['run_id'], run_attempt=dispatch['run_attempt'],
                    build_number=build_number(DRY_RUN_TAG), dry_run=True)
    require(gh is not None, 'Release reservation requires the GitHub API')
    if resume_tag:
        version_for_tag(resume_tag)
        saved = find_reserved(gh, dispatch['repository'], tag=resume_tag,
                              allow_untagged=True)
        sha = saved['source_sha']
    else:
        require(not retry_failed_build, 'Publication retry is only valid together with a reservation')
        sha = dispatch['sha']
    verify_ci(gh, dispatch['repository'], sha)
    state = _reserve(gh, dispatch['repository'], sha, dispatch['run_id'],
                     dispatch['run_attempt'], resume_reserved=bool(resume_tag),
                     tag=resume_tag or None)
    return state


def verify_monotonic(gh, state):
    """An older draft may resume, but never after a higher patch was published."""
    validate_state(state)
    releases = list(gh.pages(f"/repos/{state['repository']}/releases?per_page=100"))
    published = [patch_for_tag(item['tag_name']) for item in releases
                 if item.get('draft') is False and item.get('prerelease') is False
                 and isinstance(item.get('tag_name'), str) and TAG.fullmatch(item['tag_name'])]
    require(all(patch <= patch_for_tag(state['tag']) for patch in published),
            'A higher stable v0.1.x release is already published; older drafts cannot publish')


def artifact_name(tag, attempt):
    version_for_tag(tag)
    require(positive_int(attempt), 'Invalid producing attempt')
    return f'muxhaven-release-{tag}-attempt-{attempt}'


def resolve_producing_attempt(gh, repository, run_id, dispatch_sha, current_attempt):
    require(repository == CANONICAL_REPOSITORY and positive_int(run_id)
            and positive_int(current_attempt), 'Invalid build run identity')
    require(isinstance(dispatch_sha, str) and SHA.fullmatch(dispatch_sha),
            'Invalid dispatch SHA')
    require(current_attempt <= 100, 'Build attempt limit exceeded')
    latest_attempt = None
    latest_job = None
    for attempt in range(1, current_attempt + 1):
        jobs = list(gh.pages(f'/repos/{repository}/actions/runs/{run_id}/attempts/{attempt}/jobs?per_page=100'))
        matches = [job for job in jobs
                   if job.get('name') == RELEASE_BUILD_JOB_NAME
                   and job.get('run_attempt') == attempt
                   and job.get('conclusion') != 'skipped']
        require(len(matches) <= 1, 'A release attempt contains duplicate build jobs')
        if matches:
            latest_attempt, latest_job = attempt, matches[0]
    require(latest_job is not None, 'No hosted build job exists for this workflow run')
    require(latest_job.get('status') == 'completed' and latest_job.get('conclusion') == 'success'
            and latest_job.get('head_sha') == dispatch_sha and latest_job.get('run_id') == run_id
            and latest_job.get('run_attempt') == latest_attempt,
            'The latest hosted build job did not succeed for the exact dispatch; re-run the build job')
    return latest_attempt


def resolve_build_artifact(gh, repository, run_id, dispatch_sha, attempt, tag):
    name = artifact_name(tag, attempt)
    artifacts = list(gh.pages(f'/repos/{repository}/actions/runs/{run_id}/artifacts?per_page=100'))
    matches = [artifact for artifact in artifacts if artifact.get('name') == name]
    require(len(matches) == 1,
            'The exact hosted build artifact is missing or duplicated; re-run the build job before publishing')
    artifact = matches[0]
    require(positive_int(artifact.get('id')) and artifact.get('expired') is False,
            'The hosted build artifact is invalid or expired; re-run the build job before publishing')
    workflow_run = artifact.get('workflow_run')
    require(isinstance(workflow_run, dict) and workflow_run.get('id') == run_id
            and workflow_run.get('repository_id') == REPOSITORY_ID
            and workflow_run.get('head_sha') == dispatch_sha
            and workflow_run.get('head_branch') == 'main'
            and workflow_run.get('head_repository_id') == REPOSITORY_ID,
            'The hosted build artifact does not belong to the exact release run and dispatch')
    size = artifact.get('size_in_bytes')
    digest = artifact.get('digest')
    require(type(size) is int and 0 < size <= MAX_ARTIFACT,
            'The hosted build artifact has an invalid size')
    require(isinstance(digest, str) and re.fullmatch(r'sha256:[0-9a-f]{64}', digest),
            'The hosted build artifact is missing its immutable digest')
    return artifact


def fetch_artifact(gh, repository, artifact, path):
    size = artifact['size_in_bytes']
    expected = artifact['digest'].split(':', 1)[1]
    digest, count = hashlib.sha256(), 0
    with path.open('wb') as output:
        def consume(chunk):
            nonlocal count
            count += len(chunk)
            require(count <= size, 'Downloaded build artifact exceeds its declared size')
            digest.update(chunk)
            output.write(chunk)
        gh.download_artifact(repository, artifact, consume)
    require(count == size and digest.hexdigest() == expected,
            'Downloaded build artifact bytes differ from GitHub metadata')


def extract_artifact(path, expected, directory):
    require(directory.is_dir() and not directory.is_symlink(), 'Invalid artifact extraction directory')
    total = 0
    try:
        with zipfile.ZipFile(path) as archive:
            infos = archive.infolist()
            names = [info.filename for info in infos]
            require(len(names) == len(expected) and set(names) == set(expected)
                    and len(names) == len(set(names)),
                    'Hosted build artifact does not contain exactly the release assets')
            for info in infos:
                name = info.filename
                require(not info.is_dir() and '/' not in name and '\\' not in name
                        and name not in ('', '.', '..'), 'Unsafe artifact member name')
                limit = (MAX_DMG if name.endswith('.dmg')
                         else 16384 if name.endswith('.json') else 1024)
                require(type(info.file_size) is int and info.file_size <= limit,
                        'Oversized artifact member')
                total += info.file_size
                require(total <= MAX_UNCOMPRESSED, 'Artifact uncompressed size exceeds its limit')
                mode = (info.external_attr >> 16) & 0o170000
                require(mode in (0, stat.S_IFREG), 'Artifact member is not a regular file')
                destination = directory / name
                require(not destination.exists(), 'Duplicate artifact member')
                descriptor = os.open(destination, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
                with os.fdopen(descriptor, 'wb') as output, archive.open(info) as source:
                    while True:
                        chunk = source.read(1024 * 1024)
                        if not chunk:
                            break
                        output.write(chunk)
    except (OSError, zipfile.BadZipFile, RuntimeError) as error:
        raise Failure('Hosted build artifact is not a valid release archive') from error


def validate_manifest(manifest, sums, state, *, run_id, current_attempt):
    require(isinstance(manifest, dict) and type(manifest.get('schema')) is int and manifest['schema'] == 1,
            'Invalid release manifest schema')
    expected = {'repository': state['repository'], 'version': state['version'], 'tag': state['tag'],
                'commit': state['source_sha'], 'build': str(state['build_number']),
                'run_id': run_id, 'ref': 'refs/heads/main', 'team_id': TEAM,
                'min_macos': '26.0', 'architecture': 'arm64'}
    require(all(manifest.get(key) == value for key, value in expected.items()),
            'Release manifest identity/platform mismatch')
    attempt = manifest.get('run_attempt')
    require(positive_int(attempt) and attempt <= current_attempt,
            'Release manifest has an invalid producing attempt')
    require(valid_uuid(manifest.get('notary_app_id')) and valid_uuid(manifest.get('notary_dmg_id')),
            'Manifest is missing accepted notary submission identities')
    dmg = manifest.get('dmg')
    require(isinstance(dmg, dict), 'Manifest has no DMG metadata')
    require(dmg.get('name') == f"MuxHaven-{state['version']}-macOS-arm64.dmg",
            'Unexpected DMG filename')
    require(type(dmg.get('size')) is int and 0 < dmg['size'] <= MAX_DMG,
            'Invalid or excessive DMG size')
    require(isinstance(dmg.get('sha256'), str) and re.fullmatch(r'[0-9a-f]{64}', dmg['sha256']),
            'Invalid DMG checksum')
    require(sums == dmg['sha256'] + '  ' + dmg['name'] + '\n',
            'SHA256SUMS differs from the release manifest')
    return manifest


def _asset_digest(path):
    digest = hashlib.sha256()
    with path.open('rb') as source:
        for block in iter(lambda: source.read(1024 * 1024), b''):
            digest.update(block)
    return digest.hexdigest()


def identical_asset(asset, path):
    return (asset.get('name') == path.name
            and type(asset.get('size')) is int
            and asset['size'] == path.stat().st_size
            and asset.get('digest') == 'sha256:' + _asset_digest(path)
            and asset.get('state') == 'uploaded')


def cleanup_known_assets(gh, state, expected):
    """Explicit failed-publication recovery; delete only known attached assets."""
    repository = state['repository']
    assets = list(gh.pages(f"/repos/{repository}/releases/{state['release_id']}/assets?per_page=100"))
    names = [asset.get('name') for asset in assets]
    require(all(isinstance(name, str) and name in expected for name in names)
            and len(names) == len(set(names)),
            'Retry cleanup refuses unknown or duplicate draft asset names')
    require(all(positive_int(asset.get('id')) for asset in assets),
            'Retry cleanup refuses invalid draft asset IDs')
    for asset in assets:
        saved = verify_draft(gh, state)
        require(saved['release_id'] == state['release_id'], 'Retry cleanup refuses a changed draft')
        gh.send('DELETE', f"/repos/{repository}/releases/assets/{asset['id']}")


def publish(gh, state, repository, run_id, current_attempt, *, dispatch_sha, retry_failed=False):
    validate_state(state)
    require(repository == CANONICAL_REPOSITORY and state['repository'] == repository,
            'Publication requires the canonical repository')
    require(positive_int(run_id) and positive_int(current_attempt), 'Invalid publication run identity')
    require(isinstance(dispatch_sha, str) and SHA.fullmatch(dispatch_sha),
            'Publication requires the exact dispatch SHA')
    require(state['run_id'] == run_id, 'Reservation belongs to a different workflow run')
    verify_draft(gh, state)
    verify_monotonic(gh, state)
    attempt = resolve_producing_attempt(gh, repository, run_id, dispatch_sha, current_attempt)
    artifact = resolve_build_artifact(gh, repository, run_id, dispatch_sha, attempt, state['tag'])
    expected = {f"MuxHaven-{state['version']}-macOS-arm64.dmg", 'SHA256SUMS', 'release-manifest.json'}
    with tempfile.TemporaryDirectory(prefix='muxhaven-publish.') as temporary:
        directory = Path(temporary)
        archive = directory / 'build-artifact.zip'
        fetch_artifact(gh, repository, artifact, archive)
        assets_dir = directory / 'assets'
        assets_dir.mkdir(mode=0o700)
        extract_artifact(archive, expected, assets_dir)
        try:
            manifest = json.loads((assets_dir / 'release-manifest.json').read_text())
            sums = (assets_dir / 'SHA256SUMS').read_text()
        except (OSError, ValueError, UnicodeDecodeError):
            raise Failure('Release metadata asset encoding is invalid') from None
        validate_manifest(manifest, sums, state, run_id=run_id, current_attempt=current_attempt)
        require(manifest['run_attempt'] == attempt,
                'Release manifest producing attempt differs from the verified build job')
        dmg = manifest['dmg']
        local_dmg = assets_dir / dmg['name']
        require(local_dmg.stat().st_size == dmg['size'] and _asset_digest(local_dmg) == dmg['sha256'],
                'Hosted build DMG bytes differ from the release manifest')
        verify_draft(gh, state)
        verify_monotonic(gh, state)
        release_path = f"/repos/{repository}/releases/{state['release_id']}"
        assets = list(gh.pages(release_path + '/assets?per_page=100'))
        if retry_failed:
            cleanup_known_assets(gh, state, expected)
            assets = list(gh.pages(release_path + '/assets?per_page=100'))
        names = [asset.get('name') for asset in assets]
        require(len(names) == len(set(names)) and set(names) <= expected,
                'Draft contains unexpected or duplicate release assets')
        for asset in assets:
            require(identical_asset(asset, assets_dir / asset['name']),
                    'Draft already contains different or incomplete asset bytes; use explicit retry')
        for name in sorted(expected - set(names)):
            current = gh.send('GET', release_path)
            require(current.get('draft') is True, 'Draft was published during asset upload')
            verify_draft(gh, state)
            path = assets_dir / name
            kind = ('application/x-apple-diskimage' if name.endswith('.dmg')
                    else 'application/json' if name.endswith('.json') else 'text/plain')
            uploaded = gh.upload_asset(repository, state['release_id'], path, name, kind)
            require(identical_asset(uploaded, path), 'GitHub did not confirm the uploaded asset checksum')
        current = gh.send('GET', release_path)
        require(current.get('draft') is True, 'Draft changed during asset upload')
        verify_draft(gh, state)
        assets = list(gh.pages(release_path + '/assets?per_page=100'))
        require(len(assets) == 3 and {asset.get('name') for asset in assets} == expected,
                'GitHub draft does not contain the exact release asset set')
        require(all(identical_asset(asset, assets_dir / asset['name']) for asset in assets),
                'Uploaded assets failed final metadata validation')
        by_name = {asset['name']: asset for asset in assets}
        try:
            downloaded_manifest = json.loads(gh.download_asset(
                repository, by_name['release-manifest.json'], 65536))
            downloaded_sums = gh.download_asset(
                repository, by_name['SHA256SUMS'], 1024).decode('ascii')
        except (ValueError, UnicodeDecodeError):
            raise Failure('Downloaded release metadata is invalid') from None
        require(downloaded_manifest == manifest and downloaded_sums == sums,
                'Downloaded release metadata differs from the verified build artifact')
        count, digest = gh.digest_asset(repository, by_name[dmg['name']], dmg['size'])
        require(count == dmg['size'] and digest == dmg['sha256'],
                'Downloaded release DMG bytes differ from the verified build artifact')
        verify_draft(gh, state)
        verify_monotonic(gh, state)
        published = gh.send('PATCH', release_path,
                            dict(release_identity(state, draft=False), make_latest='true'))
    require(published.get('id') == state['release_id'] and published.get('draft') is False
            and published.get('prerelease') is False and published.get('tag_name') == state['tag']
            and published.get('target_commitish') == state['source_sha'],
            'Published release identity response differs from the reservation')
    print('Published ' + state['tag'] + ' after hosted build and download integrity verification',
          flush=True)


def required_env(name):
    value = os.environ.get(name)
    require(bool(value), 'Missing required configuration: ' + name)
    return value


def write_github_outputs(path, state):
    values = {'tag': state['tag'], 'version': state['version'],
              'source_sha': state['source_sha'],
              'build_number': str(state['build_number'])}
    require(all(isinstance(value, str) and '\n' not in value and '\r' not in value
                for value in values.values()), 'Unsafe workflow output')
    with open(path, 'a') as output:
        for key, value in values.items():
            output.write(f'{key}={value}\n')


def publish_reservation(gh, environment, *, resume_tag='', retry_failed_build=False):
    dispatch = validate_dispatch_environment(environment)
    require(environment.get('DRY_RUN', 'false') != 'true', 'Dry run cannot publish')
    state = find_reserved(gh, dispatch['repository'], tag=resume_tag or None,
                          sha=None if resume_tag else dispatch['sha'],
                          run_id=dispatch['run_id'])
    publish(gh, state, dispatch['repository'], dispatch['run_id'], dispatch['run_attempt'],
            dispatch_sha=dispatch['sha'], retry_failed=retry_failed_build)
    return state


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('command', choices=('prepare', 'publish'))
    parser.add_argument('--resume-tag', default='')
    parser.add_argument('--dry-run', action='store_true')
    parser.add_argument('--retry-failed-build', action='store_true')
    parser.add_argument('--github-output')
    args = parser.parse_args()
    try:
        environment = dict(os.environ)
        dispatch = validate_dispatch_environment(environment)
        if args.command == 'prepare':
            gh = None if args.dry_run else JsonAPI(
                'https://api.github.com', lambda: required_env('GITHUB_TOKEN'), 'GitHub')
            state = prepare(gh, environment, dry_run=args.dry_run,
                            resume_tag=args.resume_tag,
                            retry_failed_build=args.retry_failed_build)
            if args.github_output:
                write_github_outputs(args.github_output, state)
            print(f"Release {state['tag']} source {state['source_sha']} prepared", flush=True)
        else:
            require(not args.dry_run and not os.environ.get('DRY_RUN') == 'true',
                    'Dry run cannot publish')
            gh = JsonAPI('https://api.github.com', lambda: required_env('GITHUB_TOKEN'), 'GitHub')
            state = publish_reservation(gh, environment, resume_tag=args.resume_tag,
                                        retry_failed_build=args.retry_failed_build)
            print(f"Release {state['tag']} source {state['source_sha']} published", flush=True)
        return 0
    except Failure as error:
        print('Release stopped: ' + str(error), flush=True)
    except (OSError, ValueError, KeyError, TypeError):
        print('Release stopped: local configuration or API response is invalid; draft preserved', flush=True)
    return 1


if __name__ == '__main__':
    raise SystemExit(main())
