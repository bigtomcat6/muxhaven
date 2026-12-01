"""User-operated --help collection only; importing never executes a program."""
import sys
from capture import main

if __name__ == "__main__":
    if len(sys.argv) != 2 or sys.argv[1] not in ("claude", "codex", "opencode"):
        print("Usage: python3 scripts/harness-capture/help_evidence.py claude|codex|opencode", file=sys.stderr)
        sys.exit(2)
    harness = sys.argv.pop()
    sys.exit(main(harness, mode="help"))
