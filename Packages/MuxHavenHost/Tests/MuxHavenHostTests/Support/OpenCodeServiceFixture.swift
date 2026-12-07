#if canImport(Darwin)
import Foundation
import Dispatch
import Darwin
import MuxHavenCore
import MuxHavenIngress
@testable import MuxHavenHost

/// Owner-independent completion observation for a controlled child process.
/// It retains the real process exit source and completion flag together, so an
/// inconclusive join must retain this object rather than only the fixture root.
/// It observes a borrowed child and never signals or reaps it. The flag and
/// observer are immutable after initialization; `ExitFlag` guards its mutable
/// state with its own lock.
final class OpenCodeServiceChildObservation: @unchecked Sendable {
    private final class ExitFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var fired = false

        func fire() {
            lock.lock(); fired = true; lock.unlock()
        }

        var isFired: Bool { lock.withLock { fired } }
    }

    let pid: pid_t
    private let observer: OpenCodeClientProcess
    private let flag: ExitFlag

    init(pid: pid_t) throws {
        self.pid = pid
        let flag = ExitFlag()
        self.flag = flag
        observer = try OpenCodeClientProcess.observeExit(
            of: try OpenCodeClientProcess.identity(of: pid)) { flag.fire() }
    }

    /// Both the process-exit event and actual PID absence are required. PID
    /// absence alone is not completion evidence.
    var hasExited: Bool {
        guard flag.isFired else { return false }
        if kill(pid, 0) == 0 { return false }
        return errno == ESRCH
    }

    /// Polls without `Task.sleep`, so a cancelled test task cannot turn this
    /// cleanup join into a silent negative result.
    func waitForExit(timeout: Duration = .seconds(10)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if hasExited { return true }
            await withCheckedContinuation { continuation in
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(20)) {
                    continuation.resume()
                }
            }
        }
        return hasExited
    }
}

/// Failure-only retention for the fixture and the actual owner-independent
/// handles that are still needed to resolve an inconclusive join. The static
/// store keeps the fixture alive so its `deinit` cannot delete the root while a
/// controlled child, caller task or ending producer is outstanding.
private final class OpenCodeServiceFixtureRetention: @unchecked Sendable {
    struct Entry {
        let fixture: OpenCodeServiceFixture
        let children: [OpenCodeServiceChildObservation]
        let tasks: [Task<Void, Never>]
        let endingTasks: [Task<Void, Error>]
    }

    private let lock = NSLock()
    private var entries: [Entry] = []

    func retain(_ entry: Entry) {
        lock.lock(); entries.append(entry); lock.unlock()
    }
}

