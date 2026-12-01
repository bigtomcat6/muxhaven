#!/usr/bin/env python3
"""Bound native CI tests without changing their command, output, or assertions."""
import argparse
import fcntl
import os
from pathlib import Path
import re
import selectors
import signal
import subprocess
import sys
import tempfile
import time

# macOS SwiftPM loads Swift Testing bundles inside its toolchain helper;
# XCTest uses xctest. Executable names still require owned-session membership.
RUNNERS = {'MuxHavenPackageTests', 'MuxHavenPackageTests.xctest',
           'swiftpm-testing-helper', 'xctest'}


def process_inventory():
    inventory = subprocess.run(['/bin/ps', '-ww', '-axo', 'pid=,ppid=,pgid=,comm='],
                               capture_output=True, timeout=1, check=True)
    if len(inventory.stdout) > 1024 * 1024:
        raise ValueError('Process inventory exceeds limit')
    return inventory.stdout.decode('utf-8', errors='replace')


def process_rows(table):
    for line in table.splitlines():
        fields = line.split(None, 3)
        if len(fields) != 4:
            continue
        try:
            pid, parent, pgid = map(int, fields[:3])
        except ValueError:
            continue
        yield pid, parent, pgid, fields[3]


def test_runner_pids(table, session, session_of=os.getsid):
    """The new session contains only descendants of our spawned command.

    Read executable names only, never process arguments or environments. Group
    IDs may differ because SwiftPM gives its test runner a separate group. SID
    membership also finds an orphaned runner if the Swift driver exited.
    """
    matches = []
    for pid, parent, pgid, name in process_rows(table):
        if Path(name).name not in RUNNERS:
            continue
        try:
            if session_of(pid) == session:
                matches.append(pid)
        except OSError:
            continue
    return sorted(set(matches))[:3]


def owned_process_groups(table, session, session_of=os.getsid, group_of=os.getpgid):
    groups = {}
    for pid, parent, pgid, name in process_rows(table):
        try:
            if session_of(pid) == session and group_of(pid) == pgid:
                groups.setdefault(pgid, pid)
        except OSError:
            continue
    return groups


def signal_owned_session(session, signum):
    """Signal only groups with a currently verified member in our new session."""
    if session == os.getsid(0):
        return False  # Never signal the wrapper or its caller's session.
    try:
        groups = owned_process_groups(process_inventory(), session)
    except (OSError, subprocess.SubprocessError, ValueError):
        # Still stop the original driver if inventory is unavailable. Do not
        # guess ownership of subgroups or signal unrelated jobs.
        try:
            if os.getsid(session) == session:
                signal_group(os.getpgid(session), signum)
        except OSError:
            pass
        return False
    for group, member in groups.items():
        try:
            # Revalidate immediately before signaling to reject stale PID rows.
            if os.getsid(member) == session and os.getpgid(member) == group:
                signal_group(group, signum)
        except OSError:
            continue
    return True


def safe_stack_lines(text):
    """Keep bounded symbolic frames; discard headers, args, paths, and images."""
    active, threads = False, []
    current = ('unlabelled', [])
    threads.append(current)
    for line in text.splitlines():
        if line.strip() == 'Call graph:':
            active = True
            continue
        if not active:
            continue
        if line.startswith(('Binary Images:', 'Total number in stack')):
            break
        thread = re.fullmatch(r'\s*[+!:| ]*\d+\s+Thread_(\d+)\b.*', line)
        if thread:
            current = (thread[1], [])
            threads.append(current)
            continue
        frame = re.fullmatch(r'(\s+[+!:| ]*\d+\s+[A-Za-z_~$@?+<\-][^\r\n]{0,400} \(in [A-Za-z0-9_. -]+\)).*', line)
        if not frame:
            continue
        frame = frame[1]
        if any(ord(c) < 32 or ord(c) > 126 for c in frame) or any(
                token in frame for token in ('ghp_', 'github_pat_', 'BEGIN PRIVATE', 'eyJ', '/', '=', '"', "'")):
            continue
        current[1].append(frame)
    def priority(thread):
        symbols = '\n'.join(thread[1]).lower()
        if any(name in symbols for name in ('hostsocket', 'hostrpc', 'blockedwriter')):
            return 0
        if any(name in symbols for name in ('nslock', 'shutdown', 'send')):
            return 1
        return 2
    result, size = [], 0
    # Keep the full bounded Host/RPC chain before routine event-loop threads.
    # Thread boundaries use only numeric IDs; arbitrary queue names are dropped.
    for thread in sorted((thread for thread in threads if thread[1]), key=priority):
        cap = (64, 48, 8)[priority(thread)]
        for line in ['Thread ' + thread[0] + ':'] + thread[1][:cap]:
            size += len(line) + 1
            if len(result) >= 240 or size > 32768:
                return result
            result.append(line)
    return result


