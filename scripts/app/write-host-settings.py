#!/usr/bin/env python3
"""Write normalized Host build settings for the SwiftPM and Xcode build paths.

The settings contract is owned by ``scripts/app/host-build-manifest.py``. This
helper only serializes the effective values both builders must supply, so a
local Swift package build and the native Xcode build of the same inputs derive
the same Host build key. It never embeds a checkout, home or credential value.
"""
import argparse
import json
from pathlib import Path
import subprocess
import sys


def toolchain_text() -> str:
    result = subprocess.run(["/usr/bin/xcrun", "swift", "--version"],
                            check=True, capture_output=True, text=True,
                            timeout=60)
    line = result.stdout.splitlines()[0].strip() if result.stdout else ""
    # Recent toolchains prefix the first line with a `swift-driver version:`
    # banner before `Apple Swift version`. Find the marker instead of requiring
    # it at the start so both shapes yield the same normalized text.
    marker = "Apple Swift version "
    index = line.find(marker)
    if index < 0:
        raise ValueError("Unrecognized Swift toolchain version")
    normalized = " ".join(("Apple Swift " + line[index + len(marker):]).split())
    if normalized == "Apple Swift ":
        raise ValueError("Unrecognized Swift toolchain text")
    return normalized


def settings(arguments) -> dict:
    architecture = arguments.architecture.strip().lower()
    compiler_flags = ["-parse-as-library"] if arguments.parse_as_library else []
    values = {
        "platform": "macos",
        "configuration": arguments.configuration.strip().lower(),
        "architecture": architecture,
        "minimumOS": arguments.minimum_os.strip(),
        "swiftLanguageVersion": arguments.swift_language_version.strip(),
        "toolchain": (arguments.toolchain or toolchain_text()).strip(),
        "compilerFlags": compiler_flags,
        "linkerFlags": [],
        "generatedInputs": [],
    }
    if not values["configuration"] or not architecture:
        raise ValueError("Configuration and architecture are required")
    return values


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("output", type=Path)
    parser.add_argument("--configuration", required=True)
    parser.add_argument("--architecture", required=True)
    parser.add_argument("--minimum-os", required=True)
    parser.add_argument("--swift-language-version", required=True)
    parser.add_argument("--toolchain")
    parser.add_argument("--parse-as-library", action="store_true")
    arguments = parser.parse_args()
    output = arguments.output
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text(json.dumps(settings(arguments), sort_keys=True) + "\n",
                      encoding="utf-8")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        print(f"host settings: {error}", file=sys.stderr)
        sys.exit(1)
