"""Local process-boundary regressions; never starts Tart or reads client config."""
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import unittest


TOOL = Path(__file__).resolve().parents[1] / 'tart_native_ci.py'
JOB = '20261115T000000-1234abcd'
REQUEST = 'a' * 32
FAKE = r'''
import json, os, pathlib, signal, subprocess, sys, time
a=sys.argv[1:]; action=a[0]; root=pathlib.Path(os.environ['FIXTURE']); mode=os.environ['MODE']
job='20261115T000000-1234abcd'; request='a'*32
def state():
 return dict(job=job, request_id=request, status='completed', phase='command completed',
 command_started=True, created_at=100., updated_at=110., finished_at=110., source_commit='b'*40, exit_code=0)
def emit(s): print(s, flush=True)
with (root/'calls').open('a') as f: f.write(json.dumps(a)+'\n')
if action=='list':
 if mode=='blocked-control': time.sleep(60)
 emit(json.dumps([dict(state(), job='20261115T000000-deadbeef', request_id='c'*32), state()] if mode!='unknown' else []))
elif action=='cancel':
 if mode=='blocked-cancel': time.sleep(60)
 if mode.startswith('prose-'):
  if mode=='prose-disconnect': sys.exit(255)
  if mode=='prose-nonjson': emit('Cancellation requested'); sys.exit(0)
  if mode=='prose-wrongjob': emit(json.dumps(dict(job='20261115T000000-deadbeef',cancellation_requested=True))); sys.exit(0)
 (root/'cancelled').write_text(a[1]); emit(json.dumps(dict(job=a[1], cancellation_requested=True)))
elif action=='status':
 if mode=='blocked-status': time.sleep(60)
 if mode.startswith('prose-'): emit(json.dumps(dict(state(),status='queued'))); sys.exit(0)
 emit(json.dumps(dict(state(), status='cancelled', cleanup_warning='inspect') if mode=='warning' else dict(state(), status='cancelled')))
elif action=='run':
 (root/'argv').write_text(json.dumps(a))
 if mode in ('prepare','interrupt-prepare'):
  (root/'ready').touch(); time.sleep(60)
 emit('Submission request: '+request)
 if mode in ('upload','unknown','blocked-control','interrupt-upload'):
  (root/'ready').touch(); time.sleep(60)
 emit('Tart job: '+job+'; output=ignored')
 if mode.startswith('prose-'):
  emit('Cancellation requested; recover artifacts with fetch '+job); sys.exit(130)
 if mode in ('queued','running','warning','interrupt','blocked-cancel','blocked-status'):
  emit(('queued: waiting for the single VM slot' if mode=='queued' else 'running: running command'))
  (root/'ready').touch(); time.sleep(60)
 emit('completed: command completed')
 if mode in ('fetch','interrupt-fetch'):
  (root/'ready').touch(); time.sleep(60)
 code=int(mode[5:]) if mode.startswith('exit-') else 0
 out=pathlib.Path(a[a.index('--output')+1]); out.mkdir(parents=True)
 command=a[a.index('--')+1:]
 s=state()
 if code==1: s['exit_code']=9
 if code==77: s['status']='unavailable'
 if code==124: s['status']='timed_out'
 if code==130: s['status']='cancelled'
 if mode=='provenance': s['request_id']='c'*32
 if mode=='forged-success': s['exit_code']=9
 def corrupt(record, key):
  if key=='missing': record.pop('finished_at',None)
  elif key=='warning': record['cleanup_warning']='inspect own VM'
  elif key=='wrong-id': record['job']='20261115T000000-deadbeef'
  else: record['finished_at']={'string':'110','nan':float('nan'),'inf':float('inf'),'bool':True,'early':1.}[key]
 if mode.startswith('host-proof-'): corrupt(s,mode[len('host-proof-'):])
 if mode in ('default-run','default-failure'):
  env=dict(os.environ,TART_CI_ARTIFACTS_DIR=str(out/'guest'))
  (out/'guest').mkdir()
  s['exit_code']=subprocess.run(command,cwd=root,env=env).returncode
  code=0 if s['exit_code']==0 else 1
 if mode!='missing':
  (out/'guest').mkdir(exist_ok=True)
  (out/'status.json').write_text(json.dumps(s))
  (out/'source-manifest.json').write_text(json.dumps(dict(commit='b'*40,files={'file':{'sha256':'d'*64}})))
  g=dict(job=job,source_commit='b'*40,command=command,exit_code=s['exit_code'],started_at=200.,finished_at=204.)
  if mode.startswith('guest-proof-'): corrupt(g,mode[len('guest-proof-'):])
  (out/'guest'/'guest-result.json').write_text(json.dumps(g))
  if mode=='proof-fifo':
   (out/'status.json').unlink(); os.mkfifo(out/'status.json')
 if mode=='stdout-proof-warning': s['cleanup_warning']='inspect own VM'
 emit(json.dumps(s)); sys.exit(code)
'''