def diagnose(session):
    """Run in a separately bounded auxiliary process, never on the read loop."""
    try:
        pids = test_runner_pids(process_inventory(), session)
        if not pids:
            print('[test-watchdog] No exact native test runner found in the owned session', file=sys.stderr, flush=True)
        for pid in pids:
            # Revalidate immediately before sampling; do not sample other jobs.
            if os.getsid(pid) != session:
                continue
            with tempfile.TemporaryDirectory(prefix='muxhaven-test-sample-') as directory:
                output = Path(directory) / 'sample.txt'
                sampled = subprocess.run(['/usr/bin/sample', str(pid), '1', '10', '-file', str(output)],
                                         capture_output=True, timeout=5)
                if sampled.returncode != 0 or not output.exists():
                    print('[test-watchdog] Native test stack sample unavailable', file=sys.stderr, flush=True)
                    continue
                with output.open('rb') as source:
                    text = source.read(256 * 1024).decode('utf-8', errors='replace')
                frames = safe_stack_lines(text)
                print(f'[test-watchdog] Native test runner stack pid={pid}', file=sys.stderr, flush=True)
                for frame in frames:
                    print('[test-watchdog stack] ' + frame, file=sys.stderr, flush=True)
                if not frames:
                    print('[test-watchdog] No allowlisted symbolic stack frames', file=sys.stderr, flush=True)
    except (OSError, subprocess.SubprocessError, ValueError):
        # Raw sample output, command lines and error details never reach CI logs.
        print('[test-watchdog] Native test stack diagnostic unavailable', file=sys.stderr, flush=True)
    return 0


def signal_group(group, signum):
    try:
        os.killpg(group, signum)
    except ProcessLookupError:
        pass