/// Test-only immutable fixture. Every stored property is `let`; the only
/// mutation is `deinit` removing its own private root after the owning test has
/// joined. Marking it Sendable lets tests read the immutable paths/events from
/// bounded polling closures without sharing captured state.
final class OpenCodeServiceFixture: @unchecked Sendable {
    let root: URL
    let executable: URL
    let environment: [String: String]
    let sseGate: URL?
    let turnGate: URL?
    /// Opt-in lifetime link. This process holds the exclusive lock with
    /// CLOEXEC set; the opted-in fixture client and service watch the file with a
    /// blocking flock. A whole-helper failure releases the lock and the
    /// fixture children exit without the test identifying or signalling PIDs.
    let ownershipLock: URL?
    private let ownershipFD: Int32?
    static let ownershipWatcher = """
    import fcntl, threading
    ownership_lock=os.environ.get('FAKE_OWNERSHIP_LOCK')
    if ownership_lock:
        def watch_owner():
            try:
                owner=os.open(ownership_lock, os.O_RDWR)
                fcntl.flock(owner, fcntl.LOCK_EX)
            except Exception:
                return
            os._exit(70)
        threading.Thread(target=watch_owner,daemon=True).start()
    """
    private let retentionLock = NSLock()
    private var rootRetainedForUnresolvedOwnership = false
    private static let unresolvedRetention = OpenCodeServiceFixtureRetention()
    static func make(mode: String = "ready", version: String = "2.2.0", wireTextBytes: Int? = nil,
                     tuiReport: Bool = false, tuiTabs: [String] = [], tuiSelected: String? = nil,
                     activeSessionID: String? = nil, tuiReportDelay: Double = 0,
                     tuiOutcome: Bool = false, tuiChild: String? = nil, tuiChildKnown: Bool = true,
                     sseTurn: Bool = false, sseTurnHold: Bool = false, sseHold: Bool = false,
                     sseCloseAfter: String? = nil, sseTurnBackward: Bool = false,
                     sseTurnStartSeq: Int = 1,
                     logFloor: Int? = nil, logMissing: Bool = false,
                     contextFailID: String? = nil,
                     commentInterval: Double? = nil, interruptHold: Bool = false,
                     controlRejectKinds: [String] = [], slowInterpreterStartup: Bool = false,
                     startupGate: Bool = false, sessionParents: [String: String] = [:],
                     pendingForm: String? = nil, pendingPermission: String? = nil,
                     formReplyStatus: String = "204", permissionReplyStatus: String = "204",
                     watchOwnership: Bool = false) throws -> OpenCodeServiceFixture {
        try .init(mode: mode, version: version, wireTextBytes: wireTextBytes, tuiReport: tuiReport,
                  tuiTabs: tuiTabs, tuiSelected: tuiSelected, activeSessionID: activeSessionID,
                  tuiReportDelay: tuiReportDelay, tuiOutcome: tuiOutcome, tuiChild: tuiChild,
                  tuiChildKnown: tuiChildKnown, sseTurn: sseTurn, sseTurnHold: sseTurnHold,
                  sseHold: sseHold, sseCloseAfter: sseCloseAfter, sseTurnBackward: sseTurnBackward,
                  sseTurnStartSeq: sseTurnStartSeq,
                  logFloor: logFloor, logMissing: logMissing,
                   contextFailID: contextFailID, commentInterval: commentInterval, interruptHold: interruptHold,
                   controlRejectKinds: controlRejectKinds, slowInterpreterStartup: slowInterpreterStartup,
                   startupGate: startupGate, sessionParents: sessionParents,
                   pendingForm: pendingForm, pendingPermission: pendingPermission,
                   formReplyStatus: formReplyStatus, permissionReplyStatus: permissionReplyStatus,
                   watchOwnership: watchOwnership)
    }
    private init(mode: String, version: String, wireTextBytes: Int?, tuiReport: Bool,
                 tuiTabs: [String], tuiSelected: String?, activeSessionID: String?, tuiReportDelay: Double,
                 tuiOutcome: Bool, tuiChild: String?, tuiChildKnown: Bool, sseTurn: Bool,
                 sseTurnHold: Bool, sseHold: Bool, sseCloseAfter: String?, sseTurnBackward: Bool,
                 sseTurnStartSeq: Int,
                 logFloor: Int?, logMissing: Bool, contextFailID: String?, commentInterval: Double?,
                 interruptHold: Bool,
                  controlRejectKinds: [String], slowInterpreterStartup: Bool,
                   startupGate: Bool, sessionParents: [String: String],
                   pendingForm: String?, pendingPermission: String?,
                   formReplyStatus: String, permissionReplyStatus: String, watchOwnership: Bool) throws {
        root = try PrivateRuntimeDirectory.prepare(at: FileManager.default.temporaryDirectory.appendingPathComponent("srv-" + UUID().uuidString.prefix(8)))
        executable = root.appendingPathComponent("opencode")
        if watchOwnership {
            let lock = root.appendingPathComponent("helper-lock")
            let lockFD = Darwin.open(lock.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
            guard lockFD >= 0 else { throw POSIXError(.EIO) }
            guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else {
                let code = errno
                Darwin.close(lockFD)
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
            ownershipLock = lock
            ownershipFD = lockFD
        } else {
            ownershipLock = nil
            ownershipFD = nil
        }
        let gate = sseHold ? root.appendingPathComponent("sse-gate") : nil
        sseGate = gate
        let activeTurnGate = sseTurnHold
            ? root.appendingPathComponent("sse-turn-gate") : nil
        turnGate = activeTurnGate
        var values = ["HOME":root.path, "PATH":"/usr/bin:/bin", "FAKE_MODE":mode, "FAKE_VERSION":version,
                      "FAKE_EVENTS":root.appendingPathComponent("events").path,
                      "FAKE_OPTIONS_GATE":root.appendingPathComponent("options-gate").path,
                      "FAKE_STAGES":root.appendingPathComponent("stages").path,
                      "FAKE_INTERRUPT_RELEASE":root.appendingPathComponent("interrupt-release").path,
                      "MUXHAVEN_TERMINAL_ID":"must-not-leak", "OPENCODE_CLI_CONFIG_CONTENT":"must-not-leak"]
        if let ownershipLock { values["FAKE_OWNERSHIP_LOCK"] = ownershipLock.path }
        if let wireTextBytes { values["FAKE_WIRE_TEXT_BYTES"] = String(wireTextBytes) }
        if !sessionParents.isEmpty {
            values["FAKE_SESSION_PARENTS"] = String(
                decoding: try JSONSerialization.data(withJSONObject: sessionParents, options: [.sortedKeys]),
                as: UTF8.self)
        }
        if let pendingForm { values["FAKE_PENDING_FORM"] = pendingForm }
        if let pendingPermission { values["FAKE_PENDING_PERMISSION"] = pendingPermission }
        values["FAKE_FORM_REPLY_STATUS"] = formReplyStatus
        values["FAKE_PERMISSION_REPLY_STATUS"] = permissionReplyStatus
        if tuiReport { values["FAKE_TUI_REPORT"] = "1" }
        if !tuiTabs.isEmpty { values["FAKE_TUI_TABS"] = tuiTabs.joined(separator: ",") }
        if let tuiSelected { values["FAKE_TUI_SELECTED"] = tuiSelected }
        if let activeSessionID { values["FAKE_ACTIVE_ID"] = activeSessionID }
        if let activeTurnGate { values["FAKE_SSE_TURN_HOLD"] = activeTurnGate.path }
        if tuiReportDelay > 0 { values["FAKE_TUI_REPORT_DELAY"] = String(tuiReportDelay) }
        if tuiOutcome { values["FAKE_TUI_OUTCOME"] = "1" }
        if let tuiChild { values["FAKE_TUI_CHILD"] = tuiChild }
        if !tuiChildKnown { values["FAKE_TUI_CHILD_KNOWN"] = "0" }
        if sseTurn { values["FAKE_SSE_TURN"] = "1" }
        values["FAKE_SSE_TURN_START_SEQ"] = String(sseTurnStartSeq)
        if let gate { values["FAKE_SSE_HOLD"] = gate.path }
        if let sseCloseAfter { values["FAKE_SSE_CLOSE_AFTER"] = sseCloseAfter }
        if sseTurnBackward { values["FAKE_SSE_BACKWARD"] = "1" }
        if let logFloor { values["FAKE_LOG_FLOOR"] = String(logFloor) }
        if logMissing { values["FAKE_LOG_MISSING"] = "1" }
        if let contextFailID { values["FAKE_CONTEXT_FAIL_ID"] = contextFailID }
        if let commentInterval { values["FAKE_COMMENT_INTERVAL"] = String(commentInterval) }
        if interruptHold { values["FAKE_INTERRUPT_GATE"] = root.appendingPathComponent("interrupt-gate").path }
        if !controlRejectKinds.isEmpty {
            values["FAKE_CONTROL_REJECT_KINDS"] = controlRejectKinds.joined(separator: ",")
        }
        if slowInterpreterStartup { values["FAKE_SLOW_INTERPRETER_STARTUP"] = "1" }
        if startupGate { values["FAKE_READY_GATE"] = root.appendingPathComponent("ready-gate").path }
        environment = values
        let program = root.appendingPathComponent("service.py")
        // The launcher answers the exact `--version` probe itself and only then
        // hands the real service invocation to the interpreter via `exec`. That
        // keeps the controlled stdin pipe, the PID and the exit status the same
        // as the previous single-file fixture while the version probe no longer
        // pays interpreter start-up. Both branches are shell built-ins, so the
        // launcher adds no process and needs no path quoting.
        let source = """
        #!/bin/sh
        if [ "$#" = 1 ] && [ "$1" = "--version" ]; then
            printf '%s\\n' "${FAKE_VERSION-2.2.0}"
            exit 0
        fi
        case $0 in
            */*) dir=${0%/*} ;;
            *) self=$(command -v "$0") || self=$0; dir=${self%/*} ;;
        esac
        exec /usr/bin/python3 "$dir/service.py" "$@"
        """
        let watcher = ownershipLock == nil ? "" : "\n" + Self.ownershipWatcher
        let python = #"""
        import sys, os, time\#(watcher)
        if sys.argv[1:3] == ['debug','paths'] and len(sys.argv) > 3 and sys.argv[3] == 'db':
            print(os.environ.get('OPENCODE_DB','')); sys.exit(0)
        stage_path=os.environ.get('FAKE_STAGES')
        stage_start=time.monotonic()
        def diagnose(line):
            if not stage_path: return
            try:
                with open(stage_path,'a') as f: f.write('%.6f %s' % (time.monotonic()-stage_start, line) + chr(10))
            except Exception: pass
        diagnose('interpreter:start')
        if os.environ.get('FAKE_SLOW_INTERPRETER_STARTUP')=='1': time.sleep(2.5)
        diagnose('interpreter:startup-complete')
        import os, json, time, threading, base64, signal, socket, socketserver, tty
        from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
        mode=os.environ['FAKE_MODE']
        def record(line):
            with open(os.environ['FAKE_EVENTS'],'a') as f: f.write(line+'\n')
        def tui_reporting():
            try: tty.setraw(0)
            except Exception: pass
            terminal=os.environ.get('MUXHAVEN_TERMINAL_ID',''); bridge=os.environ.get('MUXHAVEN_OPENCODE_BRIDGE_ID','')
            status=os.environ.get('MUXHAVEN_STATUS_SOCKET',''); control=os.environ.get('MUXHAVEN_OPENCODE_CONTROL_SOCKET','')
            tabs=[value for value in os.environ.get('FAKE_TUI_TABS','').split(',') if value]
            selected=os.environ.get('FAKE_TUI_SELECTED') or (tabs[0] if tabs else '')
            if selected and selected not in tabs: tabs.append(selected)
            child=os.environ.get('FAKE_TUI_CHILD','')
            child_known=os.environ.get('FAKE_TUI_CHILD_KNOWN','1')=='1'
            delay=float(os.environ.get('FAKE_TUI_REPORT_DELAY','0'))
            sequence=[1]; layout=[1]; scope=[1]; selection=[1]; route=[child or selected]; closed=[False]
            def snapshot():
                root_id=selected or None
                route_session=route[0]
                route_id=route_session or None
                family=[]
                if root_id: family.append({'id':root_id})
                if child and child_known and child != root_id: family.append({'id':child,'parentID':root_id})
                active_id=os.environ.get('FAKE_ACTIVE_ID','')
                is_active=bool(route_session) and active_id==route_session
                payload={'revision':3,'bridgeID':bridge,'sequence':sequence[0],
                        'selectionGeneration':selection[0],'sdk':'v2','providerVersion':os.environ.get('FAKE_VERSION','2.2.0'),
                        'selectedSessionID':route_id,'rootSessionID':root_id,
                        'activity':'working' if is_active else 'idle','complete':True,
                        'sessions':family,'requests':[],
                        'activeSessionIDs':[route_session] if is_active else [],
                        'nativeTabs':{'layoutGeneration':layout[0],'enabled':True,
                            'route':{'type':'session','sessionID':route_id} if route_id else {'type':'home'},
                            'tabs':[{'sessionID':tab,'title':tab,'active':tab==selected,'busy':False,'attention':False} for tab in tabs],
                            'canCreate':False,'canReopen':False,'complete':True},
                        'tabAttention':{'scopeGeneration':scope[0],'rootSessionIDs':list(tabs),
                            'sessions':[{'id':tab} for tab in tabs],'requests':[],'complete':True}}
                if os.environ.get('FAKE_TUI_OUTCOME')=='1':
                    payload['turnID']='v2:execution:evt_turn'
                    payload['outcome']={'status':'completed','id':'v2:event:evt_result'}
                return payload
            def send_report():
                payload=json.dumps(snapshot(),sort_keys=True).encode()
                wire=json.dumps({'terminalID':{'rawValue':terminal},'source':'openCodePlugin',
                                 'payload':base64.b64encode(payload).decode()}).encode()
                for _ in range(200):
                    try:
                        client=socket.socket(socket.AF_UNIX,socket.SOCK_STREAM); client.settimeout(1); client.connect(status)
                        client.sendall(wire); client.shutdown(socket.SHUT_WR); client.close(); return
                    except Exception: time.sleep(.02)
            def control_loop():
                connection=None
                for _ in range(200):
                    try:
                        connection=socket.socket(socket.AF_UNIX,socket.SOCK_STREAM); connection.settimeout(1); connection.connect(control); break
                    except Exception: connection=None; time.sleep(.02)
                if not connection: return
                connection.settimeout(.2); buffer=b''
                hello={'revision':1,'type':'hello','body':{'terminalID':terminal,'bridgeID':bridge,
                        'providerVersion':os.environ.get('FAKE_VERSION','2.2.0'),'ownerPID':os.getpid()}}
                header=len(json.dumps(hello).encode()).to_bytes(4,'big')
                connection.sendall(header+json.dumps(hello).encode())
                while not closed[0]:
                    try: chunk=connection.recv(4096)
                    except socket.timeout: continue
                    except OSError: return
                    if not chunk: return
                    buffer+=chunk
                    while len(buffer)>=4:
                        size=int.from_bytes(buffer[:4],'big')
                        if size<=0 or size>4096: return
                        if len(buffer)<size+4: break
                        message=json.loads(buffer[4:4+size]); buffer=buffer[size+4:]
                        if message.get('type')!='command': continue
                        body=message.get('body') or {}; operation=body.get('operation') or {}; kind=operation.get('type')
                        confirmed=kind in ('open','select')
                        rejected=set(v for v in os.environ.get('FAKE_CONTROL_REJECT_KINDS','').split(',') if v)
                        record('tui-tab:'+str(kind)+':'+str(operation.get('sessionID','')))
                        if kind in rejected:
                            disposition='unavailable'
                        else:
                            disposition='confirmed' if confirmed else 'unavailable'
                            if kind=='open':
                                session=operation.get('sessionID')
                                if session and session not in tabs: tabs.append(session)
                                layout[0]+=1; scope[0]+=1
                            elif kind=='select':
                                session=operation.get('sessionID')
                                if session in tabs: route[0]=session; selection[0]+=1; layout[0]+=1; scope[0]+=1
                            sequence[0]+=1; send_report()
                        receipt={'commandID':body.get('id'),'bridgeID':bridge,'sequence':body.get('sequence'),
                                 'disposition':disposition,'observedReportSequence':sequence[0]}
                        frame=json.dumps({'revision':1,'type':'receipt','body':receipt}).encode()
                        connection.sendall(len(frame).to_bytes(4,'big')+frame)
            def stdin_loop():
                while True:
                    try: chunk=os.read(0,4096)
                    except Exception: chunk=b''
                    if not chunk:
                        record('tui-eof'); closed[0]=True; return
                    record('tui-input:'+chunk.hex())
            def stop(*_):
                record('tui-exit'); closed[0]=True; sys.exit(0)
            signal.signal(signal.SIGHUP, stop); signal.signal(signal.SIGTERM, stop)
            threading.Thread(target=stdin_loop,daemon=True).start()
            if delay: time.sleep(delay)
            # Revision 3 native tabs are valid only after the control hello negotiates the
            # tab revision. Connect the control peer first, then publish the first accepted
            # snapshot, matching the production plugin's ordering.
            threading.Thread(target=control_loop,daemon=True).start()
            time.sleep(.15)
            send_report()
            while not closed[0]: time.sleep(.05)
        if sys.argv[1:2]==['--server']:
            record('tui-argv:'+json.dumps(sys.argv[1:],ensure_ascii=False))
            record('tui-pid:'+str(os.getpid())+'|'+os.environ.get('MUXHAVEN_OPENCODE_TUI_PID',''))
            record('tui-auth:'+('present' if os.environ.get('OPENCODE_PASSWORD') and os.environ.get('OPENCODE_PASSWORD')==os.environ.get('OPENCODE_SERVER_PASSWORD') else 'missing'))
            if os.environ.get('FAKE_TUI_REPORT')=='1':
                tui_reporting(); sys.exit(0)
            if os.environ.get('FAKE_TUI_WAIT')=='1': sys.stdin.buffer.read()
            sys.exit(7)
        record('start'); record('pid:'+str(os.getpid())); record('argv:'+json.dumps(sys.argv[1:]))
        record('opencode-config:'+os.environ.get('OPENCODE_CONFIG',''))
        record('opencode-db:'+os.environ.get('OPENCODE_DB',''))
        record('xdg-data:'+os.environ.get('XDG_DATA_HOME',''))
        diagnose('service:spawned')
        allowed_messaging = {'MUXHAVEN_AGENT_MESSAGE_SOCKET', 'MUXHAVEN_AGENT_MESSAGE_TOKEN'}
        if any(k.startswith('MUXHAVEN_') and k not in allowed_messaging for k in os.environ): record('marker-leak')
        if 'MUXHAVEN_AGENT_MESSAGE_SOCKET' in os.environ:
            record('agent-message-socket:'+os.environ.get('MUXHAVEN_AGENT_MESSAGE_SOCKET',''))
        if 'MUXHAVEN_AGENT_MESSAGE_TOKEN' in os.environ:
            record('agent-message-token:'+os.environ.get('MUXHAVEN_AGENT_MESSAGE_TOKEN',''))
        if 'OPENCODE_CLI_CONFIG_CONTENT' in os.environ: record('overlay-leak')
        if mode=='exit-early':
            diagnose('service:exit-early')
            sys.exit(7)
        password=os.environ.get('OPENCODE_PASSWORD','')
        comment_interval=float(os.environ.get('FAKE_COMMENT_INTERVAL','15'))
        info_calls=[0]
        class Handler(BaseHTTPRequestHandler):
            def log_message(self,*args): pass
            def send_json(self,value,status=200):
                body=json.dumps(value).encode()
                self.send_response(status); self.send_header('Content-Type','application/json')
                self.send_header('Content-Length',str(len(body))); self.end_headers(); self.wfile.write(body)
            def do_GET(self):
                diagnose('GET:entry')
                expected='Basic '+base64.b64encode(('opencode:'+password).encode()).decode()
                if mode=='bad-auth' or self.headers.get('Authorization')!=expected:
                    self.send_response(401); self.end_headers(); diagnose('GET:response:401'); return
                if mode=='redirect':
                    self.send_response(302); self.send_header('Location','http://127.0.0.1:1/foreign'); self.end_headers(); diagnose('GET:response:302'); return
                from urllib.parse import urlparse
                parts=[p for p in urlparse(self.path).path.split('/') if p]
                if mode in ('wire','wire-gap','wire-foreign'):
                    record('get:'+self.path)
                if parts==['api','event']:
                    self.send_response(200); self.send_header('Content-Type','text/event-stream')
                    self.send_header('Cache-Control','no-cache'); self.end_headers()
                    registration=b'data: {"id":"evt_connected","type":"server.connected","data":{}}\n\n'
                    if mode!='registration-held':
                        self.wfile.write(registration); self.wfile.flush()
                    if mode=='gated-options':
                        self.wfile.flush(); return
                    gate=os.environ.get('FAKE_SSE_HOLD','')
                    if gate:
                        record('sse-held')
                        while not os.path.exists(gate): time.sleep(.01)
                    if mode=='registration-held':
                        self.wfile.write(registration); self.wfile.flush()
                    if mode=='lose-after-start':
                        self.wfile.flush(); return
                    # The pinned upstream server emits a `: heartbeat` SSE comment, which the
                    # Host treats as authenticated upstream activity. Emit one immediately so
                    # a quiet conversation is established, then at the configured interval.
                    self.wfile.write(b': heartbeat\n\n'); self.wfile.flush()
                    if os.environ.get('FAKE_SSE_TURN')=='1':
                        session_id=os.environ.get('FAKE_ACTIVE_ID') or 'ses-a'
                        start_seq=int(os.environ.get('FAKE_SSE_TURN_START_SEQ','1'))
                        turn=[
                            {'id':'evt_turn_start','created':1.0,'type':'session.execution.started',
                             'data':{'sessionID':session_id},
                             'durable':{'aggregateID':session_id,'seq':start_seq,'version':1}},
                            {'id':'evt_turn_end','created':2.0,'type':'session.execution.succeeded',
                             'data':{'sessionID':session_id},
                             'durable':{'aggregateID':session_id,'seq':start_seq+1,'version':1}},
                        ]
                        if mode=='wire-gap' and os.path.exists(os.environ['FAKE_SSE_TURN_HOLD']):
                            turn=turn[1:]
                        if mode=='wire-foreign':
                            turn[0]['durable']['aggregateID']='ses-other'
                        for index, item in enumerate(turn):
                            if mode in ('wire','wire-gap','wire-foreign') and (os.environ.get('FAKE_SSE_TURN_HOLD') or os.environ.get('FAKE_SSE_HOLD')):
                                item['created']=time.time()*1000
                            if os.environ.get('FAKE_SSE_BACKWARD')=='1':
                                item['created']=2000.0 if item['type']=='session.execution.started' else 1000.0
                            self.wfile.write(b'data: '+json.dumps(item).encode()+b'\n\n')
                            self.wfile.flush()
                            if item['type']=='session.execution.started':
                                if mode in ('wire','wire-gap','wire-foreign'): record('turn-start-written')
                                gate=os.environ.get('FAKE_SSE_TURN_HOLD','')
                                if gate:
                                    while not os.path.exists(gate): time.sleep(.01)
                                if mode=='wire-gap': return
                                if os.environ.get('FAKE_SSE_CLOSE_AFTER')=='start': return
                            elif mode in ('wire-gap','wire-foreign'):
                                record('unpaired-end-written')
                                if os.environ.get('FAKE_SSE_CLOSE_AFTER')=='end': return
                            else:
                                record('turn-end-written')
                                if os.environ.get('FAKE_SSE_CLOSE_AFTER')=='end': return
                    while True:
                        time.sleep(comment_interval)
                        self.wfile.write(b': heartbeat\n\n'); self.wfile.flush()
                if parts==['api','info']:
                    if mode in ('lose-after-start','gated-options'):
                        info_calls[0]+=1
                        # Service readiness consumes the first identity read; leave the
                        # client's start-up read valid, then fail every reconnect.
                        if info_calls[0] > 2:
                            record('info-fail')
                            self.send_response(500); self.end_headers(); return
                    self.send_json({'version':'2.1.5' if mode=='wrong-version' else os.environ.get('FAKE_VERSION','2.2.0')}); return
                if parts==['api','session','active']:
                    active=os.environ.get('FAKE_ACTIVE_ID','')
                    self.send_json({'data': {active:{'type':'running'}} if active else {}}); return
                if len(parts)==5 and parts[:3]==['api','experimental','session'] and parts[4]=='log':
                    record('log:'+parts[3]+'?follow=false')
                    if os.environ.get('FAKE_LOG_MISSING')=='1':
                        self.send_response(404); self.end_headers(); return
                    floor=os.environ.get('FAKE_LOG_FLOOR')
                    rows=[]
                    if floor is not None:
                        for seq in range(0, int(floor)):
                            rows.append({'id':'evt_replay_%d' % seq, 'created':1.0,
                                         'type':'session.execution.started',
                                         'data':{'sessionID':parts[3]},
                                         'durable':{'aggregateID':parts[3],'seq':seq,'version':1}})
                    marker={'type':'log.synced','aggregateID':parts[3]}
                    if floor is not None and int(floor) >= 0:
                        marker['seq']=int(floor)
                    self.send_response(200); self.send_header('Content-Type','text/event-stream')
                    self.send_header('Cache-Control','no-cache'); self.end_headers()
                    for row in rows + [marker]:
                        self.wfile.write(b'data: '+json.dumps(row).encode()+b'\n\n'); self.wfile.flush()
                    return
                if parts==['api','session']:
                    self.send_json({'data':[],'cursor':{'previous':None,'next':None}}); return
                if parts==['api','experimental','automation'] and os.path.isfile('wire-automation-list'):
                    with open('wire-automation-list') as listing:
                        self.send_json({'data':json.load(listing)}); return
                if len(parts)==3 and parts[:2]==['api','session']:
                    if parts[2]=='ses_home' and os.environ.get('FAKE_AGENT_PROMPT')=='hold-gui-refusal':
                        try: os.rename('wire-send-prep-arm','wire-send-prep-claimed')
                        except FileNotFoundError: pass
                        else:
                            record('send-prep-held')
                            while not os.path.exists('wire-send-prep-release'): time.sleep(.01)
                    if parts[2]==os.environ.get('FAKE_CONTEXT_FAIL_ID',''):
                        self.send_response(500); self.end_headers(); return
                    location=os.getcwd()
                    if mode=='wire' and os.path.isfile('wire-root-directory'):
                        with open('wire-root-directory') as redirected: location=redirected.read()
                    info={'id':parts[2],'location':{'directory':location}}
                    parents=json.loads(os.environ.get('FAKE_SESSION_PARENTS','{}'))
                    if parts[2] in parents: info['parentID']=parents[parts[2]]
                    self.send_json({'data':info}); return
                if len(parts)==4 and parts[:2]==['api','session'] and parts[3] in ('permission','form','inbox'):
                    if parts[3]=='form':
                        value=os.environ.get('FAKE_PENDING_FORM','')
                        if mode in ('wire','wire-gap','wire-foreign') or value: record('get:'+self.path)
                        self.send_json({'data':[json.loads(value)] if value else []}); return
                    if parts[3]=='permission':
                        value=os.environ.get('FAKE_PENDING_PERMISSION','')
                        if mode in ('wire','wire-gap','wire-foreign') or value: record('get:'+self.path)
                        self.send_json({'data':[json.loads(value)] if value else []}); return
                    self.send_json({'data':[]}); return
                if len(parts)==4 and parts[:2]==['api','session'] and parts[3]=='message':
                    if mode!='wire':
                        self.send_json({'version':os.environ.get('FAKE_VERSION','2.2.0')}); return
                    count=int(os.environ.get('FAKE_WIRE_TEXT_BYTES','0'))
                    text=('W'*count if count else 'Wire transcript sentinel')+'END'
                    self.send_json({'data':[
                        {'id':'msg_idle','type':'idle','time':{'created':4},'outcome':'succeeded'},
                        {'id':'msg_a','type':'assistant','time':{'created':2,'completed':3},
                         'agent':'build','model':{'id':'model','providerID':'provider'},
                         'content':[
                             {'type':'text','text':text},
                             {'type':'tool','id':'tool_1','name':'read','time':{'created':2},
                              'state':{'status':'completed','input':{'path':'a'},
                                       'content':[{'type':'text','text':'one'}]}}
                         ]},
                        {'id':'msg_u','type':'user','time':{'created':1},'text':'question'}
                    ],'cursor':{'previous':None,'next':None}})
                    return
                if len(parts)==5 and parts[:2]==['api','session'] and parts[3]=='message':
                    if mode!='wire':
                        self.send_json({'version':os.environ.get('FAKE_VERSION','2.2.0')}); return
                    self.send_json({'data':{
                        'id':parts[4],'type':'assistant','time':{'created':2,'completed':3},
                        'agent':'build','model':{'id':'model','providerID':'provider'},
                        'content':[
                            {'type':'text','text':'detail text'},
                            {'type':'tool','id':'tool_1','name':'read','time':{'created':2},
                             'state':{'status':'completed','input':{'path':'a'},
                                      'content':[{'type':'text','text':'one'}]}}
                        ]}})
                    return
                if parts==['api','agent'] and mode=='gated-options':
                    # Startup stays suspended in the presentation-only HOME option read
                    # until the lost provisional lease drains the shared service.
                    record('options-gated')
                    gate=os.environ.get('FAKE_OPTIONS_GATE','')
                    while gate and not os.path.exists(gate): time.sleep(.01)
                    self.send_json({'data':[]}); return
                if parts==['api','agent'] and mode=='slow-options':
                    record('agent-get')
                    time.sleep(.6)
                    self.send_json({'data':[]}); return
                if parts in (['api','agent'],['api','model'],['api','command'],['api','form'],['api','fs','find']):
                    self.send_json({'data':[]}); return
                self.send_json({'version':os.environ.get('FAKE_VERSION','2.2.0')})
            def do_PUT(self):
                length=int(self.headers.get('Content-Length','0'))
                if length: self.rfile.read(length)
                self.send_json({'data':{}})
            def do_POST(self):
                length=int(self.headers.get('Content-Length','0'))
                request_body=self.rfile.read(length) if length else b''
                path=self.path.split('?')[0]
                parts=[p for p in path.split('/') if p]
                record('interrupt:'+self.path)
                if len(parts)>=4 and parts[:2]==['api','session'] and parts[3]=='synthetic':
                    record('peer-body:'+path+':'+request_body.decode('utf-8','replace'))
                if len(parts)>=6 and parts[:2]==['api','session'] and parts[3] in ('form','permission'):
                    record('reply-body:'+path+':'+request_body.decode('utf-8','replace'))
                diagnose('POST:entry')
                if mode=='hold-interrupt':
                    diagnose('POST:hold')
                    while not os.path.exists(os.environ['FAKE_INTERRUPT_RELEASE']): time.sleep(.01)
                    diagnose('POST:hold-released')
                gate=os.environ.get('FAKE_INTERRUPT_GATE','')
                if gate and self.path.split('?')[0].endswith('/interrupt'):
                    record('interrupt-held:'+self.path)
                    while not os.path.exists(gate): time.sleep(.01)
                if len(parts)==6 and parts[:2]==['api','session'] and parts[3]=='form' and parts[5]=='reply':
                    status=os.environ.get('FAKE_FORM_REPLY_STATUS','204')
                    if status=='drop':
                        self.close_connection=True
                        return
                    self.send_response(int(status)); self.send_header('Content-Length','0'); self.end_headers(); return
                if len(parts)==6 and parts[:2]==['api','session'] and parts[3]=='permission' and parts[5]=='reply':
                    status=os.environ.get('FAKE_PERMISSION_REPLY_STATUS','204')
                    if status=='drop':
                        self.close_connection=True
                        return
                    self.send_response(int(status)); self.send_header('Content-Length','0'); self.end_headers(); return
                if mode=='wire' and self.path.split('?')[0]=='/api/session':
                    self.send_json({'data':{'id':'ses_home','location':{'directory':os.getcwd()}}}); return
                agent_prompt=os.environ.get('FAKE_AGENT_PROMPT')
                if agent_prompt and self.path.split('?')[0]=='/api/session/ses_home/prompt':
                    payload=json.loads(request_body)
                    record('agent-prompt:correct' if payload.get('text')=='First fixture task' else 'agent-prompt:wrong')
                    if agent_prompt=='hold-gui-refusal' and payload.get('text')=='GUI user message':
                        record('gui-prompt-held')
                        while not os.path.exists('wire-gui-prompt-release'): time.sleep(.01)
                        self.send_response(500); self.end_headers(); return
                    if agent_prompt=='fail':
                        self.send_response(500); self.end_headers(); return
                if mode=='slow-interrupt-failure':
                    time.sleep(.3); self.send_response(500); self.end_headers(); diagnose('POST:response:500'); return
                body=b'{"interrupted":true}'
                self.send_response(200); self.send_header('Content-Length',str(len(body))); self.end_headers(); self.wfile.write(body); diagnose('POST:response:200')
        # `HTTPServer.server_bind` resolves the bind address with a reverse-DNS
        # `getfqdn` lookup. Nothing here uses `server_name`, and that lookup can
        # stall for seconds under full-suite load, charging fixture start-up to
        # the product's startup budget. Bind the loopback port directly.
        class OpenCodeServiceServer(ThreadingHTTPServer):
            def server_bind(self):
                socketserver.TCPServer.server_bind(self)
                host, port = self.server_address[:2]
                self.server_name = host
                self.server_port = port
        server=OpenCodeServiceServer(('127.0.0.1',0),Handler)
        diagnose('server:listening')
        threading.Thread(target=server.serve_forever,daemon=True).start()
        diagnose('server:serving')
        if mode=='slow': time.sleep(.4)
        # Ordering tests hold the caller here: the child is serving, but cannot
        # publish readiness until the test has suspended the caller. Fixture
        # start-up is therefore outside the measured readiness-to-health window.
        ready_gate=os.environ.get('FAKE_READY_GATE','')
        if ready_gate:
            diagnose('ready:gated')
            while not os.path.exists(ready_gate): time.sleep(.01)
            diagnose('ready:released')
        url='http://127.0.0.1:'+str(server.server_port)
        print('{}' if mode=='bad-ready' else json.dumps({'url':'http://0.0.0.0:1' if mode=='nonloopback' else url}),flush=True)
        diagnose('ready:published')
        if mode=='flood':
            for i in range(128):
                os.write(1,b'x'*4096); os.write(2,b'y'*4096)
        if mode=='ignore-eof': signal.signal(signal.SIGTERM,signal.SIG_IGN)
        diagnose('stdin:read')
        sys.stdin.buffer.read(); record('eof'); diagnose('stdin:eof')
        if mode=='ignore-eof':
            diagnose('ignore-eof:sleep')
            time.sleep(60)
        """#
        try Data(source.utf8).write(to: executable)
        try Data(python.utf8).write(to: program)
        try FileManager.default.setAttributes([.posixPermissions:0o700], ofItemAtPath: executable.path)
    }
    func releaseSSE() {
        if let sseGate { try? Data().write(to: sseGate) }
    }
    /// Releases the held active turn so its completion can be published.
    func releaseTurn() {
        if let turnGate { try? Data().write(to: turnGate) }
    }
    func releaseInterrupt() {
        // Best-effort gate release also runs on failed assertions before Host cleanup.
        if let path = environment["FAKE_INTERRUPT_GATE"] { try? Data().write(to: URL(fileURLWithPath: path)) }
    }
    /// Releases the startup gate used by ordering tests. Best-effort so a failed
    /// assertion still lets the owned child reach its own bounded cleanup.
    func releaseStartupGate() {
        if let path = environment["FAKE_READY_GATE"] { try? Data().write(to: URL(fileURLWithPath: path)) }
    }
    /// Failure-only retention. A test that cannot join its controlled child or
    /// TUI must keep the actual fixture, process observations, caller tasks and
    /// ending producers together rather than turning a root path into cleanup
    /// evidence. This is failure evidence, never a success-path substitute.
    func retainForUnresolvedOwnership(
        children: [OpenCodeServiceChildObservation] = [],
        tasks: [Task<Void, Never>] = [],
        endingTasks: [Task<Void, Error>] = []
    ) {
        retentionLock.lock()
        rootRetainedForUnresolvedOwnership = true
        retentionLock.unlock()
        Self.unresolvedRetention.retain(.init(fixture: self, children: children,
                                              tasks: tasks, endingTasks: endingTasks))
    }
    deinit {
        let retained = retentionLock.withLock { rootRetainedForUnresolvedOwnership }
        if !retained { try? FileManager.default.removeItem(at: root) }
        if let ownershipFD { Darwin.close(ownershipFD) }
    }
    func events() throws -> [String] {
        try lines(in: "events")
    }
    /// Best-effort, test-owned stage milestones from the separate diagnostic
    /// channel. They are not the exact event channel and are never required for
    /// a test to pass: an absent or unreadable file is reported as absent.
    func observedStages() -> [String] {
        let path = root.appendingPathComponent("stages")
        guard FileManager.default.fileExists(atPath: path.path) else { return ["fixture-stage-channel=absent"] }
        do {
            return try lines(in: "stages")
        } catch {
            return ["fixture-stage-channel=unreadable"]
        }
    }
    /// Failure-only structural facts. Never include argv, paths, configuration or payload events.
    func failureContext(stage: String, error: any Error) -> String {
        let events: [String]
        do { events = try self.events() }
        catch let readError { return "stage=\(stage) errorType=\(type(of: error)) fixtureEvents=unreadable readErrorType=\(type(of: readError))" }
        let pids = events.compactMap { line -> Int32? in
            guard line.hasPrefix("pid:") else { return nil }
            return Int32(line.dropFirst(4))
        }
        let serviceError = (error as? OpenCodeServiceError)?.rawValue ?? "other"
        let code = (error as? POSIXError)?.code.rawValue
        return "stage=\(stage) errorType=\(type(of: error)) serviceError=\(serviceError) errno=\(code.map(String.init) ?? "none") starts=\(events.filter { $0 == "start" }.count) eofs=\(events.filter { $0 == "eof" }.count) pids=\(pids) fixtureStages=\(observedStages().suffix(12).joined(separator: ";"))"
    }
    private func lines(in name: String) throws -> [String] {
        let path = root.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: path.path) else { return [] }
        return try String(contentsOf: path, encoding: .utf8).split(separator: "\n").map(String.init)
    }
    func snapshot() throws -> OpenCodeServiceSnapshot {
        let runtime = try OpenCodeVersionProbe.read(executable: executable, environment: environment, workingDirectory: root.path, until: .now + .seconds(2))
        return try .capture(runtime: runtime, environment: environment, workingDirectory: root.path, until: .now + .seconds(1),
                            systemDirectory: root.appendingPathComponent("system"), preferenceSources: [])
    }
    func close() async throws { try FileManager.default.removeItem(at: root) }
}
#endif
