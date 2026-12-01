"""User-operated approval evidence only. Never execute during automated validation."""
import sys
from capture import main

if __name__ == "__main__":
    sys.exit(main("codex", mode="approvals"))
