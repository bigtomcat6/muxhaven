"""User-run Claude Code capture entry point. Do not run in automated validation."""
import sys
from capture import main

if __name__ == "__main__":
    sys.exit(main("claude"))
