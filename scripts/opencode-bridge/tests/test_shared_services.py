import ctypes
import errno
import importlib.util
import json
import os
from pathlib import Path
import selectors
import signal
import subprocess
import sys
import tempfile
import types
import unittest
from unittest.mock import Mock, patch

FILE = Path(__file__).resolve().parents[1]/'shared-services.py'
spec = importlib.util.spec_from_file_location('shared_services', FILE)
shared = importlib.util.module_from_spec(spec)
spec.loader.exec_module(shared)

class SharedServiceTests(unittest.TestCase):
    def test_refusesPersonalPathsAndUnverifiedRuntime(self):
        for path in [Path('/Applications/MuxHaven.app/Contents/MacOS/muxhaven-host'), Path('host')]:
            with self.assertRaises(ValueError): shared.validate_host(path)
        with self.assertRaises(ValueError): shared.validate_version('2.1.5')
        self.assertEqual(shared.validate_host(Path('/private/tmp/mh-baseline/host')),Path('/tmp/mh-baseline/host'))

    def test_threeClientsRequireOneCandidateService(self):
        shared.check_topology({'clients':3,'services':1}, candidate=True, clients=3, services=1)
        with self.assertRaises(ValueError): shared.check_topology({'clients':3,'services':3}, candidate=True, clients=3, services=1)
        shared.check_topology({'clients':3,'services':3}, candidate=False, clients=3, services=3)

    def test_nativeBindingWaitsForCompleteCleanupScope(self):
        row={'activity':{'status':{'monitoring':'live','evidence':{'source':'openCodeTUI'},
            'boundSession':{'rawValue':'ses-a'}}}}
        self.assertTrue(shared.binding_ready(row,'ses-a'))
        self.assertFalse(shared.binding_ready(row,'ses-a',native_tabs=True))
        row['openCodeNativeTabs']={'snapshot':{'complete':True}}
        self.assertFalse(shared.binding_ready(row,'ses-a',native_tabs=True))
        row['openCodeAttention']={'complete':True}
        self.assertTrue(shared.binding_ready(row,'ses-a',native_tabs=True))
        self.assertFalse(shared.binding_ready(row,'ses-other',native_tabs=True))
        row['openCodeAttention']['complete']='unknown'
        self.assertFalse(shared.binding_ready(row,'ses-a',native_tabs=True))

    def test_sameDirectoryDifferentConfigsRemainIsolated(self):
        with tempfile.TemporaryDirectory() as tmp:
            base=Path(tmp)
            a,b=shared.write_configurations(base,'2.2.0',(12345,12346))
            self.assertNotEqual(a,b)
            self.assertIn('12345',a.read_text()); self.assertIn('12346',b.read_text())
            self.assertEqual(a.stat().st_mode&0o777,0o600)

    def test_selectedConfigurationRequiresItsOwnEffectiveProvider(self):
        self.assertEqual(shared.check_selection_markers([3,2],[5,2],0),[2,0])
        self.assertEqual(shared.check_selection_markers([5,2],[5,4],1),[0,2])
        for after in ([3,4],[5,4],[3,2]):
            with self.assertRaises(ValueError): shared.check_selection_markers([3,2],after,0)

    def test_fixtureProjectConfigKeepsNativePrecedence(self):
        with tempfile.TemporaryDirectory() as tmp:
            base=Path(tmp); project=base/'project'; project.mkdir()
            shared.write_project_configuration(project, '2.2.0',12345)
            config=json.loads((project/'opencode.json').read_text())
            self.assertIn('127.0.0.1:12345', json.dumps(config))
            self.assertNotIn('permission',config)

    def test_cleanupJoinsOnlyOwnedHandles(self):
        calls=[]
        class Handle:
            def __init__(self,label): self.label=label
        owned=[Handle('owned')]; unrelated=Handle('unrelated')
        shared.stop_owned(owned, stop=lambda child:calls.append(child.label))
        self.assertEqual(calls,['owned'])
        calls.clear()
        def failing_stop(child):
            calls.append(child.label)
            if child.label=='second': raise RuntimeError('fixture stop failed')
        with self.assertRaises(RuntimeError):
            shared.stop_owned([Handle('first'),Handle('second')],stop=failing_stop)
        self.assertEqual(calls,['second','first'])

    def test_cpuTimeUsesNativeMachTimebase(self):
        before=types.SimpleNamespace(start=1,user=0,system=0,footprint=100)
        after=types.SimpleNamespace(start=1,user=24_000_000,system=0,footprint=200)
        with patch.object(shared,'usage',side_effect=[before,after]), \
             patch.object(shared,'process_family',return_value={123:shared.ProcessCommand(1, 0, ['fixture'])}), \
             patch.object(shared,'nanoseconds_per_tick',return_value=125/3,create=True), \
             patch.object(shared.time,'monotonic',side_effect=[0,1]), \
             patch.object(shared.time,'sleep'):
            measured=shared.measure(123,count=1)
        self.assertAlmostEqual(measured[0]['cpu_percent'],100)

    def test_summaryNeverIncludesCredentials(self):
        samples=[{'footprint_bytes':100,'cpu_percent':1,'processes':5}, {'footprint_bytes':200,'cpu_percent':3,'processes':5}]
        value=shared.summarize_samples(samples)
        self.assertEqual(value['footprint_bytes']['median'],150)
        self.assertEqual(value['sample_count'],2)
        self.assertEqual(value['cpu_percent']['range'],[1,3])
        self.assertNotIn('password',json.dumps(value).lower())
        self.assertNotIn('endpoint',json.dumps(value).lower())

    def test_family_never_reads_argv_of_non_descendant(self):
        root = (101, os.getpid())
        with patch.object(shared, '_process_info', side_effect={10: root, 11: (102, 99)}.__getitem__), \
                patch.object(shared, '_child_pids', return_value=[11]), \
                patch.object(shared, '_process_argv', return_value=('host',)) as read:
            self.assertEqual(set(shared.process_family(10)), {10})
            read.assert_called_once_with(10)

    def test_family_rechecks_birth_and_ancestry_after_argv(self):
        for pid, changed in ((10, (999, os.getpid())), (11, (102, 99)), (12, (999, 11))):
            with self.subTest(pid=pid):
                info = {10: (101, os.getpid()), 11: (102, 10), 12: (103, 11)}

                def argv(current):
                    if current == 12:
                        info[pid] = changed
                    return ('fixture',)

                with patch.object(shared, '_process_info', side_effect=info.__getitem__), \
                        patch.object(shared, '_child_pids', side_effect={10: [11], 11: [12], 12: []}.__getitem__), \
                        patch.object(shared, '_process_argv', side_effect=argv):
                    with self.assertRaises(RuntimeError):
                        shared.process_family(10)

    def test_process_info_rejects_wrong_uid_or_missing_birth(self):
        for uid, start_sec in ((os.geteuid() + 1, 101), (os.geteuid(), 0)):
            with self.subTest(uid=uid, start_sec=start_sec):
                def pidinfo(pid, flavor, arg, result, size):
                    result._obj.pid, result._obj.status = pid, 2
                    result._obj.uid, result._obj.start_sec = uid, start_sec
                    return size

                with patch.object(shared.ctypes, 'CDLL') as lib:
                    lib.return_value.proc_pidinfo.side_effect = pidinfo
                    with self.assertRaises(OSError):
                        shared._process_info(10)

    def test_gone_does_not_accept_denied_inspection(self):
        with patch.object(shared, '_process_info', side_effect=PermissionError(errno.EPERM, 'denied')), \
                patch.object(shared, 'usage', return_value=None):
            with self.assertRaises(PermissionError):
                shared.gone({10: 101})

    def test_shared_phase_reaps_retained_host_when_inspection_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            host = base / 'private-host'
            host.touch(mode=0o700)
            child = Mock(pid=10, **{'poll.return_value': None})
            model = Mock(server_address=('127.0.0.1', 12345))
            denied = PermissionError(errno.EPERM, 'denied')
            with patch.object(shared, 'validate_host', return_value=host), \
                    patch.object(shared.tempfile, 'mkdtemp', return_value=tmp), \
                    patch.object(shared.smoke, 'verify_runtime', return_value=host), \
                    patch.object(shared.smoke, 'prepare_synthetic_driver', return_value={}), \
                    patch.object(shared.smoke, 'until'), \
                    patch.object(shared.smoke, 'Client', side_effect=denied), \
                    patch.object(shared.http.server, 'ThreadingHTTPServer', return_value=model), \
                    patch.object(shared.threading, 'Thread'), \
                    patch.object(shared.subprocess, 'Popen', return_value=child), \
                    patch.object(shared, 'process_family', side_effect=denied), \
                    patch.object(shared.os, 'killpg') as signal_group:
                _path, result = shared.run_phase(host, host, '2.2.0', candidate=True)
            signal_group.assert_called_once_with(10, signal.SIGTERM)
            child.wait.assert_called_once_with(timeout=5)
            self.assertFalse(result['passed'])
            self.assertIn('owned-descendant-inspection', result['cleanup_failures'])

    def test_topology_does_not_read_flags_past_the_end_of_options(self):
        command = shared.ProcessCommand
        family = {1: command(1, 0, ['opencode', 'serve', '--', '--stdio']),
                  2: command(2, 0, ['opencode', '--', '--standalone']),
                  3: command(3, 0, ['opencode', '--server', 'http://127.0.0.1:5000 text'])}
        self.assertEqual(shared.topology(family), {'services': 0, 'clients': 0})

    def test_import_needs_no_darwin_library(self):
        fresh = importlib.util.module_from_spec(spec)
        with patch.object(shared.ctypes, 'CDLL', side_effect=OSError('library unavailable')):
            spec.loader.exec_module(fresh)
        self.assertTrue(callable(fresh.process_family))

    def test_child_lookup_denied_or_full_is_not_an_empty_family(self):
        for native_result, error in ((0, errno.EPERM), (16384, 0)):
            with self.subTest(error=error), patch.object(shared.ctypes, 'CDLL') as lib:
                def listpids(*_):
                    ctypes.set_errno(error)
                    return native_result

                lib.return_value.proc_listpids.side_effect = listpids
                with self.assertRaises(OSError):
                    shared._child_pids(10)

    def test_argv_einval_needs_independent_exit_evidence(self):
        for after in (None, (101, os.getpid()), (102, os.getpid())):
            with self.subTest(after=after), \
                    patch.object(shared, '_process_info', side_effect=[(101, os.getpid())] * 2 + [after]), \
                    patch.object(shared, '_process_argv', side_effect=OSError(errno.EINVAL, 'unreadable')):
                if after is None:
                    self.assertEqual(shared.process_family(10), {})
                else:
                    with self.assertRaises(OSError):
                        shared.process_family(10)

    def test_argv_requires_full_read_and_keeps_empty_first_argument(self):
        # Saved path and padding take eight bytes, followed by argv and then env.
        raw = (3).to_bytes(4, sys.byteorder) + b'/bin/x\0\0\0serve\0--stdio\0ENV=fixture\0'
        for payload, fills_buffer in ((raw, False), (raw, True), (raw[:18], False)):
            with self.subTest(fills_buffer=fills_buffer, size=len(payload)), \
                    patch.object(shared.ctypes, 'CDLL') as lib:
                def sysctl(_mib, _length, buffer, size, _new, _newlen):
                    ctypes.memmove(buffer, payload, len(payload))
                    if not fills_buffer:
                        size._obj.value = len(payload)
                    return 0

                lib.return_value.sysctl.side_effect = sysctl
                if payload == raw and not fills_buffer:
                    self.assertEqual(shared._process_argv(10), ('', 'serve', '--stdio'))
                else:
                    with self.assertRaises(OSError):
                        shared._process_argv(10)

    def test_topology_recognizes_only_exact_roles(self):
        family = {pid: shared.ProcessCommand(pid, 1, argv) for pid, argv in enumerate((
            ('opencode', 'serve', '--stdio'), ('opencode', '--standalone'),
            ('opencode', '--server', 'http://127.0.0.1:5000'),
            ('sh', '-c', 'opencode serve --stdio'), ('opencode', '--standalone-extra'),
            ('opencode', '--server http://127.0.0.1:5000'),
        ), start=10)}
        self.assertEqual(shared.topology(family), {'services': 1, 'clients': 2})

    @unittest.skipUnless(sys.platform == 'darwin', 'macOS kernel process lookup')
    def test_live_owned_family_reads_long_argv_and_excludes_sibling(self):
        def launch(code):
            child = subprocess.Popen([sys.executable, '-IB', '-c', code], env={},
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=subprocess.DEVNULL, start_new_session=True)
            self.addCleanup(child.stdout.close)
            self.addCleanup(shared.smoke.stop, child)
            self.addCleanup(child.stdin.close)
            return child

        sibling = launch('import sys; sys.stdin.buffer.read()')
        parent = launch('''import subprocess, sys
child = subprocess.Popen([sys.executable, '-IB', '-c', 'import sys; sys.stdin.buffer.read()',
                          'x' * 70_000, 'two words'], stdin=subprocess.PIPE)
try:
    print(child.pid, flush=True)
    sys.stdin.buffer.read()
finally:
    child.stdin.close()
    child.wait(timeout=5)
''')
        with selectors.DefaultSelector() as ready:
            ready.register(parent.stdout, selectors.EVENT_READ)
            self.assertTrue(ready.select(5), 'fixture child did not start')
        descendant = int(parent.stdout.readline())
        family = shared.process_family(parent.pid)
        self.assertNotIn(sibling.pid, family)
        self.assertEqual(set(family), {parent.pid, descendant})
        self.assertEqual(family[descendant].ppid, parent.pid)
        self.assertTrue(family[descendant].argv[-2:] == ('x' * 70_000, 'two words'),
                        'argument evidence lost data or token boundaries')
        observed = shared.identities(family)
        self.assertFalse(shared.gone(observed))
        parent.stdin.close()
        self.assertEqual(parent.wait(timeout=5), 0)
        self.assertTrue(shared.gone(observed))

if __name__=='__main__': unittest.main()
