#!/usr/bin/env python3
"""Disposable native-loader acceptance. Explicit binaries only; no inherited accounts.

Selection verifies initial binding in independent TUIs. A/B/A and real permission
interactions remain user-operated (see README). synthetic-turns uses a loopback
fixture model and never answers a trust/login/permission gate.
"""
import argparse
import base64
import ctypes
import hashlib
import http.server
import json
import os
from pathlib import Path
import plistlib
import re
import selectors
import signal
import socket
import struct
import subprocess
import tempfile
import threading
import time
import urllib.request
import uuid

V1_VERSIONS = ('1.19.3', '1.19.4')
# Exact binaries retained for shared-service acceptance. Native-window-tabs
# admission also accepts stable 2.2/2.3/2.4 patch releases through the full
# numeric match below, matching the Host launch policy.
V2_VERSIONS = ('2.1.4', '2.2.0', '2.2.5', '2.2.7',
               '2.3.0', '2.3.2', '2.4.0', '2.4.2')
NATIVE_TABS_VERSION = re.compile(r'2\.[234]\.[0-9]+')
VERSIONS = (*V1_VERSIONS, *V2_VERSIONS)
# libc confstr name for the per-user Darwin temporary directory; Foundation uses
# this rather than TMPDIR for FileManager.default.temporaryDirectory.
_CS_DARWIN_USER_TEMP_DIR = 65537


def is_native_tabs_version(version):
    return NATIVE_TABS_VERSION.fullmatch(version) is not None


def is_v2_version(version):
    return version in V2_VERSIONS or is_native_tabs_version(version)


def is_supported_version(version):
    return version in V1_VERSIONS or is_v2_version(version)


def required_launch_revision(version):
    if not is_native_tabs_version(version): return 2
    if version == '2.2.0': return 3
    return {2: 4, 3: 5, 4: 6}[int(version.split('.')[1])]


def validate_host_capabilities(hello, version, *, native_tabs):
    if (hello.get('openCodeLaunchRevision') or 0) < required_launch_revision(version):
        raise RuntimeError('Candidate Host lacks version-aware OpenCode capability')
    if native_tabs and (hello.get('openCodeTabAttentionRevision') != 1
                        or hello.get('openCodeNativeTabsRevision') != 1):
        raise RuntimeError('Candidate Host did not negotiate OpenCode native tab revisions 1')


def arguments(argv=None):
    def absolute(value):
        path = Path(value)
        if not path.is_absolute(): raise argparse.ArgumentTypeError('An absolute executable path is required')
        return path
    def expected_version(value):
        if is_supported_version(value): return value
        raise argparse.ArgumentTypeError('Only reviewed v1 releases and stable OpenCode 2.1.4/2.2.x/2.3.x/2.4.x are accepted')
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--host', required=True, type=absolute)
    parser.add_argument('--opencode', required=True, type=absolute)
    parser.add_argument('--expect-version', required=True, type=expected_version, metavar='VERSION')
    parser.add_argument('--scenario', choices=('selection', 'synthetic-turns', 'first-turn', 'native-window-tabs', 'shared-services', 'configuration-isolation'), default='selection')
    return parser.parse_args(argv)


def sanitized_environment(base, opencode):
    return {'PATH': str(opencode.parent)+':/usr/bin:/bin:/usr/sbin:/sbin',
            'HOME': str(base/'home'), 'CFFIXED_USER_HOME': str(base/'home'),
            'TMPDIR': str(base/'tmp'), 'XDG_DATA_HOME': str(base/'data'),
            'XDG_CONFIG_HOME': str(base/'config'), 'XDG_STATE_HOME': str(base/'state'),
            'XDG_CACHE_HOME': str(base/'cache'), 'TERM': 'xterm-256color', 'LANG': 'en_US.UTF-8',
            'OPENCODE_DISABLE_AUTOUPDATE': 'true', 'OPENCODE_DISABLE_SHARE': 'true',
            'OPENCODE_DISABLE_MODELS_FETCH': 'true', 'OPENCODE_DISABLE_CLAUDE_CODE': 'true',
            'OPENCODE_DISABLE_PROJECT_CONFIG': 'true', 'OPENCODE_DISABLE_FILEWATCHER': 'true'}


def stop(process):
    if process.poll() is None:
        os.killpg(process.pid, signal.SIGTERM)
        try: process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, signal.SIGKILL)
            process.wait(timeout=5)


