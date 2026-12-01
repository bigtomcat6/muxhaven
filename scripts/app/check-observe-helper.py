#!/usr/bin/env python3
"""Validate the pinned Rust observation helper before it is embedded.

The helper is a standalone arm64 executable with a macOS 26 minimum and only
system library dependencies. This check is shared by the local Rust build and
the Xcode embed phase so neither path can publish a stale, foreign or wrongly
linked artifact.
"""
import argparse
from pathlib import Path
import re
import subprocess
import sys


class HelperError(ValueError):
    """The observation helper does not match its reviewed binary contract."""


def run(*arguments):
    result = subprocess.run(arguments, check=False, capture_output=True, text=True,
                            timeout=60)
    if result.returncode != 0:
        raise HelperError(f"cannot inspect observation helper with {arguments[0]}")
    return result.stdout


def validate(path, minimum_os="26.0"):
    path = Path(path)
    if not path.is_file() or path.is_symlink():
        raise HelperError("observation helper is not a regular file")
    if not path.stat().st_mode & 0o111:
        raise HelperError("observation helper is not executable")
    file_type = run("/usr/bin/file", "-b", str(path))
    if "Mach-O" not in file_type or "executable" not in file_type:
        raise HelperError("observation helper is not a Mach-O executable")
    with path.open("rb") as stream:
        header = stream.read(16)
    if len(header) < 16 or header[:4] != b"\xcf\xfa\xed\xfe" \
            or int.from_bytes(header[12:16], "little") != 2:
        raise HelperError("observation helper has an unexpected Mach-O file type")
    architectures = run("/usr/bin/lipo", "-archs", str(path)).split()
    if architectures != ["arm64"]:
        raise HelperError("observation helper must contain arm64 only")
    commands = run("/usr/bin/otool", "-l", str(path))
    if commands.count("cmd LC_BUILD_VERSION") != 1:
        raise HelperError("observation helper has no single build-version load command")
    if "LC_VERSION_MIN_MACOSX" in commands:
        raise HelperError("observation helper uses a legacy minimum-version load command")
    versions = re.findall(r"^\s*minos\s+([0-9.]+)\s*$", commands, re.MULTILINE)
    platforms = re.findall(r"^\s*platform\s+(\S+)\s*$", commands, re.MULTILINE)
    if versions != [minimum_os]:
        raise HelperError(f"observation helper must target macOS {minimum_os}")
    if len(platforms) != 1 or platforms[0] not in ("1", "MACOS", "macos"):
        raise HelperError("observation helper is not a macOS executable")
    rpaths = re.findall(r"cmd LC_RPATH\n\s*cmdsize \d+\n\s*path (.+?) \(offset \d+\)",
                        commands)
    if rpaths:
        raise HelperError("observation helper contains an external library search path")
    libraries = run("/usr/bin/otool", "-L", str(path))
    for line in libraries.splitlines()[1:]:
        dependency = line.strip().split(" (", 1)[0]
        if not dependency:
            continue
        if not dependency.startswith(("/System/Library/", "/usr/lib/")):
            raise HelperError("observation helper links a non-system library")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("helper", type=Path)
    parser.add_argument("--minimum-os", default="26.0")
    arguments = parser.parse_args()
    try:
        validate(arguments.helper, arguments.minimum_os)
    except (HelperError, OSError, subprocess.SubprocessError) as error:
        print(f"muxhaven-observe: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
