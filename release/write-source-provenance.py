#!/usr/bin/env python3
"""Bind the archived app to the immutable Xcode Cloud source and build."""
import json
import os
from pathlib import Path, PurePosixPath
import re
import subprocess
import sys


def git_head(repository):
    return subprocess.check_output(
        ["/usr/bin/git", "-C", repository, "rev-parse", "HEAD"], text=True
    ).strip()


def write_receipt(environment, read_head=git_head):
    required = ["CI_PRIMARY_REPOSITORY_PATH", "CI_COMMIT", "CI_TAG", "CI_BUILD_ID",
                "CI_WORKFLOW_ID", "TARGET_BUILD_DIR", "UNLOCALIZED_RESOURCES_FOLDER_PATH"]
    if any(not environment.get(key) for key in required):
        raise ValueError("Missing required Cloud archive metadata")
    commit, tag = environment["CI_COMMIT"], environment["CI_TAG"]
    if re.fullmatch(r"[0-9a-f]{40}", commit) is None:
        raise ValueError("Invalid Cloud source commit")
    if re.fullmatch(r"v0\.1\.(0|[1-9][0-9]*)", tag) is None:
        raise ValueError("The archive requires a v0.1.x tag")
    checkout, target = Path(environment["CI_PRIMARY_REPOSITORY_PATH"]), Path(environment["TARGET_BUILD_DIR"])
    resources = PurePosixPath(environment["UNLOCALIZED_RESOURCES_FOLDER_PATH"])
    if not checkout.is_absolute() or not target.is_absolute() or resources.is_absolute() or ".." in resources.parts:
        raise ValueError("Invalid archive source or resource path")
    if read_head(str(checkout)) != commit:
        raise ValueError("The actual source commit differs from CI_COMMIT")
    receipt = {"schema": 1, "commit": commit, "tag": tag,
               "build_id": environment["CI_BUILD_ID"], "workflow_id": environment["CI_WORKFLOW_ID"]}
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