def bounded_run(args, *, env, cwd, stdin, stdout, stderr, text, timeout):
    child = subprocess.Popen(args, env=env, cwd=cwd, stdin=stdin, stdout=subprocess.PIPE,
                             stderr=subprocess.STDOUT, start_new_session=True)
    data = bytearray()
    try:
        os.set_blocking(child.stdout.fileno(), False)
        with selectors.DefaultSelector() as selector:
            selector.register(child.stdout, selectors.EVENT_READ)
            end = time.monotonic()+timeout
            while time.monotonic() < end:
                for key, _ in selector.select(min(.05, max(0, end-time.monotonic()))):
                    chunk = os.read(key.fileobj.fileno(), 4096)
                    if not chunk:
                        child.wait(timeout=max(.001, end-time.monotonic()))
                        return subprocess.CompletedProcess(args, child.returncode, stdout=data.decode('utf8'), stderr='')
                    data.extend(chunk)
                    if len(data) > 16384: raise ValueError('Runtime version output exceeds 16 KiB')
            raise TimeoutError('Runtime version probe timed out')
    finally:
        stop(child)
        child.stdout.close()


def verify_runtime(executable, expected_version, env, working_directory, *, run=bounded_run):
    if not is_supported_version(expected_version) or not executable.is_absolute(): raise ValueError('Unverified runtime')
    binary = executable.resolve(strict=True)
    if not binary.is_file() or not os.access(binary, os.X_OK): raise ValueError('Runtime is not executable')
    before = binary.stat()
    answer = run([str(binary), '--version'], env=env, cwd=working_directory, stdin=subprocess.DEVNULL,
                 stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, timeout=2)
    match = re.fullmatch(r'(?:opencode v?)?(\d+\.\d+\.\d+)', answer.stdout.strip())
    after = binary.stat()
    if answer.returncode or len(answer.stdout.encode()) > 16384 or not match or match[1] != expected_version:
        raise ValueError('Installed runtime does not match the explicit expected version')
    if (before.st_dev, before.st_ino, before.st_mtime_ns, before.st_size) != (after.st_dev, after.st_ino, after.st_mtime_ns, after.st_size):
        raise ValueError('Runtime changed during version discovery')
    return binary


def seed_contract(version):
    if is_v2_version(version): return '/api/info', '/api/session'
    if version in V1_VERSIONS: return '/global/health', '/session'
    raise ValueError('Unverified API version')


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs): raise ValueError('Redirect refused')


def loopback_request(port, path, body=None, password=None):
    if not 0 < port < 65536 or not path.startswith('/') or path.startswith('//') or any(c in path for c in '\r\n#'):
        raise ValueError('Only explicit loopback-relative API paths are allowed')
    headers = {'Content-Type': 'application/json'}
    if password: headers['Authorization'] = 'Basic '+base64.b64encode(('opencode:'+password).encode()).decode()
    request = urllib.request.Request(f'http://127.0.0.1:{port}'+path,
                                    data=None if body is None else json.dumps(body).encode(), headers=headers)
    with urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect()).open(request, timeout=3) as response:
        data = response.read(1048577)
        if len(data) > 1048576: raise ValueError('API response exceeds one MiB')
        return json.loads(data)


def until(operation, timeout=30):
    end = time.monotonic()+timeout
    while time.monotonic() < end:
        try:
            result = operation()
            if result: return result
        except (OSError, ValueError): pass
        time.sleep(.1)
    raise TimeoutError('Disposable acceptance observation timed out; inspect private evidence')


def fixture_configuration(version, port):
    seed_contract(version)
    base = f'http://127.0.0.1:{port}/v1'
    if is_v2_version(version):
        return {'update': 'disable', 'share': 'disabled', 'model': 'muxhaven-fixture/model',
                'snapshots': False, 'providers': {'muxhaven-fixture': {
                    'package': '@opencode/ai/providers/openai-compatible',
                    'settings': {'baseURL': base, 'apiKey': 'disposable-fixture'},
                    'models': {'model': {'limit': {'context': 32000, 'output': 512}, 'capabilities': {'tools': False}}}}}}
    return {'autoupdate': False, 'share': 'disabled', 'model': 'muxhaven-fixture/model', 'snapshot': False,
            'provider': {'muxhaven-fixture': {'npm': '@ai-sdk/openai-compatible',
                'options': {'baseURL': base, 'apiKey': 'disposable-fixture'},
                'models': {'model': {'name': 'Fixture', 'limit': {'context': 32000, 'output': 512}, 'tool_call': False}}}}}


class FixtureModel(http.server.BaseHTTPRequestHandler):
    requests = 0
    def log_message(self, *args): pass
    def do_POST(self):
        length = int(self.headers.get('Content-Length', '0'))
        if not 0 <= length <= 1048576 or self.path != '/v1/chat/completions':
            self.send_error(400); return
        self.rfile.read(length)  # Throwaway inputs are drained, never logged or retained.
        type(self).requests += 1
        self.send_response(200); self.send_header('Content-Type', 'text/event-stream'); self.end_headers()
        try:
            for delta, finish in [({'role':'assistant','content':'OK'}, None), ({}, 'stop')]:
                time.sleep(.25)
                payload = {'id':'fixture', 'object':'chat.completion.chunk', 'created':int(time.time()), 'model':'model',
                           'choices':[{'index':0,'delta':delta,'finish_reason':finish}]}
                self.wfile.write(('data: '+json.dumps(payload)+'\n\n').encode()); self.wfile.flush()
            self.wfile.write(b'data: [DONE]\n\n'); self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError): pass


