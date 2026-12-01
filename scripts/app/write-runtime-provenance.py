#!/usr/bin/env python3
"""Record local build identity without embedding checkout paths or source contents."""
import argparse
import importlib.util
import json
from pathlib import Path
import re
import subprocess
import sys


def write_receipt(repository, destination):
    def git(*arguments):
        return subprocess.check_output(["/usr/bin/git", "-C", str(repository), *arguments], text=True).strip()
    commit = git("rev-parse", "HEAD")
    if not re.fullmatch(r"[0-9a-f]{40}", commit):
        raise ValueError("Unverified source identity")
    receipt = {"schema": 1, "commit": commit, "dirty": bool(git("status", "--porcelain"))}
    Path(destination).write_text(json.dumps(receipt, sort_keys=True) + "\n")


def _host_manifest_module():
    path = Path(__file__).with_name("host-build-manifest.py")
    spec = importlib.util.spec_from_file_location("host_build_manifest", path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


def write_host_build(repository, settings, destination):
    """Write the support app's own Host manifest, separate from desktop provenance."""
    module = _host_manifest_module()
    manifest = module.collect_host_inputs(Path(repository), settings)
    module.write_manifest(manifest, Path(destination), Path(repository))


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("repository")
    parser.add_argument("destination")
    parser.add_argument("--host-settings")
    parser.add_argument("--host-build")
    arguments = parser.parse_args()
    if bool(arguments.host_settings) != bool(arguments.host_build):
        parser.error("--host-settings and --host-build must be used together")
    write_receipt(Path(arguments.repository), Path(arguments.destination))
    if arguments.host_settings:
        write_host_build(Path(arguments.repository),
                         json.loads(Path(arguments.host_settings).read_text()),
                         Path(arguments.host_build))
