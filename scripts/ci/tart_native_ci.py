#!/usr/bin/env python3
"""TRIAL: one disposable Tart job, with a caller-owned end-to-end deadline."""
import argparse
import contextlib
import json
import math
import os
from pathlib import Path
import re
import selectors
import signal
import stat
import subprocess
import sys
import time
import uuid


JOB = re.compile(r'[0-9]{8}T[0-9]{6}-[a-f0-9]{8}')
REQUEST = re.compile(r'[a-f0-9]{32}')
TERMINAL = {'completed', 'unavailable', 'cancelled', 'timed_out'}
CLEANUP_SECONDS = 5.0
# These commands deliberately share cwd and .build; this is not Cloud preflight.
DEFAULT_PROGRAM = '''import json, os, pathlib, subprocess, sys, time
stages = []
for command in (['swift', 'test'], ['swift', 'build'], ['swift', 'build', '--product', 'MuxHavenMac']):
    started = time.monotonic()
    code = subprocess.run(command).returncode
    stages.append(dict(command=command, seconds=time.monotonic()-started, exit_code=code))
    (pathlib.Path(os.environ['TART_CI_ARTIFACTS_DIR'])/'native-check-stages.json').write_text(json.dumps(stages))
    print(json.dumps(stages[-1]), flush=True)
    if code: sys.exit(code)
'''


class Observations:
    def __init__(self, started):
        self.started = started
        self.request = self.job = self.final = None
        self.events = []
        self.marks = {}
        self.cancel_requested = False

    def event(self, name):
        seconds = time.monotonic()-self.started
        self.events.append({'event': name, 'seconds': round(seconds, 6)})
        self.marks.setdefault(name, seconds)

    def line(self, line):
        if line.startswith('Submission request: '):
            value = line.removeprefix('Submission request: ')
            if REQUEST.fullmatch(value) and self.request is None:
                self.request = value
                self.event('submit_started')
        elif line.startswith('Tart job: '):
            value = line.removeprefix('Tart job: ').partition(';')[0]
            if self.request and JOB.fullmatch(value) and self.job is None:
                self.job = value
                self.event('submit_returned')
        elif ': ' in line and line.partition(': ')[0] in TERMINAL | {'queued', 'running'}:
            status, _, phase = line.partition(': ')
            # Do not copy arbitrary host error text into the structured receipt.
            known = {'waiting for the single VM slot', 'cloning golden VM',
                     'waiting for guest GUI session', 'running command',
                     'stopping and removing own temporary VM', 'command completed'}
            self.event(status+': '+(phase if phase in known else 'UNKNOWN'))
            if status in TERMINAL:
                self.event('fetch_started')
        elif line.startswith('{'):
            try:
                state = json.loads(line)
                if isinstance(state, dict) and state.get('job') == self.job:
                    self.final = state
            except ValueError:
                pass  # Other command output is not status evidence.


def stop_client(process):
    """Let the official polling-loop handler cancel; bound all other phases too."""
    if process.poll() is None:
        with contextlib.suppress(ProcessLookupError):
            process.send_signal(signal.SIGINT)
        try:
            process.wait(timeout=0.25)
        except subprocess.TimeoutExpired:
            pass
    # Only the session created for this client, including blocked SSH children.
    with contextlib.suppress(ProcessLookupError):
        os.killpg(process.pid, signal.SIGKILL)
    process.wait(timeout=0.25)


def control(client, arguments, deadline):
    remaining = min(1.0, deadline-time.monotonic())
    if remaining <= 0:
        return None
    process = subprocess.Popen([sys.executable, '-B', str(client), *arguments],
                               stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                               start_new_session=True)
    try:
        stdout, _ = process.communicate(timeout=remaining)
        if process.returncode == 0 and len(stdout) <= 2*1024*1024:
            return json.loads(stdout)
    except (subprocess.TimeoutExpired, ValueError):
        pass
    finally:
        with contextlib.suppress(ProcessLookupError):
            os.killpg(process.pid, signal.SIGKILL)
        process.wait(timeout=0.25)
        process.stdout.close()
    return None