class Client:
    def __init__(self, path):
        self.socket = socket.socket(socket.AF_UNIX); self.socket.settimeout(35); self.socket.connect(str(path)); self.generation = None
        self.presented = set()
        self.hello = self.call('hello', {'_0':1})['hello']['_0']; self.generation = self.hello['generation']
    def read(self, count):
        data = bytearray()
        while len(data) < count:
            chunk = self.socket.recv(count-len(data))
            if not chunk: raise RuntimeError('Disposable Host disconnected')
            data.extend(chunk)
        return bytes(data)
    def frame(self):
        size, = struct.unpack('!I',self.read(4))
        if size > 1048576: raise ValueError('Host frame exceeds one MiB')
        response = json.loads(self.read(size))
        if 'bytes' in response.get('body',{}).get('update',{}).get('_0',{}): self.presented.add(response['id'].lower())
        if hasattr(self, 'tab_observations'):
            for row in response.get('body',{}).get('sessions',{}).get('_0',[]):
                value = row.get('openCodeNativeTabs')
                if value:
                    snap = value['snapshot']; route = snap['route']
                    self.tab_observations.append({'stage':self.tab_stage,'complete':snap['complete'],
                        'route':self.session_names.get(route.get('sessionID'),route['type']),
                        'order':[self.session_names.get(t['sessionID'],'other') for t in snap['tabs']],
                        'active':[self.session_names.get(t['sessionID'],'other') for t in snap['tabs'] if t['active']],
                        'mode':value['presentation'],'generation':snap['layoutGeneration']})
                    self.tab_observations = self.tab_observations[-128:]
        return response
    def call(self, operation, arguments=None):
        identity = str(uuid.uuid4())
        request = {'id':identity, 'issuedAt':time.time()-978307200, 'operation':{operation:arguments or {}}}
        if self.generation: request['generation'] = self.generation
        raw = json.dumps(request).encode(); self.socket.sendall(struct.pack('!I',len(raw))+raw)
        while True:
            response = self.frame()
            if response['id'].lower() != identity.lower(): continue  # Presentation bytes are never retained.
            body = response['body']
            if 'failure' in body:
                code = body['failure'].get('_0',{}).get('openCodeTabs',{}).get('_0')
                if code not in ('unsupported','unavailable','staleTarget','readOnly','cancelled','unconfirmed'): code = 'other'
                raise RuntimeError(f'Disposable Host {operation} refused: {code}')
            self.last_request = identity.lower()
            return body
    def attach_tabs(self, terminal):
        reply = self.call('attachWithOpenCodeTabs', {'_0':terminal, '_1':1})['attachment']
        request = self.last_request
        while request not in self.presented: self.frame()  # Drain canonical bytes before acknowledging readiness.
        if not reply['_1']: raise RuntimeError('Disposable attachment did not receive control')
        return reply['_0']
    def row(self, terminal):
        return next((row for row in self.call('list')['sessions']['_0'] if row['id'] == terminal), None)


def private_write(path, data):
    # Publish a complete gate atomically: running TUIs may read it immediately.
    descriptor,temporary=tempfile.mkstemp(prefix='.publish-',dir=path.parent)
    try:
        with os.fdopen(descriptor,'wb') as stream: stream.write(data)
        os.link(temporary,path)  # Atomic no-clobber publication in the private directory.
    finally:
        os.unlink(temporary)


def system_temporary_directory():
    # Foundation's temporaryDirectory ignores TMPDIR on macOS and uses the per-user
    # Darwin temp directory, so the Host's runtime root is not under this run's tmp.
    # Ask libc directly; a platform without confstr keeps the inherited temp dir.
    library = ctypes.CDLL(None)
    confstr = getattr(library, 'confstr', None)
    buffer = ctypes.create_string_buffer(4096)
    if confstr and confstr(_CS_DARWIN_USER_TEMP_DIR, buffer, len(buffer)):
        return Path(buffer.value.decode())
    return Path(tempfile.gettempdir())


def find_artifacts(roots, terminals):
    artifacts = set()
    identities = {str(uuid.UUID(terminal['rawValue'])).upper() for terminal in terminals}
    for root in roots:
        if not root.is_dir():
            continue
        # The Host creates one product-prefixed instance root per launch and one
        # exact terminal directory inside it. Descend only that fixed shape: a
        # shared temp directory can lose unrelated entries while a recursive scan runs.
        for instance in root.glob('MuxHaven-*'):
            if not instance.is_dir():
                continue
            for identity in identities:
                terminal = instance/identity
                if terminal.is_dir():
                    artifacts.update(terminal.glob('opencode-tui-*'))
    return sorted(artifacts)