class TartNativeCITests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='muxhaven-ci-test-')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.client = self.root / 'fake.py'
        self.client.write_text(FAKE)
        self.output = self.root / "results a'b 雪"
        self.env = dict(os.environ, FIXTURE=str(self.root), HOME=str(self.root),
                        TMPDIR=str(self.root), PYTHONDONTWRITEBYTECODE='1')

    def argv(self, budget=3, command=None):
        return [sys.executable, '-B', str(TOOL), '--client', str(self.client),
                '--budget-seconds', str(budget), '--output', str(self.output),
                *(['--', *command] if command is not None else [])]

    def run_tool(self, mode='success', budget=3, command=None):
        started = time.monotonic()
        result = subprocess.run(self.argv(budget, command), env=dict(self.env, MODE=mode),
                                capture_output=True, text=True, timeout=10)
        self.assertTrue(TOOL.is_file(), 'project-local bounded entry point is missing')
        receipt = json.loads(result.stdout.splitlines()[-1])
        self.assertEqual(receipt, json.loads(Path(str(self.output)+'.receipt.json').read_text()))
        return result, receipt, time.monotonic()-started

    def calls(self):
        return [json.loads(s) for s in (self.root/'calls').read_text().splitlines()]

    def test_success_preserves_argv_output_and_one_submit(self):
        command = ['echo', "a'b 雪", '$(touch NEVER)', 'a;exit 4']
        result, receipt, _ = self.run_tool(command=command)
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = self.calls()
        self.assertEqual(len(calls), 1)
        self.assertEqual(calls[0][calls[0].index('--')+1:], command)
        self.assertNotIn('--no-git-metadata', calls[0])
        self.assertLessEqual(int(calls[0][calls[0].index('--timeout')+1]), 3)
        self.assertEqual(receipt['request_id'], REQUEST)
        self.assertEqual(receipt['job_id'], JOB)
        self.assertEqual(receipt['timings']['queue_seconds'], 'UNKNOWN')
        self.assertEqual(receipt['timings']['boot_seconds'], 'UNKNOWN')
        self.assertEqual(receipt['timings']['guest_prepare_and_command_seconds'], 4)
        self.assertGreaterEqual(receipt['timings']['fetch_seconds'], 0)

    def test_budget_before_submit(self):
        result, receipt, _ = self.run_tool(budget=0.01)
        self.assertEqual(result.returncode, 124)
        self.assertFalse((self.root/'calls').exists())
        self.assertIsNone(receipt['request_id'])

    def test_blocked_phases_are_bounded_and_cancel_only_owned_job(self):
        for mode in ('prepare', 'upload', 'queued', 'running', 'fetch', 'unknown', 'blocked-control', 'blocked-cancel', 'blocked-status'):
            with self.subTest(mode=mode):
                # Independent directories prevent output/cancel leakage between cases.
                self.output = self.root / mode
                (self.root/'calls').unlink(missing_ok=True)
                result, receipt, elapsed = self.run_tool(mode, budget=1.2)
                self.assertEqual(result.returncode, 124, result.stderr)
                self.assertLess(elapsed, 7)
                calls = self.calls()
                self.assertEqual(sum(c[0]=='run' for c in calls), 1)
                cancels = [c for c in calls if c[0]=='cancel']
                self.assertEqual(cancels, [] if mode in ('prepare','unknown','blocked-control') else [['cancel',JOB]])
                self.assertIn(receipt['cleanup'], ('CANCEL_REQUESTED_UNCONFIRMED','TERMINAL_OBSERVED','NO_SUBMISSION_OBSERVED'))

    def test_ctrl_c_is_bounded_and_owned(self):
        for mode in ('interrupt-prepare','interrupt-upload','interrupt','interrupt-fetch'):
            with self.subTest(mode=mode):
                self.output=self.root/mode
                (self.root/'ready').unlink(missing_ok=True)
                process = subprocess.Popen(self.argv(8), env=dict(self.env,MODE=mode),
                                           stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
                try:
                    limit=time.monotonic()+3
                    while not (self.root/'ready').exists() and time.monotonic()<limit:
                        time.sleep(0.01)
                    self.assertTrue((self.root/'ready').exists())
                    process.send_signal(signal.SIGINT)
                    stdout, stderr = process.communicate(timeout=7)
                    self.assertEqual(process.returncode,130,stderr)
                    receipt=json.loads(stdout.splitlines()[-1])
                    self.assertEqual(receipt['job_id'],None if mode=='interrupt-prepare' else JOB)
                    if mode!='interrupt-prepare':
                        self.assertEqual((self.root/'cancelled').read_text(),JOB)
                finally:
                    if process.poll() is None:
                        process.kill()
                    process.communicate(timeout=2)

    def test_exit_semantics_and_missing_proof(self):
        for mode, expected in [('exit-0',0),('exit-1',1),('exit-75',75),('exit-77',77),
                               ('exit-124',124),('exit-130',130),('missing',75),('provenance',75),('forged-success',75)]:
            with self.subTest(mode=mode):
                self.output=self.root/mode
                result, _, _=self.run_tool(mode)
                self.assertEqual(result.returncode,expected,result.stderr)

    def test_default_checks_share_build(self):
        binary=self.root/'swift'
        binary.write_text('#!'+sys.executable+'\nimport json,pathlib,sys\np=pathlib.Path(".build")\n'
                          'assert sys.argv[1]=="test" or p.exists()\np.mkdir(exist_ok=True)\n'
                          'with open("swift-calls","a") as f: f.write(json.dumps(sys.argv[1:])+"\\n")\n')
        binary.chmod(0o700)
        self.env['PATH']=str(self.root)+os.pathsep+os.environ['PATH']
        result, _, _=self.run_tool('default-run')
        self.assertEqual(result.returncode,0,result.stderr)
        calls=[json.loads(s) for s in (self.root/'swift-calls').read_text().splitlines()]
        self.assertEqual(calls,[['test'],['build'],['build','--product','MuxHavenMac']])
        self.assertEqual(len(self.calls()),1)
        stages=json.loads((self.output/'guest'/'native-check-stages.json').read_text())
        self.assertEqual(len(stages),3)
        self.assertTrue(all(s['seconds']>=0 and s['exit_code']==0 for s in stages))

    def test_default_failure_does_not_continue_to_builds(self):
        binary=self.root/'swift'
        binary.write_text('#!'+sys.executable+'\nimport pathlib,sys\n'
                          'pathlib.Path("only-test").write_text(" ".join(sys.argv[1:]))\nsys.exit(9)\n')
        binary.chmod(0o700)
        self.env['PATH']=str(self.root)+os.pathsep+os.environ['PATH']
        result, _, _=self.run_tool('default-failure')
        self.assertEqual(result.returncode,1,result.stderr)
        self.assertEqual((self.root/'only-test').read_text(),'test')
        stages=json.loads((self.output/'guest'/'native-check-stages.json').read_text())
        self.assertEqual(len(stages),1)
        self.assertEqual(stages[0]['exit_code'],9)

    def test_cleanup_warning_never_proves_terminal_cleanup(self):
        result, receipt, _=self.run_tool('warning',budget=1.2)
        self.assertEqual(result.returncode,124)
        self.assertEqual(receipt['cleanup'],'CANCEL_REQUESTED_UNCONFIRMED')
        self.assertTrue(receipt['cancellation_acknowledged'])

    def test_includes_source_and_existing_guest_limit_are_forwarded(self):
        argv=self.argv(5000,['true'])
        argv[argv.index('--') : argv.index('--')]=['--source',str(self.root),'--include','public fixture']
        result=subprocess.run(argv,env=dict(self.env,MODE='success'),capture_output=True,text=True,timeout=5)
        self.assertEqual(result.returncode,0,result.stderr)
        call=self.calls()[0]
        self.assertEqual(call[call.index('--timeout')+1],'3600')
        self.assertEqual(call[call.index('--source')+1],str(self.root))
        self.assertEqual(call[call.index('--include')+1],'public fixture')

    def test_nonempty_output_is_not_overwritten_or_submitted(self):
        self.output.mkdir()
        (self.output/'keep').write_text('unchanged')
        result, _, _=self.run_tool()
        self.assertNotEqual(result.returncode,0)
        self.assertEqual((self.output/'keep').read_text(),'unchanged')
        self.assertFalse((self.root/'calls').exists())

    def test_review_terminal_proof_rejects_warnings_invalid_finish_and_identity(self):
        for owner in ('host','guest'):
            for defect in ('warning','missing','string','nan','inf','bool','early','wrong-id'):
                with self.subTest(owner=owner,defect=defect):
                    self.output=self.root/(owner+'-'+defect)
                    result, _, _=self.run_tool(owner+'-proof-'+defect)
                    self.assertEqual(result.returncode,75,'invalid terminal proof must not pass')
        self.output=self.root/'stdout-warning'
        result, _, _=self.run_tool('stdout-proof-warning')
        self.assertEqual(result.returncode,75)

    def test_review_cancellation_prose_is_not_host_acknowledgement(self):
        for mode in ('prose-disconnect','prose-nonjson','prose-wrongjob'):
            with self.subTest(mode=mode):
                self.output=self.root/mode
                (self.root/'calls').unlink(missing_ok=True)
                result, receipt, _=self.run_tool(mode)
                self.assertEqual(result.returncode,130)
                self.assertFalse(receipt['cancellation_acknowledged'])
                self.assertEqual(receipt['cleanup'],'CANCEL_REQUESTED_UNCONFIRMED')
                self.assertEqual([c for c in self.calls() if c[0]=='cancel'],[['cancel',JOB]])
                self.assertEqual(sum(c[0]=='run' for c in self.calls()),1)

    def test_review_deadline_interrupts_proof_receipt_and_late_success(self):
        bootstrap=r'''
import importlib.util, pathlib, sys, time
spec=importlib.util.spec_from_file_location('ci_tool',sys.argv.pop(1)); m=importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
phase=sys.argv.pop(1)
read=pathlib.Path.read_text; opened=pathlib.Path.open; dumps=m.json.dumps; load=m.json.load; os_open=m.os.open
def slow_read(path,*a,**kw):
 if path.name=='status.json': time.sleep(60)
 return read(path,*a,**kw)
def slow_open(path,*a,**kw):
 if str(path).endswith('.receipt.json'): time.sleep(60)
 return opened(path,*a,**kw)
def late_dump(obj,*a,**kw):
 if isinstance(obj,dict) and obj.get('trial') and obj.get('exit_code')==0: time.sleep(1.4)
 return dumps(obj,*a,**kw)
def slow_load(*a,**kw):
 time.sleep(60)
 return load(*a,**kw)
def slow_os_open(path,*a,**kw):
 if str(path).endswith('.receipt.json'): time.sleep(60)
 return os_open(path,*a,**kw)
if phase=='proof': pathlib.Path.read_text=slow_read; m.json.load=slow_load
if phase=='receipt': pathlib.Path.open=slow_open; m.os.open=slow_os_open
if phase=='late-success': m.json.dumps=late_dump
sys.exit(m.main())
'''
        for phase in ('proof','receipt','late-success'):
            with self.subTest(phase=phase):
                self.output=self.root/phase
                argv=[sys.executable,'-B','-c',bootstrap,str(TOOL),phase,*self.argv(1.2)[3:]]
                started=time.monotonic()
                process=subprocess.Popen(argv,env=dict(self.env,MODE='success'),stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
                try:
                    try: stdout,stderr=process.communicate(timeout=7)
                    except subprocess.TimeoutExpired:
                        self.fail('deadline did not interrupt blocked '+phase)
                    self.assertEqual(process.returncode,124,(phase,stdout,stderr))
                    self.assertLess(time.monotonic()-started,6.8)
                finally:
                    if process.poll() is None: process.kill()
                    process.communicate(timeout=2)

    def test_review_blocked_stdout_is_bounded_and_not_success(self):
        read_fd,write_fd=os.pipe()
        try:
            os.set_blocking(write_fd,False)
            with self.assertRaises(BlockingIOError):
                while True: os.write(write_fd,b'x'*65536)
            os.set_blocking(write_fd,True)
            process=subprocess.Popen(self.argv(1.2),env=dict(self.env,MODE='success'),stdout=write_fd,stderr=subprocess.PIPE)
            try:
                try: _,stderr=process.communicate(timeout=7)
                except subprocess.TimeoutExpired: self.fail('blocked stdout exceeded deadline/cleanup bound')
                self.assertEqual(process.returncode,124,stderr)
                receipt=json.loads(Path(str(self.output)+'.receipt.json').read_text())
                self.assertEqual(receipt['exit_code'],124)
            finally:
                if process.poll() is None: process.kill()
                process.communicate(timeout=2)
        finally:
            os.close(write_fd); os.close(read_fd)

    def test_special_proof_file_is_rejected_without_blocking(self):
        result, receipt, elapsed=self.run_tool('proof-fifo')
        self.assertEqual(result.returncode,75)
        self.assertEqual(receipt['exit_code'],75)
        self.assertLess(elapsed,2)

    def test_deadline_restores_callers_signal_handlers_and_timer(self):
        bootstrap=r'''
import importlib.util, signal, sys
spec=importlib.util.spec_from_file_location('ci_tool',sys.argv.pop(1)); m=importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
def handler(*a): raise AssertionError('previous timer fired during this short fixture')
signal.signal(signal.SIGALRM,handler); signal.signal(signal.SIGINT,handler)
signal.setitimer(signal.ITIMER_REAL,20)
code=m.main()
assert signal.getsignal(signal.SIGALRM) is handler and signal.getsignal(signal.SIGINT) is handler
remaining,interval=signal.getitimer(signal.ITIMER_REAL)
assert 16<remaining<20 and interval==0,(remaining,interval)
signal.setitimer(signal.ITIMER_REAL,0)
sys.exit(code)
'''
        result=subprocess.run([sys.executable,'-B','-c',bootstrap,str(TOOL),*self.argv()[3:]],
                              env=dict(self.env,MODE='success'),capture_output=True,text=True,timeout=5)
        self.assertEqual(result.returncode,0,result.stderr)


if __name__ == '__main__':
    unittest.main()