def cancel_owned(client, observed, deadline):
    if observed.request is None:
        return 'NO_SUBMISSION_OBSERVED'
    if observed.job is None:
        states = control(client, ['list'], deadline)
        matches = [s for s in states if isinstance(s, dict) and
                   s.get('request_id') == observed.request and
                   isinstance(s.get('job'), str) and JOB.fullmatch(s['job'])] if isinstance(states, list) else []
        if len(matches) == 1:
            observed.job = matches[0]['job']
            observed.event('job_recovered_by_exact_request')
    if observed.job is None:
        return 'CANCEL_REQUESTED_UNCONFIRMED'
    # The run client's diagnostic phrase does not check transport success.
    result = control(client, ['cancel', observed.job], deadline)
    observed.cancel_requested = (isinstance(result, dict) and
                                 result.get('job') == observed.job and
                                 result.get('cancellation_requested') is True)
    state = control(client, ['status', observed.job], deadline)
    if (isinstance(state, dict) and state.get('job') == observed.job and
            state.get('request_id') == observed.request and state.get('status') in TERMINAL and
            valid_times(state, 'created_at', 'finished_at', 'updated_at') and
            'cleanup_warning' not in state and
            not (isinstance(observed.final, dict) and 'cleanup_warning' in observed.final)):
        return 'TERMINAL_OBSERVED'
    return 'CANCEL_REQUESTED_UNCONFIRMED'


def valid_times(record, *keys):
    values = [record.get(key) for key in keys]
    return (all(type(value) in (float, int) and math.isfinite(value) and value > 0 for value in values)
            and all(first <= last for first, last in zip(values, values[1:])))


def evidence(output, observed, command):
    """Host-owned artifact metadata must bind this submission and guest result."""
    def read(name):
        path = output/name
        descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(descriptor) as file:
            info = os.fstat(file.fileno())
            if not stat.S_ISREG(info.st_mode) or info.st_size > 2*1024*1024:
                raise ValueError('Invalid metadata file')
            return json.load(file)
    state = read('status.json')
    manifest = read('source-manifest.json')
    if (not isinstance(state, dict) or not isinstance(manifest, dict) or
            state.get('job') != observed.job or state.get('request_id') != observed.request or
            state.get('status') not in TERMINAL or not isinstance(manifest.get('files'), dict) or
            'commit' not in manifest or state.get('source_commit') != manifest['commit'] or
            not isinstance(observed.final, dict) or
            not valid_times(state, 'created_at', 'finished_at', 'updated_at') or
            not valid_times(observed.final, 'created_at', 'finished_at', 'updated_at') or
            'cleanup_warning' in state or 'cleanup_warning' in observed.final or
            any(state.get(key) != observed.final.get(key) for key in
                ('job', 'request_id', 'status', 'exit_code', 'created_at', 'finished_at',
                 'updated_at', 'source_commit', 'command_started'))):
        raise ValueError('Missing or mismatched host provenance')
    guest = None
    if state['status'] == 'completed':
        guest = read('guest/guest-result.json')
        if (not isinstance(guest, dict) or guest.get('job') != observed.job or
                guest.get('source_commit') != manifest['commit'] or guest.get('command') != command or
                not valid_times(guest, 'started_at', 'finished_at') or 'cleanup_warning' in guest or
                type(state.get('exit_code')) is not int or
                type(guest.get('exit_code')) is not int or guest['exit_code'] != state.get('exit_code') or
                guest.get('infrastructure_error') or state.get('command_started') is not True):
            raise ValueError('Missing or mismatched guest provenance')
    return guest


class BudgetExpired(Exception):
    """A POSIX timer also interrupts blocking provenance/receipt I/O and parsing."""


class ClientFailed(Exception):
    """Preserve the official failure code while taking the bounded cleanup path."""


def diagnostic(message):
    # Error reporting must not wait on a blocked caller's stderr pipe.
    with contextlib.suppress(OSError, ValueError):
        descriptor = sys.stderr.fileno()
        blocking = os.get_blocking(descriptor)
        try:
            os.set_blocking(descriptor, False)
            os.write(descriptor, (message+'\n').encode())
        finally:
            os.set_blocking(descriptor, blocking)