def private_artifacts_valid(overlays, terminals, version):
    if is_v2_version(version):
        return len(overlays)==len(terminals) and all(path.is_dir() and path.stat().st_mode&0o777==0o700
            and sorted(item.name for item in path.iterdir())==['tui.js']
            and (path/'tui.js').stat().st_mode&0o777==0o600 for path in overlays)
    return len(overlays)==2*len(terminals) and all(path.is_file() and path.stat().st_mode&0o777==0o600 for path in overlays)


def prepare_workspace(base):
    for name in ('home','data','config','state','cache','project','tmp'):
        (base/name).mkdir(mode=0o700, exist_ok=True)
    (base/'home/Library/Application Support').mkdir(mode=0o700, parents=True, exist_ok=True)


def prepare_native_tabs_driver(base, session_ids):
    """Only bootstrap empty roots and dispatch a fixed native shortcut; never submit input."""
    driver = base/'native-tabs-driver'; driver.mkdir(mode=0o700)
    source = r'''import {readFileSync,writeFileSync} from "node:fs";
export default {id:"muxhaven.disposable.tabs",setup(api) {
  const base=__BASE__, ids=__IDS__, deadline=Date.now()+45000;
  let busy=false, started=false, serial=0, stopped=false,witnessTick;
  const record=blocked=>writeFileSync(base+"/native-tabs-result.json",JSON.stringify({blocked,serial}),{mode:0o600});
  const finish=()=>{stopped=true;clearInterval(timer);clearTimeout(witnessTick);};
  const timer=setInterval(async()=>{
    if(stopped||busy)return;
    if(Date.now()>deadline){record("driver-deadline");finish();return;}
    if(!/^__NATIVE_VERSION__$/.test(api.app?.version)||api.keymap?.mode?.current?.()!=="base"){
      record("native-input-gate");finish();return;
    }
    busy=true;
    try {
      if(!started){
        try{if(JSON.parse(readFileSync(base+"/native-tabs-start.json","utf8")).ready!==true)return;}
        catch(error){if(error.code==="ENOENT")return;throw error;}
        for(const id of ids){await api.data.session.sync(id);
          if(stopped||api.keymap.mode.current()!=="base")throw new Error("gate");
          if(!api.ui.tabs.open(id))throw new Error("tabs");}
        if(!api.ui.tabs.focus(ids[0]))throw new Error("focus");
        started=true;record(null);
        witnessTick=setTimeout(()=>{try{
          const rows=[],seenParents=[],stack=[[api.renderer.root,-1,0]],seen=new Set();
          while(stack.length&&rows.length<512){const [n,parent,depth]=stack.pop();
            if(seen.has(n)||depth>32)break;seen.add(n);const index=rows.length;
            rows.push({parent,childIndex:n.parent?.getChildren().indexOf(n),axis:n.primaryAxis,visible:n.visible,destroyed:n.isDestroyed,
              parentMatches:parent<0||n.parent===seenParents[parent],
              freed:typeof n.isFreed==="function"?n.isFreed():null,z:n.zIndex,
              shrink:typeof n.getFlexShrink==="function"?n.getFlexShrink():null,
              geometry:n.getComputedLayout()});
            seenParents.push(n);for(const child of n.getChildren())stack.push([child,index,depth+1]);}
          writeFileSync(base+"/native-layout.json",JSON.stringify({width:api.renderer.width,height:api.renderer.height,rows}),{mode:0o600});
          }catch{record("layout-witness-refused");finish();}
        },500).unref?.();
      }
      let request;
      try{request=JSON.parse(readFileSync(base+"/native-tabs-command.json","utf8"));}
      catch(error){if(error.code!=="ENOENT")throw error;}
      if(request?.serial===serial+1&&request.action==="next"){
        if(!api.keymap.commands().some(c=>c.id==="session.tab.next"))throw new Error("shortcut");
        api.keymap.dispatch("session.tab.next");serial=request.serial;record(null);
      }
    }catch{record("native-driver-refused");finish();}finally{busy=false;}
  },50);
  timer.unref?.();return finish;
}};
'''.replace('__NATIVE_VERSION__', NATIVE_TABS_VERSION.pattern).replace('__BASE__', json.dumps(str(base))).replace('__IDS__', json.dumps(session_ids))
    private_write(driver/'tui.js', source.encode())
    return {'OPENCODE_CLI_CONFIG_CONTENT':json.dumps({'plugins':[driver.as_uri()],
        'tabs':{'mode':'on','layout':'horizontal'}})}


