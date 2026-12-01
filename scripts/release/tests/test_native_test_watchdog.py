"""Exercise the native-test watchdog using Python subprocesses only."""
import importlib.util
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

SCRIPT = Path(__file__).resolve().parents[3] / 'ci_scripts/native-test-watchdog.py'
if SCRIPT.exists():
    spec = importlib.util.spec_from_file_location('native_watchdog', SCRIPT)
    watchdog = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(watchdog)
else:
    watchdog = None

BOOTSTRAP = '''
import importlib.util,json,sys,time
from pathlib import Path
s=importlib.util.spec_from_file_location('watchdog',sys.argv[1])
m=importlib.util.module_from_spec(s);s.loader.exec_module(m)
time.sleep(float(sys.argv[5]))
if sys.argv[6]: Path(sys.argv[6]).write_text(str(time.clock_gettime(time.CLOCK_MONOTONIC)))
raise SystemExit(m.run_child(json.loads(sys.argv[3]),diagnostic_command=json.loads(sys.argv[4]),**json.loads(sys.argv[2])))
'''


FIXTURE_STARTUP_TIMEOUT = 10


class NativeWatchdogTests(unittest.TestCase):
    def setUp(self):
        self.assertIsNotNone(watchdog, 'Native test watchdog has not been implemented')

    def command(self, code, diagnostic='pass', *, bootstrap_delay=0, fixture_ready=None, **options):
        # The release runner has one CPU. Interpreter startup and scheduling
        # must fit inside fixture budgets, independent of watchdog semantics.
        settings = dict(hard_timeout=8, sample_after=1, silence_timeout=3,
                        terminate_grace=.5, diagnostic_timeout=2, output_stall_timeout=1)
        settings.update(options)
        return [sys.executable, '-c', BOOTSTRAP, str(SCRIPT), json.dumps(settings),
                json.dumps([sys.executable, '-c', code]),
                json.dumps([sys.executable, '-c', diagnostic]), str(bootstrap_delay),
                str(fixture_ready) if fixture_ready is not None else '']

    def invoke(self, code, **options):
        return subprocess.run(self.command(code, **options), capture_output=True, timeout=12)

    def test_streams_stdout_and_stderr_bytes_without_newline_or_utf8_assumptions(self):
        result = self.invoke("import os;os.write(1,b'out\\xff');os.write(2,b'err\\xfe')")
        self.assertEqual(result.returncode, 0)
        self.assertEqual(result.stdout, b'out\xff')
        self.assertEqual(result.stderr, b'err\xfe')

    def test_preserves_child_failure_and_signal_status(self):
        self.assertEqual(self.invoke('raise SystemExit(7)').returncode, 7)
        result = self.invoke('import os,signal;os.kill(os.getpid(),signal.SIGTERM)')
        self.assertEqual(result.returncode, 128 + signal.SIGTERM)

    def test_no_output_timeout_terminates_silent_command_with_explicit_failure(self):
        self.assert_silent_timeout()

    def test_silent_timeout_exit_budget_excludes_cold_bootstrap(self):
        self.assert_silent_timeout(bootstrap_delay=2.2)

    def assert_silent_timeout(self, *, bootstrap_delay=0):
        with tempfile.TemporaryDirectory() as directory:
            initialized = Path(directory) / 'watchdog-initialized'
            # macOS Python 3.9's monotonic() origin is process-local; use the shared OS clock.
            before = time.clock_gettime(time.CLOCK_MONOTONIC)
            result = self.invoke('import time;time.sleep(10)', sample_after=.08, silence_timeout=.25,
                                 bootstrap_delay=bootstrap_delay, fixture_ready=initialized)
            finished = time.clock_gettime(time.CLOCK_MONOTONIC)
            self.assertTrue(initialized.exists(), 'Watchdog fixture did not initialize')
            started = float(initialized.read_text())
            self.assertLessEqual(before, started)
            self.assertLessEqual(started, finished)
            self.assertEqual(result.returncode, 124)
            self.assertIn(b'no output timeout', result.stderr)
            # Keep the original exit budget, measured after Python/module startup.
            self.assertLess(finished - started, 2)

    def test_hard_deadline_applies_even_when_command_continues_printing(self):
        result = self.invoke('import os,time\nwhile True: os.write(1,b".");time.sleep(.03)',
                             hard_timeout=2, sample_after=.5, silence_timeout=3)
        self.assertEqual(result.returncode, 124)
        self.assertIn(b'hard deadline', result.stderr)
        self.assertGreater(len(result.stdout), 1)

    def test_stderr_partial_writes_count_as_output(self):
        # Total output lasts longer than the silence limit, while each partial
        # write is comfortably inside it. Ignoring stderr must still fail.
        result = self.invoke('import os,time\nfor _ in range(12): os.write(2,b".");time.sleep(.25)',
                             sample_after=.5, silence_timeout=2)
        self.assertEqual(result.returncode, 0)
        self.assertEqual(result.stdout, b'')
        # Sampling may legitimately time out; partial child bytes must still be exact.
        notice = b'[test-watchdog] Native test diagnostic time budget exceeded\n'
        self.assertIn(result.stderr.count(notice), (0, 1))
        self.assertEqual(result.stderr.replace(notice, b'', 1), b'.' * 12)

    def test_sampling_happens_once_despite_multiple_silent_periods(self):
        with tempfile.TemporaryDirectory() as directory:
            receipt = str(Path(directory) / 'sampled')
            child = ('import os,time\n'
                     'os.write(1,b"start")\n'
                     f'while not os.path.exists({receipt!r}): time.sleep(.01)\n'
                     'os.write(1,b"again");time.sleep(1.25)')
            diagnostic = ('import os\n'
                          'os.write(2,b"SAFE_SAMPLE\\n")\n'
                          f'open({receipt!r},"w").close()')
            result = self.invoke(child, diagnostic=diagnostic, sample_after=.5)
            self.assertEqual(result.returncode, 0)
            self.assertEqual(result.stdout, b'startagain')
            self.assertTrue(Path(receipt).exists())
            self.assertEqual(result.stderr.count(b'SAFE_SAMPLE'), 1)

    def test_hung_sampler_never_blocks_test_deadline_or_wrapper_exit(self):
        result = self.invoke('import time;time.sleep(.4)', sample_after=.08, diagnostic_timeout=.1,
                             diagnostic='import signal,time;signal.signal(signal.SIGTERM,signal.SIG_IGN);time.sleep(10)')
        self.assertEqual(result.returncode, 0)
        self.assertIn(b'diagnostic time budget', result.stderr)

    def test_owned_process_group_gets_term_and_ignoring_parent_is_killed(self):
        with tempfile.TemporaryDirectory() as directory:
            receipt = str(Path(directory) / 'descendant-terminated')
            child = ('import os,signal,time\n'
                     f'path={receipt!r}\n'
                     'pid=os.fork()\n'
                     'if pid==0:\n'
                     ' def stopped(*_):\n'
                     '  open(path,"w").write("TERM");raise SystemExit(0)\n'
                     ' signal.signal(signal.SIGTERM,stopped)\n'
                     'else: signal.signal(signal.SIGTERM,signal.SIG_IGN)\n'
                     'time.sleep(10)')
            result = self.invoke(child, sample_after=.5, silence_timeout=2)
            self.assertEqual(result.returncode, 124)
            self.assertEqual(Path(receipt).read_text(), 'TERM')

    def test_inherited_output_pipe_cannot_hide_hanging_descendant_after_parent_exit(self):
        with tempfile.TemporaryDirectory() as directory:
            receipt = Path(directory) / 'forked'
            child = ('import os,time\n'
                     'if os.fork()==0: time.sleep(10)\n'
                     f'else:\n open({str(receipt)!r},"w").close();os._exit(0)')
            result = self.invoke(child, sample_after=.5, silence_timeout=2)
            self.assertTrue(receipt.exists(), 'The parent must actually fork before this tests inherited output')
            self.assertEqual(result.returncode, 124)
            self.assertIn(b'no output timeout', result.stderr)

    def test_wrapper_cancellation_terminates_owned_child_group(self):
        for signum in (signal.SIGTERM, signal.SIGINT):
            with self.subTest(signum=signum):
                self.assert_wrapper_cancellation(signum)

    def test_wrapper_cancellation_after_cold_bootstrap(self):
        for signum in (signal.SIGTERM, signal.SIGINT):
            with self.subTest(signum=signum):
                self.assert_wrapper_cancellation(signum, bootstrap_delay=2.2)

    def assert_wrapper_cancellation(self, signum, *, bootstrap_delay=0):
        with tempfile.TemporaryDirectory() as directory:
            ready = Path(directory) / 'ready'
            stopped = Path(directory) / 'stopped'
            code = ('import os,signal,time\n'
                    'pid=os.fork()\n'
                    'if pid!=0:\n'
                    ' signal.signal(signal.SIGTERM,signal.SIG_IGN);time.sleep(10);raise SystemExit(0)\n'
                    'os.setpgid(0,0)\n'
                    f'def stop(*_): open({str(stopped)!r},"w").write("TERM");raise SystemExit(0)\n'
                    'signal.signal(signal.SIGTERM,stop)\n'
                    f'with open({str(ready) + ".tmp"!r},"w") as receipt: receipt.write(str(os.getpid()))\n'
                    f'os.replace({str(ready) + ".tmp"!r},{str(ready)!r})\n'
                    'time.sleep(10)')
            process = subprocess.Popen(self.command(code, bootstrap_delay=bootstrap_delay), stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            owned_pid = None
            try:
                deadline = time.monotonic() + FIXTURE_STARTUP_TIMEOUT
                while not ready.exists() and process.poll() is None and time.monotonic() < deadline:
                    time.sleep(.01)
                self.assertTrue(ready.exists())
                owned_pid = int(ready.read_text())
                process.send_signal(signum)
                process.communicate(timeout=2)
                self.assertEqual(process.returncode, 128 + signum)
                self.assertEqual(stopped.read_text(), 'TERM')
            finally:
                if owned_pid is not None:
                    try: os.kill(owned_pid, signal.SIGKILL)
                    except ProcessLookupError: pass
                if process.poll() is None:
                    process.kill()
                    process.communicate(timeout=2)

    def test_separate_process_group_same_session_is_discovered_and_terminated(self):
        with tempfile.TemporaryDirectory() as directory:
            ready = Path(directory) / 'ready'
            stopped = Path(directory) / 'stopped'
            code = ('import json,os,signal,time\n'
                    'pid=os.fork()\n'
                    'if pid!=0:\n'
                    ' signal.signal(signal.SIGTERM,signal.SIG_IGN);time.sleep(10);raise SystemExit(0)\n'
                    'os.setpgid(0,0)\n'
                    f'def stop(*_): open({str(stopped)!r},"w").write("TERM");raise SystemExit(0)\n'
                    'signal.signal(signal.SIGTERM,stop)\n'
                    f'with open({str(ready) + ".tmp"!r},"w") as receipt: receipt.write(json.dumps([os.getpid(),os.getppid(),os.getpgrp(),os.getsid(0)]))\n'
                    f'os.replace({str(ready) + ".tmp"!r},{str(ready)!r})\n'
                    'time.sleep(10)')
            process = subprocess.Popen(self.command(code, sample_after=.5, silence_timeout=2), stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            owned_pid = None
            try:
                deadline = time.monotonic() + FIXTURE_STARTUP_TIMEOUT
                while (not ready.exists() or not ready.read_text()) and time.monotonic() < deadline:
                    time.sleep(.01)
                owned_pid, parent, group, session = json.loads(ready.read_text())
                self.assertNotEqual(group, session)
                table = f'{owned_pid} {parent} {group} /long/build/path/MuxHavenPackageTests.xctest\n'
                self.assertEqual(watchdog.test_runner_pids(table, session), [owned_pid])
                process.communicate(timeout=5)
                self.assertEqual(process.returncode, 124)
                self.assertEqual(stopped.read_text(), 'TERM')
            finally:
                if owned_pid is not None:
                    try: os.kill(owned_pid, signal.SIGKILL)
                    except ProcessLookupError: pass
                if process.poll() is None:
                    process.kill()
                process.communicate(timeout=2)

    def test_blocked_ci_output_pipe_does_not_block_watchdog(self):
        with tempfile.TemporaryDirectory() as directory:
            ready = Path(directory) / 'writer-ready'
            child = f'import os;open({str(ready)!r},"wb").close();os.write(1,b"x"*4000000)'
            process = subprocess.Popen(self.command(child, max_buffer=65536, output_stall_timeout=.1),
                                       stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            try:
                # Leave stdout undrained. Start the original exit deadline once
                # the actual writer has initialized, rather than at wrapper exec.
                deadline = time.monotonic() + FIXTURE_STARTUP_TIMEOUT
                while not ready.exists() and process.poll() is None and time.monotonic() < deadline:
                    time.sleep(.01)
                self.assertTrue(ready.exists(), 'Blocked-output writer did not finish initialization')
                self.assertEqual(process.wait(timeout=3), 125)
                _, error = process.communicate(timeout=1)
                self.assertIn(b'output forwarding', error)
            finally:
                if process.poll() is None:
                    process.kill()
                    process.communicate()

    def test_sampling_targets_only_exact_test_executables_in_owned_group(self):
        table = ('100 1 100 /usr/bin/swift\n'
                 '101 100 100 /tmp/MuxHavenPackageTests.xctest\n'
                 '102 101 100 /tmp/muxhaven-host\n'
                 '103 1 103 /tmp/MuxHavenPackageTests.xctest\n'
                 '104 100 100 /tmp/UnrelatedPackageTests.xctest\n'
                 '105 100 100 /tmp/MuxHavenPackageTests\n'
                 '106 100 106 /tmp/MuxHavenPackageTests.xctest\n')
        session_of = lambda pid: 103 if pid == 103 else 100
        self.assertEqual(watchdog.test_runner_pids(table, 100, session_of=session_of), [101, 105, 106])

    def test_discovers_macos_test_helpers_only_in_owned_session(self):
        table = ('100 1 100 /toolchain/usr/bin/swift\n'
                 '101 100 101 /toolchain/usr/libexec/swift/pm/swiftpm-testing-helper\n'
                 '102 100 102 /Xcode/Agents/xctest\n'
                 '103 1 103 /toolchain/usr/libexec/swift/pm/swiftpm-testing-helper\n'
                 '104 1 104 /Xcode/Agents/xctest\n'
                 '105 100 100 /tmp/swiftpm-testing-helper-other\n'
                 '106 100 100 /tmp/xctest-other\n'
                 '107 100 100 /tmp/muxhaven-host\n')
        session_of = lambda pid: pid if pid in (103, 104) else 100
        self.assertEqual(watchdog.test_runner_pids(table, 100, session_of=session_of), [101, 102])

    def test_cleanup_groups_include_owned_subgroups_and_exclude_unrelated_session(self):
        table = ('100 1 100 /usr/bin/swift\n101 100 101 /tmp/MuxHavenPackageTests.xctest\n'
                 '102 101 101 /tmp/muxhaven-host\n103 1 103 /tmp/MuxHavenPackageTests.xctest\n')
        session_of = lambda pid: 103 if pid == 103 else 100
        group_of = lambda pid: 101 if pid in (101, 102) else pid
        self.assertEqual(watchdog.owned_process_groups(table, 100, session_of=session_of, group_of=group_of),
                         {100: 100, 101: 101})

    def test_process_inventory_uses_wide_executable_names_without_args_or_environment(self):
        response = subprocess.CompletedProcess([], 0, b'', b'')
        with mock.patch.object(watchdog.subprocess, 'run', return_value=response) as run:
            self.assertEqual(watchdog.process_inventory(), '')
        self.assertEqual(run.call_args.args[0], ['/bin/ps', '-ww', '-axo', 'pid=,ppid=,pgid=,comm='])

    def test_sample_output_excludes_headers_arguments_paths_and_image_sections(self):
        raw = ('Process: private raw arguments\nPath: /private/secret\nEnvironment: DO_NOT_PRINT\n'
               'Call graph:\n'
               '    20 Thread_10: arbitrary private thread name\n'
               '    + 20 __psynch_cvwait (in libsystem_kernel.dylib) + 8 [0x123]\n'
               '    + ! 20 MuxHavenPackageTests.waitForExit() (in MuxHavenPackageTests) + 42 [0x456]\n'
               'Binary Images:\n/private/secret\n')
        lines = watchdog.safe_stack_lines(raw)
        self.assertEqual(lines, ['Thread 10:', '    + 20 __psynch_cvwait (in libsystem_kernel.dylib)',
                                 '    + ! 20 MuxHavenPackageTests.waitForExit() (in MuxHavenPackageTests)'])

    def test_sampling_prioritizes_late_host_rpc_thread_and_keeps_static_call_chain(self):
        raw = ('Call graph:\n    20 Thread_1: private name\n' +
               '    + 20 unrelated_frame (in libsystem) + 1\n' * 200 +
               '    20 Thread_42: secret private queue\n'
               '    + 20 __psynch_mutexwait (in libsystem_kernel.dylib) + 1\n'
               '    + 20 -[NSLock lock] (in Foundation) + 1\n'
               '    + 20 HostSocketServer.send() (in MuxHavenPackageTests) + 1\n'
               '    + 20 HostRPC.blockedWriter.shutdown() (in MuxHavenPackageTests) + 1\nBinary Images:\n')
        lines = watchdog.safe_stack_lines(raw)
        self.assertEqual(lines[0], 'Thread 42:')
        self.assertIn('    + 20 -[NSLock lock] (in Foundation)', lines)
        self.assertIn('    + 20 HostRPC.blockedWriter.shutdown() (in MuxHavenPackageTests)', lines)
        self.assertIn('Thread 1:', lines)
        self.assertNotIn('secret private queue', '\n'.join(lines))

    def test_sample_output_is_bounded_and_credential_shaped_frames_are_dropped(self):
        safe = '    + 20 waitForExit (in MuxHavenPackageTests) + 4\n'
        raw = 'Call graph:\n' + safe * 1000 + '    + 1 ghp_secret (in MuxHavenPackageTests)\nBinary Images:\n'
        lines = watchdog.safe_stack_lines(raw)
        self.assertLessEqual(len(lines), 240)
        self.assertNotIn('ghp_secret', '\n'.join(lines))


if __name__ == '__main__':
    unittest.main()