def main(argv=None):
    started = time.monotonic()  # Same process/clock for every caller-side stage.
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--budget-seconds', type=float, required=True)
    parser.add_argument('--source', type=Path, default=Path(__file__).resolve().parents[2])
    parser.add_argument('--output', type=Path)
    parser.add_argument('--client', type=Path, default=Path.home()/'.agents/skills/tart-macos-ci/scripts/tart_ci.py')
    parser.add_argument('--include', action='append', default=[])
    parser.add_argument('command', nargs=argparse.REMAINDER)
    args = parser.parse_args(argv)
    if not math.isfinite(args.budget_seconds) or args.budget_seconds <= 0:
        parser.error('--budget-seconds must be finite and positive')
    deadline = started+args.budget_seconds
    output = (args.output or Path.cwd()/'tart-ci-results'/uuid.uuid4().hex).absolute()
    receipt_path = Path(str(output)+'.receipt.json')
    command = args.command[1:] if args.command[:1] == ['--'] else args.command
    command = command or ['/usr/bin/python3', '-c', DEFAULT_PROGRAM]
    observed = Observations(started)
    code, cleanup, guest = 77, 'NOT_NEEDED', None
    process = None
    buffer = b''
    selector = selectors.DefaultSelector()
    receipt_identity = None
    work_finished = None

    def drain():
        nonlocal buffer
        chunk = os.read(process.stdout.fileno(), 65536)
        buffer += chunk
        if len(buffer) > 2*1024*1024:
            raise ValueError('Client output line exceeds metadata limit')
        while b'\n' in buffer:
            line, buffer = buffer.split(b'\n', 1)
            observed.line(line.decode('utf-8', errors='replace'))
        return bool(chunk)

    def release_client():
        if process is not None:
            stop_client(process)
            with contextlib.suppress(BlockingIOError, OSError, ValueError):
                while drain():
                    pass
            process.stdout.close()
        selector.close()

    def finish():
        nonlocal receipt_identity
        marks = observed.marks
        def interval(first, last):
            return round(marks[last]-marks[first], 6) if first in marks and last in marks else 'UNKNOWN'
        timings = {
            'prepare_and_doctor_seconds': round(marks['submit_started'], 6) if 'submit_started' in marks else 'UNKNOWN',
            'upload_and_submit_seconds': interval('submit_started', 'submit_returned'),
            'queue_boot_execution_cleanup_seconds': interval('submit_returned', 'fetch_started'),
            'submit_to_command_observed_seconds': interval('submit_started', 'running: running command'),
            'queue_seconds': 'UNKNOWN', 'boot_seconds': 'UNKNOWN',
            'fetch_seconds': interval('fetch_started', 'client_returned'),
            'command_seconds': 'UNKNOWN', 'guest_prepare_and_command_seconds': 'UNKNOWN'}
        if guest is not None:
            timings['guest_prepare_and_command_seconds'] = guest['finished_at']-guest['started_at']
        receipt = dict(trial=True, exit_code=code, requested_budget_seconds=args.budget_seconds,
                       total_seconds=round(time.monotonic()-started, 6),
                       work_seconds=round(work_finished-started, 6),
                       cleanup_overhead_seconds=round(time.monotonic()-work_finished, 6),
                       cleanup_limit_seconds=CLEANUP_SECONDS, cleanup=cleanup,
                       cancellation_acknowledged=observed.cancel_requested,
                       request_id=observed.request, job_id=observed.job,
                       phase_events=observed.events, timings=timings)
        encoded = json.dumps(receipt)+'\n'
        receipt_path.parent.mkdir(parents=True, exist_ok=True)
        flags = os.O_WRONLY | os.O_NOFOLLOW | os.O_NONBLOCK
        descriptor = os.open(receipt_path, flags | (os.O_CREAT | os.O_EXCL if receipt_identity is None else 0), 0o600)
        try:
            # No buffered flush may restart the blocked write while unwinding
            # the deadline exception; descriptor ownership ends here.
            info = os.fstat(descriptor)
            identity = (info.st_dev, info.st_ino)
            if not stat.S_ISREG(info.st_mode) or (receipt_identity is not None and identity != receipt_identity):
                raise ValueError('Receipt is not the owned regular file')
            receipt_identity = identity
            os.ftruncate(descriptor, 0)
            pending = memoryview(encoded.encode())
            while pending:
                pending = pending[os.write(descriptor, pending):]
        finally:
            os.close(descriptor)
        # Unbuffered output avoids a second, unbounded interpreter-exit flush.
        pending = memoryview(encoded.encode())
        while pending:
            pending = pending[os.write(sys.stdout.fileno(), pending):]

    def alarm(signum, frame):
        raise BudgetExpired()

    previous_alarm = signal.signal(signal.SIGALRM, alarm)
    timer_started = time.monotonic()
    previous_timer = signal.setitimer(signal.ITIMER_REAL, max(0.000001, deadline-time.monotonic()))
    previous_interrupt = signal.getsignal(signal.SIGINT)
    try:
        try:
            if output.is_symlink() or receipt_path.exists() or (output.exists() and any(output.iterdir())):
                raise ValueError('Use a fresh output/receipt path')
            remaining = math.floor(deadline-time.monotonic())
            if remaining < 1:
                raise subprocess.TimeoutExpired('before submission', args.budget_seconds)
            raw = [sys.executable, '-B', str(args.client), 'run', '--source', str(args.source),
                   '--output', str(output), '--timeout', str(min(3600, remaining))]
            for include in args.include:
                raw += ['--include', include]
            process = subprocess.Popen([*raw, '--', *command], stdout=subprocess.PIPE,
                                       stderr=subprocess.STDOUT, start_new_session=True)
            os.set_blocking(process.stdout.fileno(), False)
            selector.register(process.stdout, selectors.EVENT_READ)
            while selector.get_map():
                remaining = deadline-time.monotonic()
                if remaining <= 0:
                    raise subprocess.TimeoutExpired('whole Tart chain', args.budget_seconds)
                for key, _ in selector.select(min(remaining, 0.1)):
                    if not drain():
                        selector.unregister(key.fileobj)
            code = process.wait(timeout=max(0.001, deadline-time.monotonic()))
            observed.event('client_returned')
            if time.monotonic() >= deadline:
                raise subprocess.TimeoutExpired('result retrieval', args.budget_seconds)
            if code not in (0, 1, 75, 77, 124, 130):
                code = 75 if observed.request else 77
            if code not in (0, 1):
                raise ClientFailed()
            guest = evidence(output, observed, command)
            if guest is None or code != (0 if guest['exit_code'] == 0 else 1):
                raise ValueError('Client result contradicts guest evidence')
            if time.monotonic() >= deadline:
                raise subprocess.TimeoutExpired('provenance validation', args.budget_seconds)
            work_finished = time.monotonic()
            release_client()
            finish()
            if time.monotonic() >= deadline:
                raise BudgetExpired()
            return code
        except (BudgetExpired, subprocess.TimeoutExpired, KeyboardInterrupt) as exc:
            code = 130 if isinstance(exc, KeyboardInterrupt) else 124
        except (OSError, ValueError, TypeError, KeyError):
            code = 75 if observed.request else 77
        except ClientFailed:
            pass
        # One total allowance covers local release, exact-own cancellation AND
        # the failure receipt. Never renew it after a blocked operation.
        work_finished = time.monotonic()
        cleanup_deadline = work_finished+CLEANUP_SECONDS
        signal.signal(signal.SIGINT, signal.SIG_IGN)
        signal.setitimer(signal.ITIMER_REAL, max(0.000001, cleanup_deadline-time.monotonic()))
        cleanup = 'CANCEL_REQUESTED_UNCONFIRMED'
        try:
            release_client()
            if process is not None or observed.request:
                cleanup = cancel_owned(args.client, observed, cleanup_deadline)
            else:
                cleanup = 'NO_SUBMISSION_OBSERVED'
            finish()
        except (OSError, ValueError, TypeError, BudgetExpired, subprocess.TimeoutExpired):
            diagnostic('Receipt/output not confirmed; discard any partial/stale receipt; cleanup may be unconfirmed. '
                       'Retain exact request/job IDs: '+str(observed.request)+' / '+str(observed.job))
            if code not in (124, 130):
                code = 124 if time.monotonic() >= deadline else 75
        return code
    finally:
        signal.setitimer(signal.ITIMER_REAL, 0)
        signal.signal(signal.SIGINT, previous_interrupt)
        signal.signal(signal.SIGALRM, previous_alarm)
        if previous_timer[0]:
            signal.setitimer(signal.ITIMER_REAL,
                             max(0.000001, previous_timer[0]-(time.monotonic()-timer_started)), previous_timer[1])


if __name__ == '__main__':
    sys.exit(main())