def exercise_native_tabs(client, control, terminal, session_ids, base):
    client.tab_observations = []; client.tab_stage = 'attach'
    client.session_names = dict(zip(session_ids,('A','B','C')))
    client.call('subscribe')
    attachment = client.attach_tabs(terminal)
    rendered = None
    stage = 'initial-external'
    observed = None
    def state():
        nonlocal rendered, observed
        witness = base/'native-tabs-result.json'
        if witness.exists() and json.loads(witness.read_text()).get('blocked'):
            raise RuntimeError('Native driver stopped at an input/API gate')
        row = client.row(terminal)
        value = (row or {}).get('openCodeNativeTabs')
        observed = None if not value else {'count':len(value['snapshot']['tabs']),
            'complete':value['snapshot']['complete'],'controls':value['controlsAvailable'],
            'mode':value['presentation'],'route':value['snapshot']['route']['type']}
        if not value or not value['snapshot']['complete'] or not value['controlsAvailable']: return None
        proof = (value['bridgeID'], value['snapshot']['layoutGeneration'], value['reportSequence'])
        if value['presentation'] != 'native' and rendered != proof:
            client.call('openCodeTabsPresentation', {'_0':terminal, '_1':attachment,
                '_2':proof[0], '_3':proof[1], '_4':proof[2], '_5':True})
            rendered = proof
        return value
    def expect(predicate):
        try: return until(lambda: (lambda value: value if value and predicate(value) else None)(state()), 12)
        except TimeoutError as error: raise RuntimeError(f'Native step {stage} unconfirmed: {observed}') from error
    def order(value): return [tab['sessionID'] for tab in value['snapshot']['tabs']]
    def command(operation, predicate):
        nonlocal stage
        stage = operation['type']
        client.tab_stage = stage
        value = expect(lambda v: v['presentation']=='external')
        try:
            client.call('openCodeTabOperation', {'_0':terminal, '_1':attachment, '_2':value['bridgeID'],
                '_3':value['snapshot']['layoutGeneration'], '_4':operation})
        except RuntimeError as error: raise RuntimeError(f'Native step {stage}: {error}') from error
        return expect(lambda v: predicate(v) and v['presentation']=='external')
    a,b,c = session_ids
    expect(lambda v: order(v)==session_ids and v['presentation']=='external')
    command({'type':'select','sessionID':b}, lambda v: v['snapshot']['route']=={'type':'session','sessionID':b})
    command({'type':'move','sessionID':c,'before':a}, lambda v: order(v)==[c,a,b])
    command({'type':'close','sessionID':b}, lambda v: order(v)==[c,a])
    command({'type':'reopen'}, lambda v: b in order(v))
    command({'type':'new'}, lambda v: v['snapshot']['route']=={'type':'home'} and len(order(v))==3 and v['presentation']=='external')
    command({'type':'select','sessionID':a}, lambda v: v['snapshot']['route'].get('sessionID')==a)
    private_write(base/'native-tabs-command.json', json.dumps({'serial':1,'action':'next'}).encode())
    expect(lambda v: v['snapshot']['route'].get('sessionID')==b)
    client.call('resize', {'_0':terminal,'_1':attachment,'_2':120,'_3':36})
    expect(lambda v: v['presentation']=='external')
    # Closing every native tab must preserve the one terminal/PTY and its root data.
    for identity in [c,a,b]: command({'type':'close','sessionID':identity}, lambda v, identity=identity: identity not in order(v))
    expect(lambda v: not order(v) and v['snapshot']['route']=={'type':'home'} and v['presentation']=='external')
    command({'type':'reopen'}, lambda v: b in order(v))
    expect(lambda v: v['presentation']=='external')
    legacy = Client(control)
    try:
        # Admission returns only after the production plugin proves native restoration.
        legacy.call('attach', {'_0':terminal})
        request = legacy.last_request
        while request not in legacy.presented: legacy.frame()
        expect(lambda v: v['presentation']=='native')
    finally: legacy.socket.close()
    rows = client.call('list')['sessions']['_0']
    if len(rows)!=1 or rows[0]['id']!=terminal: raise RuntimeError('Native tabs changed terminal membership')
    if (rows[0].get('activity',{}).get('status',{}).get('lastTurnResult')): raise RuntimeError('Empty native tabs invented a turn result')
    return {'focus_move_close_reopen_home':True,'native_command_reflection':True,
            'computed_hide_and_legacy_restore':True,'one_terminal_after_last_close':True,
            'canonical_frames_drained':True,'provider_prompt_or_reply_calls':0,
            'gui_rendering':'not exercised: structural RPC client acknowledges drained canonical frames'}


