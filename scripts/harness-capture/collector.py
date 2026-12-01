"""Copied into each private capture. Stores framed raw inputs, never prints them."""
import argparse
import base64
import fcntl
import json
import os
from pathlib import Path
import re
import select
import subprocess
import sys
import time
import traceback
from typing import Callable

sys.dont_write_bytecode = True
from private_io import open_directory, open_private, read_regular


def read_stdin(fd, limit=4 * 1024 * 1024, timeout=0.5):
    # Codex normally passes its payload in argv and may inherit the interactive TTY.
    if os.isatty(fd):
        return b"", False
    deadline = time.monotonic() + timeout
    data = bytearray()
    while time.monotonic() < deadline:
        ready, _, _ = select.select([fd], [], [], max(0, deadline - time.monotonic()))
        if not ready:
            return bytes(data), True
        chunk = os.read(fd, min(65536, limit + 1 - len(data)))
        if not chunk:
            return bytes(data), False
        data.extend(chunk)
        if len(data) > limit:
            return bytes(data[:limit]), True
    return bytes(data), True


def valid_notify(value):
    if not isinstance(value, list) or any(not isinstance(arg, str) or not arg or "\0" in arg for arg in value):
        raise ValueError("notify must be an array of nonempty strings without NUL")
    return value


def capture(root, event, argv, stdin, truncated, spawn: Callable = subprocess.Popen):
    if not re.fullmatch(r"[A-Za-z][A-Za-z0-9-]{0,63}", event):
        raise ValueError("Invalid event name")
    os.close(open_directory(root, private=True))
    chain = valid_notify(json.loads(read_regular(root / "notify-chain.json", private=True))) if event == "CodexNotify" else []
    record = {"time_ns": time.time_ns(), "argv": argv,
              "stdin_base64": base64.b64encode(stdin).decode("ascii"),
              "stdin_truncated_or_timed_out": truncated}
    try:
        with open_private(root / "raw" / (event + ".jsonl"), append=True) as file:
            # One lock spans the entire frame, including short writes, across processes.
            fcntl.flock(file.fileno(), fcntl.LOCK_EX)
            data = memoryview((json.dumps(record, ensure_ascii=True) + "\n").encode())
            while data:
                data = data[file.write(data):]
    finally:
        # A capture disk/guard failure must not suppress a known user's notify.
        if chain:
            try:
                spawn(chain + argv, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                      stderr=subprocess.DEVNULL, close_fds=True, start_new_session=True)
            except OSError:
                with open_private(root / "raw/notify-chain-error.txt", append=True) as file:
                    file.write(b"User notify could not be started; no retry was made.\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--event", required=True)
    parser.add_argument("argv", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    argv = args.argv[1:] if args.argv[:1] == ["--"] else args.argv
    try:
        data, truncated = read_stdin(sys.stdin.fileno())
        capture(Path(__file__).absolute().parent, args.event, argv, data, truncated)
        return 0
    except (OSError, ValueError) as error:
        # Do not leak payload/config contents in exception messages.
        location = traceback.extract_tb(error.__traceback__)[-1]
        print("Private capture failed (filesystem or input rejected): " + type(error).__name__
              + ", errno=" + str(getattr(error, "errno", None))
              + ", at " + Path(location.filename).name + ":" + str(location.lineno), file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
