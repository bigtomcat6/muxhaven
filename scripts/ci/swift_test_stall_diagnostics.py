#!/usr/bin/env python3
"""Run a CI command and print owned process stacks while it makes no output.

The macOS job can sit in one test longer than its 60-minute limit, and the
runner then discards the useful state. This wrapper leaves the command's
arguments, exit status and tests unchanged. When the child has produced no
output for STALL_SECONDS, it prints the owned process tree and a bounded
one-second `sample` of the command and any live swiftpm-testing helper. The
diagnostic is best-effort: it never passes, aborts or retries the tests.

The child also runs with NSUnbufferedIO=YES. Foundation block-buffers stdout
when it is a pipe, so a stalled Swift Testing run previously exposed only a
partial `✔ Test ...` line and hid the test it was executing. Making Foundation
write each line immediately leaves `◇ Test ... started.` events in the log as
they happen, so each diagnostic can name the latest started test that has not
completed. That name is a lead, not proof. The wrapper does not change test
code, filters, parallelism or the job limit. Other runtimes ignore the
variable.
"""
import datetime
import os
import re
import select
import subprocess
import sys
import tempfile
import time


STALL_SECONDS = 150.0
FINAL_DRAIN_SECONDS = 2.0
MAX_SAMPLE_LINES = 240
MAX_TREE_ROWS = 40
# Foundation buffers stdout in 4 KiB blocks when it is not a terminal. Force
# line-sized writes so a quiet test is named by its `◇ Test ... started.` line;
# the wrapper owns this diagnostic environment and overrides an inherited value.
UNBUFFERED_ENVIRONMENT = {"NSUnbufferedIO": "YES"}
TEST_STARTED_PREFIX = "◇ Test "
TEST_CASE_STARTED_PREFIX = "◇ Test case "
TEST_COMPLETED_PREFIXES = ("✔ Test ", "✘ Test ")
# Parameterized tests finish with a case count before the outcome, e.g.
# `✔ Test foo(_:) with 4 test cases passed after 0.001 seconds.`
PARAMETERIZED_TEST_CASES_PREFIX = re.compile(r"with \d+ test cases? ")


def _child_environment():
    environment = os.environ.copy()
    environment.update(UNBUFFERED_ENVIRONMENT)
    return environment


def _started_test_name(line):
    # A parameterized test emits one `◇ Test case passing ... started.` line per
    # argument set. At default verbosity the only completion is the test-level
    # summary, so tracking those case lines would leave them unfinished forever;
    # the test-level `◇ Test ... started.` event already names the running test.
    if line.startswith(TEST_CASE_STARTED_PREFIX):
        return None
    if not line.startswith(TEST_STARTED_PREFIX) or not line.endswith(" started."):
        return None
    name = line[len(TEST_STARTED_PREFIX):-len(" started.")]
    return None if name == "run" else name


def _completed_test_line(line):
    for prefix in TEST_COMPLETED_PREFIXES:
        if line.startswith(prefix):
            return line[len(prefix):]
    return None


class _TestProgress:
    """Track visible Test started events that have no completion line yet."""

    def __init__(self):
        self._pending_output = b""
        self._unfinished = {}

    def feed(self, chunk):
        lines = (self._pending_output + chunk).split(b"\n")
        # A test event is a whole line, so an unterminated tail only needs to
        # hold enough to finish that line; do not grow without bound.
        self._pending_output = lines.pop()[-65536:]
        for raw_line in lines:
            self._observe(raw_line.decode("utf-8", "replace").rstrip("\r"))

    def _observe(self, line):
        name = _started_test_name(line)
        if name is not None:
            self._unfinished.pop(name, None)
            self._unfinished[name] = line
            return
        completion = _completed_test_line(line)
        if completion is None:
            return
        for name in tuple(self._unfinished):
            if not completion.startswith(name + " "):
                continue
            state = completion[len(name) + 1:]
            parameterized = PARAMETERIZED_TEST_CASES_PREFIX.match(state)
            if parameterized is not None:
                state = state[parameterized.end():]
            # A failed test can record an issue before it finishes, so only a
            # terminal state ends the started event.
            if state.startswith(("passed after", "failed after", "skipped")):
                del self._unfinished[name]

    def last_unfinished(self):
        return next(reversed(self._unfinished.values()), None)


def _write(data):
    if isinstance(data, bytes):
        stream = getattr(sys.stdout, "buffer", None)
        if stream is not None:
            stream.write(data)
            stream.flush()
            return
        data = data.decode("utf-8", "replace")
    sys.stdout.write(data)
    sys.stdout.flush()


def _process_tree(root):
    try:
        result = subprocess.run(
            ["/bin/ps", "-axo", "pid=,ppid=,stat=,etime=,time=,%cpu=,comm="],
            capture_output=True, text=True, timeout=3, check=False)
    except (OSError, subprocess.SubprocessError) as error:
        return {}, [], f"ps unavailable: {error}"
    rows, children = {}, {}
    for line in result.stdout.splitlines():
        fields = line.split(None, 6)
        if len(fields) != 7:
            continue
        try:
            pid, ppid = int(fields[0]), int(fields[1])
        except ValueError:
            continue
        rows[pid] = fields[1:]
        children.setdefault(ppid, []).append(pid)
    ordered, pending = [], [root]
    while pending:
        pid = pending.pop(0)
        if pid in rows and pid not in ordered:
            ordered.append(pid)
            pending.extend(sorted(children.get(pid, [])))
    return rows, ordered, None