def prepare_synthetic_driver(base, version, *, first_turn=False):
    """Gate native SDK prompts on this disposable Host's healthy root or home state."""
    seed_contract(version)
    if first_turn and not is_v2_version(version): raise ValueError('First-turn acceptance requires a verified native v2')
    gates = base/'prompt-gates'; gates.mkdir(mode=0o700)
    v2 = is_v2_version(version)
    driver = base/'synthetic-driver'; driver.mkdir(mode=0o700)
    source = r'''import {readFileSync, writeFileSync} from "node:fs";
function start(api) {
  let submitted = false;
  const terminal = process.env.MUXHAVEN_TERMINAL_ID;
  if (!/^[0-9a-f-]{36}$/i.test(terminal ?? "") || typeof api?.client?.session?.prompt !== "function") return () => {};
  const gate = __GATES__ + "/" + terminal.toUpperCase() + ".json";
  const deadline = Date.now() + 45000;
  const finish = () => clearInterval(timer);
  const record = blocked => writeFileSync(gate + ".result", JSON.stringify({blocked}), {mode:0o600});
  const timer = setInterval(async () => {
    if (submitted || Date.now() > deadline) { finish(); return; }
    let request;
    try { request = JSON.parse(readFileSync(gate, "utf8")); }
    catch (error) { if (error.code !== "ENOENT") { submitted = true; finish(); record("invalid-private-gate"); } return; }
    const route = __V2__ ? api.ui.router.current() : api.route.current;
    const selected = __V2__ ? route?.sessionID : route?.params?.sessionID;
    if (__FIRST_TURN__) {
      if (request.newConversation !== true || route?.type !== "home") return;
    } else if (selected !== request.sessionID || !selected?.startsWith("ses")) return;
    // Never dismiss, answer or type through a dialog. Native permission decisions remain native.
    if (!__V2__ && api.ui.dialog.open !== false) { submitted = true; finish(); record("native-dialog-open"); return; }
    if (__NATIVE_TABS__ && api.keymap?.mode?.current?.() !== "base") { submitted = true; finish(); record("native-dialog-open"); return; }
    submitted = true; finish();
    try {
      let sessionID = selected;
      if (__FIRST_TURN__) {
        const created = await api.client.session.create({location:api.location ?? {directory:process.cwd()}});
        if (!created?.id?.startsWith("ses")) throw new Error("No native session identity");
        sessionID = created.id;
        api.ui.router.navigate({type:"session", sessionID});
      }
      const input = __V2__ ? {sessionID, text:"Reply with OK"} :
        {sessionID:selected, parts:[{type:"text", text:"Reply with OK"}]};
      await api.client.session.prompt(input, {throwOnError:true}); record(null);
    } catch { record("native-prompt-request"); }
  }, 50);
  timer.unref?.();
  if (!__V2__) api.lifecycle.onDispose(finish);
  return finish;
}
export default {id:"muxhaven.disposable.synthetic", __ENTRY__:start};
'''.replace('__GATES__', json.dumps(str(gates))).replace('__NATIVE_TABS__', str(is_native_tabs_version(version)).lower()).replace('__V2__', str(v2).lower()).replace('__FIRST_TURN__', str(first_turn).lower()).replace('__ENTRY__', 'setup' if v2 else 'tui')
    file = driver/('tui.js' if v2 else 'tui.mjs'); private_write(file, source.encode())
    if v2: return {'OPENCODE_CLI_CONFIG_CONTENT':json.dumps({'plugins':[driver.as_uri()]})}
    config = base/'synthetic-tui.json'; private_write(config, json.dumps({'plugin':[file.as_uri()]}).encode())
    return {'OPENCODE_TUI_CONFIG':str(config)}


def status_summary(row):
    status = (row or {}).get('activity', {}).get('status', {})
    return {'agent': status.get('agent'), 'monitoring': status.get('monitoring'),
            'bound': bool(status.get('boundSession', {}).get('rawValue')),
            'result': status.get('lastTurnResult', {}).get('status'),
            'ignored_reason': status.get('evidence', {}).get('ignoredReason')}


def wait_for_first_turn(client, terminal):
    def completed():
        status = (client.row(terminal) or {}).get('activity',{}).get('status',{})
        if status.get('monitoring') != 'live': raise RuntimeError('Native first turn lost monitoring')
        return status.get('lastTurnResult',{}).get('status') == 'completed'
    return until(completed,45)


