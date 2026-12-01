#!/usr/bin/env python3
"""Validate the manual dispatch before any release or Cloud action.

The nonpublishing Build preflight is an explicit opt-in. It must name the
landed default-branch SHA it is allowed to test and must not carry any
distribution resume, recovery, retry or release-tag intent.
"""
import argparse
import os

import release as r

MODES = ('release', 'build-preflight')


def validate(mode, *, preflight_only, expected_source_sha, github_sha, checked_out_sha,
             resume_tag='', preflight_check_id='', recover_preflight_build_id='',
             recover_build_id='', retry_failed_build='false'):
    r.require(mode in MODES, 'Unknown dispatch mode')
    r.require(isinstance(github_sha, str) and r.SHA.fullmatch(github_sha),
              'Invalid dispatch source SHA')
    r.require(isinstance(checked_out_sha, str) and r.SHA.fullmatch(checked_out_sha),
              'Invalid checked-out source SHA')
    r.require(checked_out_sha == github_sha, 'Checked-out source differs from github.sha')
    r.require(preflight_only in ('true', 'false'), 'preflight_only must be an explicit boolean')
    r.require(retry_failed_build in ('true', 'false'), 'retry_failed_build must be an explicit boolean')
    if mode == 'build-preflight':
        r.require(preflight_only == 'true', 'Build preflight requires preflight_only=true')
        r.require(isinstance(expected_source_sha, str) and r.SHA.fullmatch(expected_source_sha),
                  'Build preflight requires a full 40-character expected_source_sha')
        r.require(expected_source_sha == github_sha, 'expected_source_sha differs from github.sha')
        r.require(not resume_tag, 'preflight_only cannot resume a release tag')
        r.require(not recover_build_id, 'preflight_only cannot recover a distribution build')
        r.require(retry_failed_build == 'false', 'preflight_only cannot retry a failed distribution build')
        if preflight_check_id:
            r.require(preflight_check_id.isdigit() and int(preflight_check_id) > 0,
                      'Invalid preflight check ID')
        if recover_preflight_build_id:
            r.require(r.resource_id(recover_preflight_build_id), 'Invalid preflight recovery build ID')
            r.require(bool(preflight_check_id), 'Preflight recovery requires its original check ID')
    else:
        r.require(preflight_only == 'false', 'preflight_only must be false for a release')
        r.require(expected_source_sha == '', 'expected_source_sha is only valid with preflight_only')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--mode', choices=MODES, required=True)
    args = parser.parse_args()
    try:
        validate(args.mode,
                 preflight_only=os.environ.get('PREFLIGHT_ONLY', ''),
                 expected_source_sha=os.environ.get('EXPECTED_SOURCE_SHA', ''),
                 github_sha=r.required_env('GITHUB_SHA'),
                 checked_out_sha=r.required_env('CHECKED_OUT_SHA'),
                 resume_tag=os.environ.get('RESUME_TAG', ''),
                 preflight_check_id=os.environ.get('PREFLIGHT_CHECK_ID', ''),
                 recover_preflight_build_id=os.environ.get('RECOVER_PREFLIGHT_BUILD_ID', ''),
                 recover_build_id=os.environ.get('RECOVER_BUILD_ID', ''),
                 retry_failed_build=os.environ.get('RETRY_FAILED_BUILD', 'false'))
        print(f'Dispatch accepted for {args.mode}', flush=True)
        return 0
    except r.Failure as error:
        print('Dispatch rejected: ' + str(error), flush=True)
        return 1


if __name__ == '__main__':
    raise SystemExit(main())
