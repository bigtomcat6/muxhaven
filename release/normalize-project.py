#!/usr/bin/env python3
"""Keep the local package's navigator label independent of the checkout name."""
from pathlib import Path
import re


def main() -> None:
    project = Path(__file__).resolve().parent / "MuxHaven.xcodeproj/project.pbxproj"
    source = project.read_text()
    reference = re.search(
        r'(?P<id>[A-F0-9]{24}) /\* .*? \*/ = \{isa = PBXFileReference; '
        r'lastKnownFileType = folder; name = (?:"[^"]*"|[^;]+); '
        r'path = \.\.; sourceTree = SOURCE_ROOT; \};',
        source,
    )
    if reference is None:
        raise SystemExit("Expected exactly one local root package reference")
    identity = reference["id"]
    source = source[:reference.start()] + (
        f'{identity} /* MuxHaven package */ = {{isa = PBXFileReference; '
        'lastKnownFileType = folder; name = "MuxHaven package"; '
        'path = ..; sourceTree = SOURCE_ROOT; };'
    ) + source[reference.end():]
    source = re.sub(
        rf'{identity} /\* .*? \*/', f'{identity} /* MuxHaven package */', source
    )
    project.write_text(source)


if __name__ == "__main__":
    main()