def run(args):
    if args.scenario in ('shared-services','configuration-isolation'):
        import importlib.util
        spec=importlib.util.spec_from_file_location('shared_services',Path(__file__).with_name('shared-services.py'))
        shared=importlib.util.module_from_spec(spec); spec.loader.exec_module(shared)
        path,result=shared.run_phase(args.host,args.opencode,args.expect_version,candidate=True,
            isolation=args.scenario=='configuration-isolation')
        print(str(path)); return 0 if result['passed'] else 1
    base = Path(tempfile.mkdtemp(prefix='mh-live-',dir='/private/tmp')); base.chmod(0o700)
    prepare_workspace(base)
    env = sanitized_environment(base, args.opencode)
    processes = []; client = None; terminals = []; fixture = None; binary = None; binary_identity = None
    result = {'passed':False, 'scenario':args.scenario, 'expected_version':args.expect_version, 'scratch':str(base)}
    def spawn(argv, log, environment=env):
        descriptor = os.open(base/log, os.O_WRONLY|os.O_CREAT|os.O_EXCL, 0o600)
        with os.fdopen(descriptor, 'wb') as output:
            child = subprocess.Popen(argv, env=environment, cwd=base/'project', stdin=subprocess.DEVNULL,
                                     stdout=output, stderr=subprocess.STDOUT, start_new_session=True)
        processes.append(child); return child
    try:
        native_tabs = args.scenario == 'native-window-tabs'
        if native_tabs and not is_native_tabs_version(args.expect_version):
            raise ValueError('Native window tabs require a stable OpenCode 2.2.x, 2.3.x or 2.4.x release before any runtime probe')
        # This check precedes every server/Host/model launch.
        binary = verify_runtime(args.opencode, args.expect_version, env, base/'project')
        binary_identity = binary.stat()
        host_binary = args.host.resolve(strict=True)
        result.update(opencode_sha256=hashlib.sha256(binary.read_bytes()).hexdigest(),
                      host_sha256=hashlib.sha256(host_binary.read_bytes()).hexdigest(),
                      profile='v2_'+args.expect_version.replace('.','_') if is_v2_version(args.expect_version) else 'v1')
        synthetic = args.scenario in ('synthetic-turns', 'first-turn')
        first_turn = args.scenario == 'first-turn'
        if first_turn and not is_v2_version(args.expect_version): raise ValueError('First-turn acceptance requires a verified native v2')
        if synthetic:
            fixture = http.server.ThreadingHTTPServer(('127.0.0.1',0), FixtureModel)
            fixture.daemon_threads = True
            threading.Thread(target=fixture.serve_forever, daemon=True).start()
            config = fixture_configuration(args.expect_version, fixture.server_address[1])
            env.update(prepare_synthetic_driver(base, args.expect_version, first_turn=first_turn))
        else: config = {'update':'disable','share':'disabled'} if is_v2_version(args.expect_version) else {'autoupdate':False,'share':'disabled'}
        selected_config = base/'selected.json'; private_write(selected_config, json.dumps(config).encode())
        env['OPENCODE_CONFIG'] = str(selected_config)
        with socket.socket() as listener: listener.bind(('127.0.0.1',0)); port = listener.getsockname()[1]
        password = uuid.uuid4().hex  # Seed fixture credential only; never adopted by the managed TUI.
        seed_env = dict(env, OPENCODE_SERVER_PASSWORD=password)
        seed = spawn([str(binary),'serve','--hostname','127.0.0.1','--port',str(port)], 'seed.log', seed_env)
        health, create = seed_contract(args.expect_version)
        until(lambda: loopback_request(port, health, password=password))
        session_ids = []
        for label in (('A','B','C') if native_tabs else ('A','B')):
            body = {'title':'MuxHaven disposable '+label}
            if is_v2_version(args.expect_version): body['location'] = {'directory':str(base/'project')}
            answer = loopback_request(port, create, body, password)
            session_ids.append((answer['data'] if is_v2_version(args.expect_version) else answer)['id'])
        stop(seed); result['seed_stopped_before_tui'] = seed.poll() is not None
        if native_tabs: env.update(prepare_native_tabs_driver(base, session_ids))
        namespace = 'test.muxhaven.v2.'+uuid.uuid4().hex
        hashed = 14695981039346656037
        for byte in namespace.encode(): hashed = ((hashed^byte)*1099511628211)&((1<<64)-1)
        host = spawn([str(host_binary),'--namespace',namespace,'--storage-path',str(base/'store'),'--socket-base',str(base)],'host.log')
        control = base/f'mh-{hashed:x}'/'c'; until(control.exists)
        client = Client(control); result['host_identity'] = client.hello.get('buildIdentity')
        result['launch_revision'] = client.hello.get('openCodeLaunchRevision')
        result['required_launch_revision'] = required_launch_revision(args.expect_version)
        validate_host_capabilities(client.hello, args.expect_version, native_tabs=native_tabs)
        if native_tabs:
            result['native_tabs_revision'] = client.hello.get('openCodeNativeTabsRevision')
            result['native_tab_attention_revision'] = client.hello.get('openCodeTabAttentionRevision')
        for session_id in ([None, None] if first_turn else session_ids[:1] if native_tabs else session_ids):
            spec = {'executable':'/bin/zsh','arguments':[],'environment':env,'workingDirectory':str(base/'project'),
                    'title':'Disposable loader check','harness':'shell','columns':100,'rows':30,
                    'directHarnessStartup':True,'shellIntegrationEnabled':False,
                    'openCodeConfiguration':{'id':str(uuid.uuid4()),'name':'Fixture','path':str(selected_config)},
                    'startup':{'harness':'opencode', **({'resumeSessionID':{'rawValue':session_id}} if session_id else {})}}
            terminal = client.call('create',{'_0':spec})['session']['_0']['id']; terminals.append(terminal)
            def ready():
                row = client.row(terminal); status = (row or {}).get('activity',{}).get('status',{})
                return row if status.get('evidence',{}).get('source') == 'openCodeTUI' and status.get('boundSession',{}).get('rawValue') == session_id and status.get('monitoring') == 'live' else None
            row = until(ready,45)
            status = row['activity']['status']
            if synthetic:
                if status['agent'] != 'idle': raise RuntimeError('Disposable session was not idle before prompt submission')
                gate = {'newConversation':True} if first_turn else {'sessionID':session_id}
                private_write(base/'prompt-gates'/(str(uuid.UUID(terminal['rawValue'])).upper()+'.json'), json.dumps(gate).encode())
                if first_turn: wait_for_first_turn(client, terminal)
            if args.scenario == 'selection' and (status['agent'] != 'idle' or 'lastTurnResult' in status):
                raise RuntimeError('Initial idle was not cleanly attributed')
        result['independent_initial_bindings'] = 'not applicable: starts at home' if first_turn else 'not applicable: one TUI' if native_tabs else True
        if first_turn: result['independent_initial_home_states'] = True
        result['idle_without_completion'] = True if args.scenario == 'selection' else 'not applicable: SDK prompt scenario'
        # The Host is launched with this run's scratch as --socket-base, so its
        # per-launch MuxHaven-<instance> root is directly under base, not base/tmp.
        # Keep the run-local tmp and inherited-temp fallback probes.
        overlays = find_artifacts([base, base/'tmp', system_temporary_directory()], terminals)
        if not private_artifacts_valid(overlays, terminals, args.expect_version):
            raise RuntimeError('Private loader artifact shape/modes were not established')
        result['private_artifacts'] = True
        if native_tabs:
            private_write(base/'native-tabs-start.json', b'{"ready":true}')
            result['native_tabs'] = exercise_native_tabs(client, control, terminals[0], session_ids, base)
        if synthetic:
            def completed():
                statuses = [(client.row(terminal) or {}).get('activity',{}).get('status',{}) for terminal in terminals]
                if first_turn and any(status.get('monitoring') != 'live' for status in statuses):
                    raise RuntimeError('Native first turn falsely lost monitoring')
                return all(status.get('lastTurnResult',{}).get('status') == 'completed' for status in statuses)
            until(completed,45)
            if first_turn: result['new_conversation_first_turns'] = True
            result['synthetic_provider_turn'] = FixtureModel.requests > 0
            if not result['synthetic_provider_turn']: raise RuntimeError('No request reached the disposable fixture model')
        result['manual_selection_A_B_A'] = 'open: user-operated procedure'
        result['passed'] = True
    except Exception as error:
        result['error'] = type(error).__name__+': '+str(error)
        if client:
            try: result['final_statuses'] = [status_summary(client.row(terminal)) for terminal in terminals]
            except Exception as diagnostic: result['diagnostic_error'] = type(diagnostic).__name__
    finally:
        if client:
            if hasattr(client, 'tab_observations'):
                private_write(base/'native-observations.json',json.dumps(client.tab_observations).encode())
            try:
                # This client is connected only to the random disposable Host namespace.
                # A failed create can leave a retained row without returning its ID.
                owned = client.call('list')['sessions']['_0']
                for row in owned:
                    terminal = row['id']
                    client.call('terminateForQuit',{'_0':[terminal]}); client.call('forget',{'_0':terminal})
                result['owned_terminals_cleaned'] = not client.call('list')['sessions']['_0']
                client.call('stopIfIdle')
            except Exception as error: result['cleanup_error'] = type(error).__name__
            client.socket.close()
        if fixture: result['fixture_model_requests'] = FixtureModel.requests
        cleanup = []
        for child in reversed(processes):
            try: stop(child)
            except Exception as error: cleanup.append(type(error).__name__)
        if fixture: fixture.shutdown(); fixture.server_close()
        result['owned_processes_cleaned'] = not cleanup and all(child.poll() is not None for child in processes)
        if binary and binary_identity:
            after = binary.stat()
            result['official_binary_unchanged'] = ((binary_identity.st_dev,binary_identity.st_ino,binary_identity.st_mtime_ns,binary_identity.st_size)
                == (after.st_dev,after.st_ino,after.st_mtime_ns,after.st_size)
                and hashlib.sha256(binary.read_bytes()).hexdigest() == result.get('opencode_sha256'))
            if not result['official_binary_unchanged']: result['passed'] = False
        result['passed'] = result['passed'] and result.get('owned_terminals_cleaned',False) and result['owned_processes_cleaned']
        private_write(base/'result.json',(json.dumps(result,indent=2)+'\n').encode())
        print(json.dumps(result,indent=2))
    return 0 if result['passed'] else 1


if __name__ == '__main__':
    raise SystemExit(run(arguments()))
