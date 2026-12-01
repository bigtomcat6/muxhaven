#!/usr/bin/env python3
"""Bind the archived app to the exact source and producing hosted workflow run."""
import json
import os
from pathlib import Path, PurePosixPath
import re
import subprocess
import sys


CANONICAL_REPOSITORY = "bigtomcat6/muxhaven"
TAG = re.compile(r"v0\.1\.(0|[1-9][0-9]*)")
SHA = re.compile(r"[0-9a-f]{40}")
VERSION_FLOOR = 20
ARCHIVED_BUILD = 59


def git_head(repository):
    return subprocess.check_output(
        ["/usr/bin/git", "-C", repository, "rev-parse", "HEAD"], text=True
    ).strip()


def expected_build(tag):
    if TAG.fullmatch(tag) is None:
        raise ValueError("The archive requires a v0.1.x tag")
    patch = int(TAG.fullmatch(tag).group(1))
    if patch < VERSION_FLOOR:
        raise ValueError("The archive version precedes the measured build baseline")
    return str(ARCHIVED_BUILD + (patch - VERSION_FLOOR))


def write_receipt(environment, read_head=git_head):
    required = ["GITHUB_WORKSPACE", "GITHUB_REPOSITORY", "GITHUB_RUN_ID",
                "GITHUB_RUN_ATTEMPT", "GITHUB_REF", "MUXHAVEN_SOURCE_SHA",
                "MUXHAVEN_RELEASE_TAG", "MUXHAVEN_RELEASE_VERSION",
                "MUXHAVEN_BUILD_NUMBER", "TARGET_BUILD_DIR",
                "UNLOCALIZED_RESOURCES_FOLDER_PATH"]
    if any(not environment.get(key) for key in required):
        raise ValueError("Missing required hosted archive metadata")
    if environment["GITHUB_REPOSITORY"] != CANONICAL_REPOSITORY:
        raise ValueError("The archive requires the canonical repository")
    if environment["GITHUB_REF"] != "refs/heads/main":
        raise ValueError("The archive requires the canonical default branch")
    if re.fullmatch(r"[1-9][0-9]*", environment["GITHUB_RUN_ID"]) is None:
        raise ValueError("Invalid producing workflow run")
    if re.fullmatch(r"[1-9][0-9]*", environment["GITHUB_RUN_ATTEMPT"]) is None:
        raise ValueError("Invalid producing workflow attempt")
    commit = environment["MUXHAVEN_SOURCE_SHA"]
    tag = environment["MUXHAVEN_RELEASE_TAG"]
    version = tag[1:] if TAG.fullmatch(tag) else ""
    if SHA.fullmatch(commit) is None:
        raise ValueError("Invalid hosted source commit")
    if version != environment["MUXHAVEN_RELEASE_VERSION"]:
        raise ValueError("The release version differs from its tag")
    build = expected_build(tag)
    if environment["MUXHAVEN_BUILD_NUMBER"] != build:
        raise ValueError("The release build number differs from the measured mapping")
    repository, target = Path(environment["GITHUB_WORKSPACE"]), Path(environment["TARGET_BUILD_DIR"])
    resources = PurePosixPath(environment["UNLOCALIZED_RESOURCES_FOLDER_PATH"])
    if not repository.is_absolute() or not target.is_absolute() or resources.is_absolute() or ".." in resources.parts:
        raise ValueError("Invalid archive source or resource path")
    if read_head(str(repository)) != commit:
        raise ValueError("The actual source commit differs from the reserved source")
    receipt = {"schema": 2, "repository": CANONICAL_REPOSITORY, "commit": commit,
               "tag": tag, "version": version, "build": build,
               "run_id": int(environment["GITHUB_RUN_ID"]),
               "run_attempt": int(environment["GITHUB_RUN_ATTEMPT"]),
               "ref": "refs/heads/main"}
    path = target / resources / "release-source.json"
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(receipt, sort_keys=True) + "\n")
    return path


if __name__ == "__main__":
    try:
        write_receipt(os.environ)
    except (ValueError, OSError, subprocess.SubprocessError) as error:
        print(f"Archive source verification failed: {error}", file=sys.stderr)
        sys.exit(1)
