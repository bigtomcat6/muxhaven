#!/usr/bin/env python3
"""Compare explicit disposable Host builds; no personal Host or account access."""
import argparse
import ctypes
import errno
import hashlib
import http.server
import importlib.util
import json
import os
from pathlib import Path
import re
import statistics
import subprocess
import sys
import tempfile
import threading
import time
import uuid

_spec = importlib.util.spec_from_file_location('shared_smoke', Path(__file__).with_name('real-smoke.py'))
smoke = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(smoke)


def validate_version(version):
    if version not in smoke.V2_VERSIONS: raise ValueError('Only verified native v2 releases are accepted')


def validate_host(path):
    if not path.is_absolute() or any(part.endswith('.app') for part in path.parts):
        raise ValueError('Use an explicit private Host build')
    resolved = path.resolve()
    if '.build' not in resolved.parts and not str(resolved).startswith('/private/tmp/'):
        raise ValueError('Use a checkout build or a disposable /private/tmp build')
    # Foundation resolves /private/tmp to /tmp on this OS. Preserve that public
    # alias when executing so the unchanged baseline's no-symlink locator agrees.
    return Path('/tmp')/resolved.relative_to('/private/tmp') if str(resolved).startswith('/private/tmp/') else resolved


def check_topology(value, *, candidate, clients, services):
    if value['clients'] != clients or value['services'] != services:
        raise ValueError('Unexpected candidate topology' if candidate else 'Unexpected baseline topology')


def binding_ready(row, resume=None, *, native_tabs=False):
    status=(row or {}).get('activity',{}).get('status',{})
    bound=bool(row and status.get('monitoring')=='live'
        and status.get('evidence',{}).get('source')=='openCodeTUI'
        and (resume is None or status.get('boundSession',{}).get('rawValue')==resume))
    if native_tabs:
        return bound and row.get('openCodeNativeTabs',{}).get('snapshot',{}).get('complete') is True \
            and row.get('openCodeAttention',{}).get('complete') is True
    return bound


def check_selection_markers(before, after, selected):
    if len(before)!=2 or len(after)!=2 or selected not in (0,1): raise ValueError('Invalid fixture counters')
    delta=[after[index]-before[index] for index in range(2)]
    if delta[selected]<=0 or delta[1-selected]!=0: raise ValueError('Selected configuration reached the wrong provider')
    return delta


def write_configurations(base, version, ports):
    validate_version(version)
    result=[]
    for name,port in zip(('a','b'),ports):
        path=base/(name+'.json')
        smoke.private_write(path,json.dumps(smoke.fixture_configuration(version,port)).encode())
        result.append(path)
    return result


def write_project_configuration(project, version, port):
    smoke.private_write(project/'opencode.json',json.dumps(smoke.fixture_configuration(version,port)).encode())


def stop_owned(handles, *, stop=smoke.stop):
    failure=None
    for child in reversed(handles):
        try: stop(child)
        except Exception as error: failure=error
    if failure is not None: raise failure


def summarize_samples(samples):
    return {'sample_count':len(samples), **{
        key:{'median':statistics.median(row[key] for row in samples),
             'range':[min(row[key] for row in samples),max(row[key] for row in samples)]}
        for key in ('footprint_bytes','cpu_percent','processes')}}


class Usage(ctypes.Structure):
    # SDK sys/resource.h rusage_info_v0, libproc proc_pid_rusage flavor 0.
    _fields_=[('uuid',ctypes.c_uint8*16)]+[(name,ctypes.c_uint64) for name in
        ('user','system','idle','wakeups','pageins','wired','resident','footprint','start','exit')]


def usage(pid):
    library=ctypes.CDLL('/usr/lib/libproc.dylib',use_errno=True)
    result=Usage()
    if library.proc_pid_rusage(pid,0,ctypes.byref(result)) != 0: return None
    return result