def run_child(command, *, hard_timeout=1200, sample_after=120, silence_timeout=300,
              terminate_grace=10, diagnostic_timeout=20, output_stall_timeout=10,
              max_buffer=1024 * 1024, diagnostic_command=None):
    if not command or not (hard_timeout > 0 and 0 < sample_after < silence_timeout) or not (
            0 < terminate_grace <= 30 and 0 < diagnostic_timeout <= 30
            and 0 < output_stall_timeout <= 30 and max_buffer > 0):
        raise ValueError('Invalid native test watchdog configuration')
    selector = selectors.DefaultSelector()
    buffers, output_flags, output_progress = {1: bytearray(), 2: bytearray()}, {}, {}
    child = diagnostic = None
    sampled = False
    diagnostic_started = None
    failure = None
    stopping = killed = None
    started = last_output = time.monotonic()
    child_streams = set()
    interruption, previous_handlers = None, {}

    def interrupted(signum, frame):
        nonlocal interruption
        interruption = signum

    def queue(message):
        buffers[2].extend(('[test-watchdog] ' + message + '\n').encode('ascii'))

    def stop(reason, code=124):
        nonlocal failure, stopping
        if failure is None:
            failure, stopping = code, time.monotonic()
            queue(reason)
            if not signal_owned_session(child.pid, signal.SIGTERM):
                queue('Owned session inventory unavailable; subgroup cleanup could not be verified')

    def register(process, kind):
        for stream, target in ((process.stdout, 1), (process.stderr, 2)):
            os.set_blocking(stream.fileno(), False)
            selector.register(stream, selectors.EVENT_READ, (kind, target))
            if kind == 'child':
                child_streams.add(stream)

    try:
        for signum in (signal.SIGTERM, signal.SIGINT):
            previous_handlers[signum] = signal.signal(signum, interrupted)
        for target in buffers:
            output_flags[target] = fcntl.fcntl(target, fcntl.F_GETFL)
            fcntl.fcntl(target, fcntl.F_SETFL, output_flags[target] | os.O_NONBLOCK)
            output_progress[target] = started
        try:
            child = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                     start_new_session=True, bufsize=0)
        except OSError:
            queue('Native test command could not start')
            failure = 127
        if child is not None:
            register(child, 'child')
        while child is not None:
            now = time.monotonic()
            status = child.poll()
            finished = status is not None and not child_streams
            if interruption is not None and failure is None:
                stop('Native test wrapper interrupted', 128 + interruption)
            if failure is None and not finished:
                if now - started >= hard_timeout:
                    stop('Native test hard deadline exceeded')
                elif now - last_output >= silence_timeout:
                    stop('Native test no output timeout exceeded')
                elif not sampled and now - last_output >= sample_after:
                    sampled = True
                    diagnostic_started = now
                    try:
                        diagnostic = subprocess.Popen(diagnostic_command or [sys.executable, str(Path(__file__).resolve()),
                                                        '--diagnose-session', str(child.pid)],
                                                      stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                                      start_new_session=True, bufsize=0)
                        register(diagnostic, 'diagnostic')
                    except OSError:
                        queue('Native test diagnostic could not start')
            if diagnostic is not None and diagnostic.poll() is None and now - diagnostic_started >= diagnostic_timeout:
                signal_group(diagnostic.pid, signal.SIGKILL)
                queue('Native test diagnostic time budget exceeded')
                diagnostic_started = float('inf')  # Exactly one timeout report.
            if stopping is not None and killed is None and now - stopping >= terminate_grace:
                if not signal_owned_session(child.pid, signal.SIGKILL):
                    queue('Owned session inventory unavailable during final cleanup')
                killed = now
            for target, pending in buffers.items():
                if not pending:
                    output_progress[target] = now
                    continue
                try:
                    sent = os.write(target, pending[:65536])
                    del pending[:sent]
                    output_progress[target] = now
                except BlockingIOError:
                    pass
                except BrokenPipeError:
                    pending.clear()
                    stop('Native test output forwarding pipe closed', 125)
                if len(pending) > max_buffer or now - output_progress[target] >= output_stall_timeout:
                    stop('Native test output forwarding stalled', 125)
                    # After failing, bound memory and draining time even if the
                    # CI log consumer stopped. No read/write thread can block.
                    del pending[max_buffer:]
            if finished and not any(buffers.values()):
                break
            if killed is not None and now - killed >= .5:
                break  # Escaped descendants or blocked consumers cannot hang us.
            for key, _ in selector.select(.03):
                stream = key.fileobj
                kind, target = key.data
                try:
                    chunk = os.read(stream.fileno(), 65536)
                except BlockingIOError:
                    continue
                if not chunk:
                    selector.unregister(stream)
                    child_streams.discard(stream)
                    stream.close()
                else:
                    buffers[target].extend(chunk)
                    if kind == 'child':
                        last_output = time.monotonic()
        # Spawn failure still has a bounded, safe diagnostic to deliver.
        if child is None and buffers[2]:
            try:
                os.write(2, buffers[2])
            except (BlockingIOError, BrokenPipeError):
                pass
        status = child.poll() if child is not None else 127
        return failure if failure is not None else (status if status >= 0 else 128 - status)
    finally:
        # Always clean owned groups, including a sampler still running when the
        # tests finish, and close inherited pipes without waiting on reader tasks.
        for process in (diagnostic, child):
            if process is None:
                continue
            if process is child:
                signal_owned_session(process.pid, signal.SIGKILL)
            else:
                signal_group(process.pid, signal.SIGKILL)
            for stream in (process.stdout, process.stderr):
                if stream is not None and not stream.closed:
                    stream.close()
            try:
                process.wait(timeout=1)
            except subprocess.TimeoutExpired:
                pass
        selector.close()
        for target, flags in output_flags.items():
            fcntl.fcntl(target, fcntl.F_SETFL, flags)
        for signum, handler in previous_handlers.items():
            signal.signal(signum, handler)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--hard-timeout', type=float, default=1200)
    parser.add_argument('--sample-after', type=float, default=120)
    parser.add_argument('--silence-timeout', type=float, default=300)
    parser.add_argument('--diagnose-session', type=int)
    parser.add_argument('command', nargs=argparse.REMAINDER)
    args = parser.parse_args()
    if args.diagnose_session is not None:
        return diagnose(args.diagnose_session)
    command = args.command[1:] if args.command[:1] == ['--'] else args.command
    try:
        return run_child(command, hard_timeout=args.hard_timeout, sample_after=args.sample_after,
                         silence_timeout=args.silence_timeout)
    except (OSError, ValueError):
        print('[test-watchdog] Invalid native test watchdog setup', file=sys.stderr, flush=True)
        return 125


if __name__ == '__main__':
    raise SystemExit(main())