def _sample_excerpt(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as handle:
            lines = handle.read(262144).splitlines()
    except OSError as error:
        return [f"sample file unavailable: {error}"]
    for index, line in enumerate(lines):
        if line.startswith("Binary Images:"):
            lines = lines[:index]
            break
    if len(lines) <= MAX_SAMPLE_LINES:
        return lines
    for marker in ("Total number in stack", "Sort by top of stack"):
        try:
            summary = lines.index(marker)
        except ValueError:
            continue
        if summary > 200:
            return lines[:200] + ["... [truncated]"] + lines[summary:summary + 40]
        break
    return lines[:MAX_SAMPLE_LINES] + ["... [truncated]"]


def _sample(pid):
    try:
        handle = tempfile.NamedTemporaryFile(
            prefix="swift-test-diagnostics-", suffix=".sample", delete=False)
    except OSError as error:
        return [f"sample file unavailable: {error}"]
    path = handle.name
    handle.close()
    try:
        result = subprocess.run(
            ["/usr/bin/sample", str(pid), "1", "10", "-mayDie", "-file", path],
            capture_output=True, text=True, timeout=5, check=False)
        if result.returncode != 0:
            detail = (result.stderr or result.stdout).strip().splitlines()
            return [f"sample failed: {detail[-1] if detail else result.returncode}"]
        return _sample_excerpt(path)
    except (OSError, subprocess.SubprocessError) as error:
        return [f"sample unavailable: {error}"]
    finally:
        try:
            os.unlink(path)
        except OSError:
            pass


def _diagnose(root, started, last_output, unfinished_test):
    now = time.monotonic()
    stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    _write(f"\n[swift-test-diagnostics] {stamp} no child output for "
           f"{now - last_output:.0f}s (elapsed {now - started:.0f}s).\n")
    if unfinished_test is not None:
        _write("[swift-test-diagnostics] last unfinished Test started event: "
               f"{unfinished_test} (lead, not proof).\n")
    rows, pids, error = _process_tree(root)
    if error:
        _write(f"[swift-test-diagnostics] {error}\n")
        return
    if not pids:
        _write("[swift-test-diagnostics] command is no longer running.\n")
        return
    _write("[swift-test-diagnostics] owned process tree:\n")
    for pid in pids[:MAX_TREE_ROWS]:
        ppid, state, elapsed, cpu, percent, command = rows[pid]
        _write(f"{pid:6d} {ppid:>6} {state:<6} {elapsed:>10} {cpu:>8} "
               f"{percent:>5} {command[:200]}\n")
    if len(pids) > MAX_TREE_ROWS:
        _write(f"... {len(pids) - MAX_TREE_ROWS} more owned processes\n")
    targets = [(pid, rows[pid][-1]) for pid in pids
               if "swiftpm-testing" in os.path.basename(rows[pid][-1])]
    if root in rows and all(pid != root for pid, _ in targets):
        targets.append((root, rows[root][-1]))
    for pid, command in targets[:2]:
        _write(f"[swift-test-diagnostics] sample {pid} ({command[:200]})\n")
        for line in _sample(pid):
            _write(line + "\n")
    _write("[swift-test-diagnostics] end\n")


def main(argv=None, stall_seconds=STALL_SECONDS):
    argv = list(sys.argv[1:] if argv is None else argv)
    if argv[:1] == ["--"]:
        argv = argv[1:]
    if not argv:
        print("usage: swift_test_stall_diagnostics.py -- COMMAND [ARG...]",
              file=sys.stderr)
        return 2
    started = time.monotonic()
    last_output = started
    next_diagnostic = started + stall_seconds
    progress = _TestProgress()
    try:
        child = subprocess.Popen(
            argv, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, bufsize=0,
            env=_child_environment())
    except OSError as error:
        print(f"[swift-test-diagnostics] cannot start command: {error}",
              file=sys.stderr)
        return 127
    fd = child.stdout.fileno()
    os.set_blocking(fd, False)
    try:
        while True:
            # Check the owned command on every pass. A descendant can inherit
            # stdout and keep the pipe readable forever, so exit detection must
            # not depend on the pipe ever going idle.
            if child.poll() is not None:
                # Do not wait for an inherited pipe to close once the owned
                # command has exited. Forward output that is still queued, but
                # bound the drain because a descendant may keep writing forever.
                deadline = time.monotonic() + FINAL_DRAIN_SECONDS
                while time.monotonic() < deadline:
                    try:
                        chunk = os.read(fd, 65536)
                    except BlockingIOError:
                        break
                    if not chunk:
                        break
                    last_output = time.monotonic()
                    progress.feed(chunk)
                    _write(chunk)
                break
            ready, _, _ = select.select([fd], [], [], 0.5)
            if ready:
                try:
                    chunk = os.read(fd, 65536)
                except BlockingIOError:
                    continue
                if not chunk:
                    break
                last_output = time.monotonic()
                progress.feed(chunk)
                _write(chunk)
            else:
                now = time.monotonic()
                if now - last_output >= stall_seconds and now >= next_diagnostic:
                    try:
                        _diagnose(child.pid, started, last_output,
                                  progress.last_unfinished())
                    except Exception as error:
                        _write(f"[swift-test-diagnostics] diagnostic failed: {error}\n")
                    next_diagnostic = time.monotonic() + stall_seconds
    finally:
        child.stdout.close()
    code = child.wait()
    return 128 - code if code < 0 else code


if __name__ == "__main__":
    sys.exit(main())