def _child_pids(pid):
    # PROC_PPID_ONLY: the kernel returns candidate child PIDs, not commands.
    libproc = ctypes.CDLL('/usr/lib/libproc.dylib', use_errno=True)
    children = (ctypes.c_int * 4096)()
    ctypes.set_errno(0)
    size = libproc.proc_listpids(6, pid, children, ctypes.sizeof(children))
    error = ctypes.get_errno()
    if error or not 0 <= size < ctypes.sizeof(children) or size % ctypes.sizeof(ctypes.c_int):
        raise OSError(error or errno.EIO, f'Incomplete child lookup for PID {pid}')
    return children[:size // ctypes.sizeof(ctypes.c_int)]


class _BsdInfo(ctypes.Structure):
    # proc_pidinfo PROC_PIDTBSDINFO: birth time, parent and UID for one PID.
    _fields_ = [('flags', ctypes.c_uint32), ('status', ctypes.c_uint32),
                ('xstatus', ctypes.c_uint32), ('pid', ctypes.c_uint32),
                ('ppid', ctypes.c_uint32), ('uid', ctypes.c_uint32),
                ('gid', ctypes.c_uint32), ('ruid', ctypes.c_uint32),
                ('rgid', ctypes.c_uint32), ('svuid', ctypes.c_uint32),
                ('svgid', ctypes.c_uint32), ('reserved', ctypes.c_uint32),
                ('comm', ctypes.c_char * 16), ('name', ctypes.c_char * 32),
                ('files', ctypes.c_uint32), ('pgid', ctypes.c_uint32),
                ('jobc', ctypes.c_uint32), ('tty', ctypes.c_uint32),
                ('foreground', ctypes.c_uint32), ('nice', ctypes.c_int32),
                ('start_sec', ctypes.c_uint64), ('start_usec', ctypes.c_uint64)]


class ProcessCommand:
    """One inspected process identity: birth time, parent and exact argv tokens."""
    def __init__(self, start, ppid, argv):
        self.start = start
        self.ppid = ppid
        self.argv = tuple(argv)


def _process_info(pid):
    """Get the birth timestamp and PPID in one kernel snapshot; None means exited."""
    libproc = ctypes.CDLL('/usr/lib/libproc.dylib', use_errno=True)
    info = _BsdInfo()
    ctypes.set_errno(0)
    result = libproc.proc_pidinfo(pid, 3, ctypes.c_uint64(0), ctypes.byref(info), ctypes.sizeof(info))
    if result != ctypes.sizeof(info):
        error = ctypes.get_errno()
        if error == errno.ESRCH:
            return None
        raise OSError(error or errno.EIO, f'Process metadata unavailable for PID {pid}')
    if info.uid != os.geteuid():
        raise PermissionError(errno.EPERM, f'Unexpected UID for PID {pid}')
    if info.pid != pid or info.status not in (1, 2, 3, 4, 5):
        raise OSError(errno.EIO, f'Invalid process metadata for PID {pid}')
    if info.status == 5:  # SZOMB
        return None
    if not info.start_sec or info.start_usec >= 1_000_000:
        raise OSError(errno.EIO, f'Birth identity unavailable for PID {pid}')
    return info.start_sec * 1_000_000 + info.start_usec, info.ppid


def _process_argv(pid):
    """Read argv only after process_family proves the target is owned."""
    libsystem = ctypes.CDLL(None, use_errno=True)
    mib = (ctypes.c_int * 3)(1, 49, pid)  # CTL_KERN, KERN_PROCARGS2
    header = ctypes.sizeof(ctypes.c_int)
    # Darwin can silently shorten a read. Use ARG_MAX plus the argc word and
    # refuse a filled buffer instead of trying to classify its contents.
    size = os.sysconf('SC_ARG_MAX') + header
    buffer = ctypes.create_string_buffer(size)
    actual = ctypes.c_size_t(size)
    ctypes.set_errno(0)
    if libsystem.sysctl(mib, 3, buffer, ctypes.byref(actual), None, ctypes.c_size_t(0)) != 0:
        raise OSError(ctypes.get_errno() or errno.EIO, f'Argument lookup failed for PID {pid}')
    if not header < actual.value < size:
        raise OSError(errno.EIO, f'Incomplete argument lookup for PID {pid}')
    raw = buffer.raw[:actual.value]
    argc = int.from_bytes(raw[:header], sys.byteorder, signed=True)
    rest = raw[header:]
    end = rest.find(b'\0')
    # XNU aligns the saved exec path to 8 bytes on supported 64-bit macOS.
    # Do not skip arbitrary NULs: an empty argv[0] is still a token.
    offset = (end + 8) & ~7
    if end <= 0 or argc < 1 or argc > len(rest) - offset or any(rest[end:offset]):
        raise OSError(errno.EIO, f'Invalid argument header for PID {pid}')
    fields = rest[offset:].split(b'\0', argc)
    if len(fields) != argc + 1:
        raise OSError(errno.EIO, f'Incomplete arguments for PID {pid}')
    return tuple(field.decode('utf-8', 'surrogateescape') for field in fields[:argc])


def process_family(parent):
    """Snapshot only the runner's disposable Host and its verified descendants."""
    rows = {}

    def require_chain(chain):
        if any(_process_info(pid) != identity for pid, identity in reversed(chain)):
            raise RuntimeError('Owned process ancestry or birth identity changed during inspection')

    def visit(pid, ppid, ancestors):
        identity = _process_info(pid)
        if identity is None:
            return
        if identity[1] != ppid:
            if not ancestors:
                raise RuntimeError('Process family root is not owned by this runner')
            return  # Stale child candidate; do not read its argv.
        chain = (*ancestors, (pid, identity))
        require_chain(chain)
        try:
            argv = _process_argv(pid)
        except OSError as error:
            # KERN_PROCARGS2 also reports EINVAL on exit, but a live unreadable
            # target (or an identity that changed) cannot count as absent.
            if error.errno in (errno.EINVAL, errno.ESRCH) and _process_info(pid) is None:
                require_chain(ancestors)
                return
            raise
        require_chain(chain)
        rows[pid] = ProcessCommand(*identity, argv)
        children = _child_pids(pid)
        require_chain(chain)
        for child in children:
            if child <= 0 or child in rows:
                raise RuntimeError('Invalid child PID in owned process family')
            visit(child, pid, chain)

    visit(parent, os.getpid(), ())
    return rows


def _options(command):
    args = command.argv[1:]
    return args[:args.index('--')] if '--' in args else args


def is_stdio_core(command):
    args = _options(command)
    return args[:1] == ('serve',) and '--stdio' in args[1:]


def topology(family):
    return {'services': sum(is_stdio_core(command) for command in family.values()),
            'clients': sum('--standalone' in args or any(
                flag == '--server' and re.fullmatch(r'http://127\.0\.0\.1:[0-9]{1,5}/?', value)
                for flag, value in zip(args, args[1:]))
                for args in map(_options, family.values()))}


def identities(family):
    return {pid: command.start for pid, command in family.items()}


def gone(values):
    return all((info := _process_info(pid)) is None or info[0] != start for pid, start in values.items())


def nanoseconds_per_tick():
    class Timebase(ctypes.Structure):
        _fields_=[('numerator',ctypes.c_uint32),('denominator',ctypes.c_uint32)]
    value=Timebase()
    library=ctypes.CDLL('/usr/lib/libSystem.B.dylib')
    if library.mach_timebase_info(ctypes.byref(value))!=0 or not value.denominator:
        raise RuntimeError('Mach timebase is unavailable')
    return value.numerator/value.denominator


def measure(parent, count=10):
    samples=[]; timebase=nanoseconds_per_tick()
    previous={pid:info for pid in process_family(parent) if (info:=usage(pid)) is not None}
    for _ in range(count):
        start=time.monotonic(); time.sleep(1)
        current={pid:info for pid in process_family(parent) if (info:=usage(pid)) is not None}
        elapsed=time.monotonic()-start
        cpu=sum(max(0,info.user+info.system-previous[pid].user-previous[pid].system)
            for pid,info in current.items() if pid in previous and info.start==previous[pid].start)
        samples.append({'footprint_bytes':sum(info.footprint for info in current.values()),
                        'cpu_percent':cpu*timebase/1e9/elapsed*100,'processes':len(current)})
        previous=current
    return samples


def run_phase(host_path, opencode, version, *, candidate, isolation=True, samples=10):
    validate_version(version); host_path=validate_host(host_path)
    if not host_path.is_file() or not os.access(host_path,os.X_OK): raise ValueError("Host is not executable")
    base=Path(tempfile.mkdtemp(prefix='mh-share-',dir='/private/tmp')); base.chmod(0o700)
    smoke.prepare_workspace(base)
    env=smoke.sanitized_environment(base,opencode)
    env.pop('OPENCODE_DISABLE_PROJECT_CONFIG',None)
    children=[]; models=[]; client=None; host=None; terminals=[]; remaining={}
    result={'passed':False,'version':version,'candidate':candidate,'run_id':base.name}
    def spawn(argv, name):
        with open(base/name,'xb') as log:
            os.chmod(base/name,0o600)
            child=subprocess.Popen(argv,env=env,cwd=base/'project',stdin=subprocess.DEVNULL,stdout=log,stderr=subprocess.STDOUT,start_new_session=True)
        children.append(child); return child
    def create(project, config, resume=None):
        spec={'executable':'/bin/zsh','arguments':[],'environment':env,'workingDirectory':str(project),
              'title':'Disposable shared service fixture','harness':'shell','columns':100,'rows':30,
              'directHarnessStartup':True,'shellIntegrationEnabled':False,
              'openCodeConfiguration':{'id':str(uuid.uuid4()),'name':'Fixture','path':str(config)},
              'startup':{'harness':'opencode',**({'resumeSessionID':{'rawValue':resume}} if resume else {})}}
        terminal=client.call('create',{'_0':spec})['session']['_0']['id']; terminals.append(terminal)
        def ready():
            row=client.row(terminal)
            native_tabs=version in ('2.2.0', '2.2.5') and client.hello.get('openCodeNativeTabsRevision')==1
            return row if binding_ready(row,resume,native_tabs=native_tabs) else None
        return terminal,smoke.until(ready,45)
    def prompt(terminal):
        gate=base/'prompt-gates'/(str(uuid.UUID(terminal['rawValue'])).upper()+'.json')
        smoke.private_write(gate,json.dumps({'newConversation':True}).encode())
        smoke.wait_for_first_turn(client,terminal)
    def end(values):
        client.call('terminateForQuit',{'_0':values})
        for value in values:
            if value in terminals: terminals.remove(value)
    try:
        binary=smoke.verify_runtime(opencode,version,env,base/'project')
        result['host_sha256']=hashlib.sha256(host_path.read_bytes()).hexdigest()
        result['opencode_sha256']=hashlib.sha256(binary.read_bytes()).hexdigest()
        for label in ('A','B'):
            handler=type('Fixture'+label,(smoke.FixtureModel,),{'requests':0})
            server=http.server.ThreadingHTTPServer(('127.0.0.1',0),handler); server.daemon_threads=True
            threading.Thread(target=server.serve_forever,daemon=True).start(); models.append(server)
        a,b=write_configurations(base,version,[server.server_address[1] for server in models])
        env.update(smoke.prepare_synthetic_driver(base,version,first_turn=True))
        namespace='test.muxhaven.shared.'+uuid.uuid4().hex
        hashed=14695981039346656037
        for byte in namespace.encode(): hashed=((hashed^byte)*1099511628211)&((1<<64)-1)
        host=spawn([str(host_path),'--namespace',namespace,'--storage-path',str(base/'store'),'--socket-base',str(base)],'host.log')
        control=base/f'mh-{hashed:x}'/'c'; smoke.until(control.exists)
        client=smoke.Client(control)
        if candidate and client.hello.get('openCodeSharedServiceRevision')!=1: raise ValueError('Missing shared capability')
        projects=[]; initial=[]
        for index in range(3):
            project=base/('project-'+str(index)); project.mkdir(mode=0o700); projects.append(project)
            terminal,_=create(project,a); initial.append(terminal)
        result["stage"]="initial-topology"
        counts=topology(process_family(host.pid))
        check_topology(counts,candidate=candidate,clients=3,services=1 if candidate else 3)
        result['initial_topology']=counts
        raw_samples=measure(host.pid,samples); result['resources']=summarize_samples(raw_samples)
        smoke.private_write(base/'samples.json',json.dumps(raw_samples).encode())
        result["stage"]="fixture-turns"
        for terminal in initial: prompt(terminal)
        result['fixture_turns']=len(initial)
        # UI lifecycle operations use the real Host wire; reconnect releases no PTY leases.
        result["stage"]="attach-focus-resize"
        attachment=client.call('attach',{'_0':initial[0]})['attachment']['_0']
        client.call('focus',{'_0':attachment,'_1':True})
        client.call('resize',{'_0':initial[0],'_1':attachment,'_2':110,'_3':32})
        client.call('detach',{'_0':attachment})
        client.socket.close(); client=smoke.Client(control)
        check_topology(topology(process_family(host.pid)),candidate=candidate,clients=3,services=1 if candidate else 3)
        root=client.row(initial[0])['activity']['status']['boundSession']['rawValue']
        result["stage"]="same-conversation-resume"
        same,_=create(projects[0],a,root)
        result["stage"]="same-conversation-end"
        end([same])
        smoke.until(lambda: len(process_family(host.pid))>=4)
        if 'running' not in client.row(initial[0])['process'] or client.row(initial[0]).get('activity',{}).get('ended'):
            raise ValueError('Ending shared conversation killed survivor')
        result['same_conversation_survived']=True
        result["stage"]="initial-end"
        end(initial)
        smoke.until(lambda: topology(process_family(host.pid))=={'services':0,'clients':0},10)
        result["stage"]="configuration-isolation"
        if isolation:
            result['stage']='selected-configuration-isolation'
            selected_project=base/'project-selected'; selected_project.mkdir(mode=0o700)
            x,_=create(selected_project,a); y,_=create(selected_project,b)
            check_topology(topology(process_family(host.pid)),candidate=candidate,clients=2,services=2)
            markers=[]
            for selected,terminal in enumerate((x,y)):
                before=[server.RequestHandlerClass.requests for server in models]
                prompt(terminal)
                after=[server.RequestHandlerClass.requests for server in models]
                markers.append(check_selection_markers(before,after,selected))
            result['selected_provider_markers']=markers
            end([x,y]); smoke.until(lambda: topology(process_family(host.pid))=={'services':0,'clients':0},10)
            result['stage']='project-configuration-precedence'
            project=base/'project-isolation'; project.mkdir(mode=0o700)
            write_project_configuration(project,version,models[1].server_address[1])
            before=[server.RequestHandlerClass.requests for server in models]
            x,_=create(project,a); y,_=create(project,b)
            check_topology(topology(process_family(host.pid)),candidate=candidate,clients=2,services=2)
            prompt(x)
            after=[server.RequestHandlerClass.requests for server in models]
            result['project_provider_markers']=[after[i]-before[i] for i in range(2)]
            if after[1]<=before[1] or after[0]!=before[0]: raise ValueError('Native project configuration precedence changed')
            # Changing the original source generation must not silently join live old clients.
            with a.open('a') as stream: stream.write('\n')
            z,_=create(project,a)
            check_topology(topology(process_family(host.pid)),candidate=candidate,clients=3,services=3)
            result['source_edit_new_service']=True
            end([x,y,z]); smoke.until(lambda: topology(process_family(host.pid))=={'services':0,'clients':0},10)
        # No inherited pipe writer in another child may keep the owned server alive.
        result["stage"]="host-crash"
        create(projects[0],a); create(projects[1],a)
        remaining=identities(process_family(host.pid)); remaining.pop(host.pid,None)
        unrelated=spawn(['/bin/sleep','20'],'unrelated.log')
        host.kill(); host.wait(timeout=5)
        smoke.until(lambda: gone(remaining),10)
        if unrelated.poll() is not None: raise ValueError('Unrelated child ended')
        result['host_crash_closed_owned_children']=True
        old_generation=client.hello['generation']; client.socket.close(); client=None
        result['stage']='retained-recovery'
        host=spawn([str(host_path),'--namespace',namespace,'--storage-path',str(base/'store'),'--socket-base',str(base)],'recovered-host.log')
        client=smoke.until(lambda: smoke.Client(control),10)
        if client.hello['generation']==old_generation: raise ValueError('Host generation did not change')
        recovered=client.call('recover',{'_0':initial[0],'_3':False})['session']['_0']['id']
        terminals.append(recovered)
        def recovered_ready():
            status=(client.row(recovered) or {}).get('activity',{}).get('status',{})
            return status.get('monitoring')=='live' and status.get('boundSession',{}).get('rawValue')==root
        smoke.until(recovered_ready,45)
        encoded=json.dumps(client.row(recovered))
        if any(token in encoded for token in ('password','leaseID','http://127.0.0.1:')): raise ValueError('Private service state entered retained metadata')
        check_topology(topology(process_family(host.pid)),candidate=candidate,clients=1,services=1)
        end([recovered]); client.call('stopIfIdle'); host.wait(timeout=5)
        result['recovery_acquired_fresh_service']=True
        result['normal_shutdown_joined']=True
        result['passed']=True
    except Exception as error:
        result['blocked_step']=type(error).__name__
        smoke.private_write(base/'error.txt',str(error).encode())
        if client is not None and host is not None and host.poll() is None:
            try: result['final_statuses']=[smoke.status_summary(row) for row in client.call('list')['sessions']['_0']]
            except Exception: pass
    finally:
        cleanup=[]
        if client is not None and host is not None and host.poll() is None:
            try:
                # A failed create can still leave a row. Discover only this random namespace.
                live=[row['id'] for row in client.call('list')['sessions']['_0'] if 'running' in row.get('process',{})]
                if live: client.call('terminateForQuit',{'_0':live})
            except Exception: cleanup.append('terminal-end')
        if client is not None:
            try: client.socket.close()
            except Exception: cleanup.append('client-close')
        if host is not None and host.poll() is None:
            try:
                remaining=identities(process_family(host.pid)); remaining.pop(host.pid,None)
            except Exception: cleanup.append('owned-descendant-inspection')
        try: stop_owned(children)
        except Exception: cleanup.append('owned-handle-stop')
        if remaining:
            try: smoke.until(lambda: gone(remaining),10)
            except Exception: cleanup.append('owned-descendant-exit')
        for server in models: server.shutdown(); server.server_close()
        result['cleanup_failures']=cleanup
        if cleanup: result['passed']=False
        smoke.private_write(base/'result.json',json.dumps(result,indent=2).encode())
    return base/'result.json',result


def arguments(argv=None):
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--baseline-host',required=True,type=Path)
    parser.add_argument('--candidate-host',required=True,type=Path)
    parser.add_argument('--opencode',required=True,type=Path)
    parser.add_argument('--expect-version',required=True,choices=smoke.V2_VERSIONS)
    return parser.parse_args(argv)


def main():
    args=arguments(); outcomes=[]
    for candidate,path in ((False,args.baseline_host),(True,args.candidate_host)):
        result,value=run_phase(path,args.opencode,args.expect_version,candidate=candidate)
        print(str(result),flush=True); outcomes.append(value)
    return 0 if all(row['passed'] for row in outcomes) else 1


if __name__=='__main__': raise SystemExit(main())
