// Embedded so the native hook and SwiftPM executable ship the identical plugin without resource lookup.
enum OpenCodeBridgeScript {
    // The upstream is local. Retired child deltas cannot start a new observation epoch;
    // fresh snapshots still discover activity after wall-clock rollback. Root outcomes
    // remain replay-protected by durable sequences and execution identities.
    // A late v2 plugin subscriber is replayed the shared stream's cached
    // server.connected frame without onActivity. That frame's ascending ID encodes
    // the authenticated server registration time, so the bridge seeds liveness from
    // that timestamp only for the supported native-tab versions (2.2-2.4) and only
    // inside the 45-second window; a stale cache or an older runtime still needs a
    // real byte before it claims transport health.
    // Pinned OpenCode Event.ID form: evt_ + 12 lowercase hex clock digits + 14
    // base62 characters. Truncated lookalikes never seed liveness; the exact test
    // stays inside the 65,536-byte generated-plugin budget.
    static let source = #"""
import net from "node:net";

export function createBridge(configuration) {
const options = { ...configuration }; const socketPath = options.socket ?? process.env.MUXHAVEN_STATUS_SOCKET; const terminalID = options.terminalID ?? process.env.MUXHAVEN_TERMINAL_ID; const enabled = !!socketPath&&!!terminalID&&!!options.bridgeID; const validID = id => typeof id==="string"&&id.length > 0&&Buffer.byteLength(id) <= 256&&!/[\x00-\x1f\x7f-\x9f]/.test(id); let sequence = 0, selectionGeneration = 0, pending, sending = false; let installed = false, observedReport, counterState, writeCounters;
function nextCounter(key, local) {
if (!counterState) return local + 1;
writeCounters(draft => { draft[key] = Math.max(draft[key], local) + 1; });
const next = counterState[key];
if (!Number.isSafeInteger(next)) throw new Error("bridge counter bound");
return next;
}

async function transmit(report) {
if (report.selectionGeneration!==selectionGeneration||counterState&&report.selectionGeneration!==counterState.selection) return false; const reportSequence = sequence = nextCounter("sequence", sequence); const body = Buffer.from(JSON.stringify({ revision: 1, bridgeID: options.bridgeID, sequence: reportSequence, ...report })); if (body.length > 45000) return false; const wire = JSON.stringify({ terminalID: { rawValue: terminalID }, source: "openCodePlugin", payload: body.toString("base64") }); if (Buffer.byteLength(wire) > 65536) return false; const success = await new Promise(resolve => {
let finished = false; const client = net.createConnection(socketPath); const timer = setTimeout(() => finish(false), 200); timer.unref?.(); function finish(ok) {
if (finished) return; finished = true; clearTimeout(timer); client.destroy(); resolve(ok);  }
client.on("connect", () => {
if (report.selectionGeneration!==selectionGeneration) { finish(false); return; }
client.end(wire);  }); client.on("error", () => finish(false)); client.on("close", failed => finish(!failed));  }); if (success) observedReport?.(report, reportSequence); return success;
}

function send(report) {
pending = report; if (sending) return; sending = true; void (async () => {
while (pending) { const value = pending; pending = undefined; await transmit(value); }
})().finally(() => { sending = false; });
}

function start(api, version) {
if (!enabled||installed) return () => {}; installed = true; let disposed = false, context, lastEmission = 0, lastFingerprint = "", eventCounter = 0; const unsubscribers = []; const pollMS = options.pollMilliseconds ?? 100; const heartbeatMS = options.heartbeatMilliseconds ?? 5000; const route = () => {
const value = version==="v1" ? api.route.current : api.ui.router.current(); const id = version==="v1" ? (value?.name==="session" ? value.params?.sessionID : undefined)
: (value?.type==="session" ? value.sessionID : undefined); return validID(id) ? id : undefined;  }; const cached = id => version==="v1" ? api.state.session.get(id) : api.data.session.get(id); const current = ctx => !disposed&&context===ctx&&route()===ctx.route; const empty = (ctx, extra = {}) => ({ sdk: version, selectionGeneration: ctx?.generation ?? selectionGeneration,
activity: "idle", complete: false, sessions: [], requests: [], activeSessionIDs: [], ...extra });

function parent(ctx, id) { return ctx.sessions.get(id) ?? cached(id); }
function rootOf(ctx, id) {
const visited = new Set(); while (validID(id)&&visited.size < 128&&!visited.has(id)&&!ctx.deleted.has(id)) {
visited.add(id); const info = parent(ctx, id); if (!info||info.id!==id) return; if (!info.parentID) return id; id = info.parentID;  }
}

async function read(ctx, operation) {
let timer; try {
const result = await Promise.race([operation({ signal: ctx.controller.signal, throwOnError: true }),
new Promise((_, reject) => { timer = setTimeout(() => reject(new Error("snapshot timeout")), 2000); timer.unref?.(); })]); if (!current(ctx)||result?.data===undefined) throw new Error("snapshot unavailable"); return result.data;  } finally { clearTimeout(timer); }
}

async function ancestry(ctx, id) {
const visited = new Set(); while (validID(id)&&visited.size < 128&&!visited.has(id)&&!ctx.deleted.has(id)) {
visited.add(id); let info = parent(ctx, id); if (!info&&version==="v1") {
const requested = id; if (!ctx.lookups.has(id)) {
const lookup = read(ctx, args => api.client.session.get({ sessionID: requested }, args))
.finally(() => { if (ctx.lookups.get(requested)===lookup) ctx.lookups.delete(requested); }); ctx.lookups.set(id, lookup);  }
info = await ctx.lookups.get(id);  }
if (!current(ctx)||!info||info.id!==id||ctx.deleted.has(id)) throw new Error("unknown session identity"); if (ctx.sessions.size >= 128&&!ctx.sessions.has(id)) throw new Error("too many sessions"); ctx.sessions.set(id, { id, ...(info.parentID ? { parentID: info.parentID } : {}) }); if (!info.parentID) return id; id = info.parentID;  }
throw new Error("invalid session ancestry");  }

function snapshot(ctx) {
if (!ctx||!current(ctx)) return; if (!ctx.route) return empty(ctx, { complete: true }); const root = rootOf(ctx, ctx.route); if (!root) return empty(ctx); const owns = id => rootOf(ctx, id)===root; const requests = [...ctx.requests.values()].filter(r => owns(r.sessionID))
.map(r => ({ id: r.id, kind: r.kind, sessionID: r.sessionID })); const activeSessionIDs = [...ctx.statuses.keys()].filter(owns); const sessions = [...ctx.sessions.values()].filter(s => owns(s.id)); const activity = requests.length ? "waitingForInput" : activeSessionIDs.length ?
(ctx.statuses.get(root)==="retry" ? "retrying" : "working") : "idle"; const outcome = ctx.outcomes.get(root); const turnID = version==="v1" ? (ctx.prompts.get(root)?.id ? `prompt:${ctx.prompts.get(root).id}` : undefined) : ctx.turns.get(root); return { sdk: version, selectionGeneration: ctx.generation, selectedSessionID: ctx.route, rootSessionID: root,
activity, complete: ctx.complete&&!ctx.overflow&&(version!=="v1"||api.state.ready!==false),
sessions, requests, activeSessionIDs, ...(turnID ? { turnID } : {}), ...(outcome ? { outcome } : {}) };  }

function publish(force = false) {
const value = snapshot(context); if (!value) return; const fingerprint = JSON.stringify(value); if (!force&&fingerprint===lastFingerprint&&Date.now() - lastEmission < heartbeatMS) return; lastFingerprint = fingerprint; lastEmission = Date.now(); send(value);  }

function requestChange(ctx, kind, id, owner, present, raw = {}) {
if (!validID(id)||!validID(owner)) return; const key = `${kind}:${id}`; const value = { ...raw, id, kind, sessionID: owner }; ctx.changes.set(key, present ? value : null); if (present) ctx.requests.set(key, value); else ctx.requests.delete(key);  }

function markOverflow(ctx) {
if (!ctx.overflow) ctx.retryAt = Date.now() + 500; ctx.overflow = true; ctx.complete = false;  }

function pruneForeign(ctx) {
const root = rootOf(ctx, ctx.route); if (!root) return; const foreign = new Set([...ctx.sessions.keys()].filter(id => {
const owner = rootOf(ctx, id); return owner&&owner!==root;  })); for (const id of foreign) {
for (const map of [ctx.sessions, ctx.statuses, ctx.prompts, ctx.candidates, ctx.outcomes, ctx.turns]) map.delete(id); ctx.statusHydrated.delete(id); ctx.deleted.delete(id);  }
for (const [key, request] of ctx.requests) if (foreign.has(request.sessionID)) ctx.requests.delete(key); for (const [key, request] of ctx.changes) if (request&&foreign.has(request.sessionID)) ctx.changes.delete(key);  }

function enforceBounds(ctx) {
pruneForeign(ctx); for (const map of [ctx.sessions, ctx.statuses, ctx.requests, ctx.prompts, ctx.candidates, ctx.outcomes, ctx.turns]) {
if (map.size > 128) { map.clear(); markOverflow(ctx); }
}
if (ctx.deleted.size > 128||ctx.statusHydrated.size > 128) markOverflow(ctx); if (ctx.changes.size > 512) { ctx.changes.clear(); markOverflow(ctx); }
}

function outsideSelection(ctx, event) {
const data = event.properties; const id = data?.sessionID ?? data?.info?.sessionID ?? data?.info?.id ?? data?.part?.sessionID; const root = rootOf(ctx, ctx.route); if (!validID(id)||!root) return false; const info = data?.info?.id===id ? data.info : parent(ctx, id); const owner = info&&(info.parentID ? rootOf(ctx, info.parentID) : info.id); return !!owner&&owner!==root;  }

const terminalTool = part => part?.type==="tool"&&["completed", "error"].includes(part.state?.status); function applyV1(ctx, event) {
const data = event.properties; if (!data||typeof data!=="object"||outsideSelection(ctx, event)) return; if (event.type==="message.part.updated") {
const part = data.part; if (terminalTool(part)) for (const [key, request] of ctx.requests) {
if (request.sessionID===part.sessionID&&request.tool?.messageID===part.messageID&&request.tool?.callID===part.callID) {
ctx.requests.delete(key); ctx.changes.set(key, null);  }
}
return;  }
const id = data.sessionID ?? data.info?.sessionID ?? data.info?.id; if (!validID(id)||ctx.deleted.has(id)) return; switch (event.type) {
case "session.created": case "session.updated":
if (data.info?.id===id) ctx.sessions.set(id, { id, ...(data.info.parentID ? { parentID: data.info.parentID } : {}) }); break; case "session.deleted":
ctx.deleted.add(id); ctx.sessions.delete(id); ctx.statuses.delete(id); ctx.statusHydrated.delete(id); for (const [key, request] of ctx.requests) if (request.sessionID===id) { ctx.requests.delete(key); ctx.changes.set(key, null); }
if (id===ctx.route) { ctx.complete = false; ctx.outcomes.clear(); }
break; case "session.status": case "session.idle": {
const value = event.type==="session.idle" ? "idle" : data.status?.type; if (value==="busy"||value==="retry") {
ctx.statuses.set(id, value);  } else if (value==="idle") {
ctx.statuses.delete(id); const candidate = ctx.candidates.get(id); if (candidate) { ctx.outcomes.set(id, candidate); ctx.candidates.delete(id); }
} else {
ctx.candidates.delete(id); ctx.outcomes.delete(id); ctx.complete = false; ctx.retryAt = Date.now() + 500;  }
break;  }
case "message.updated": {
const info = data.info; if (info?.role==="user"&&!info.summary) {
if (!validID(info.id)||!Number.isFinite(info.time?.created)) {
ctx.candidates.delete(id); ctx.outcomes.delete(id); ctx.prompts.delete(id); ctx.complete = false; ctx.retryAt = Date.now() + 500; break;  }
const previous = ctx.prompts.get(id); if (!previous||(info.time?.created >= previous.created&&info.id!==previous.id)) {
ctx.prompts.set(id, { id: info.id, created: info.time?.created }); ctx.candidates.delete(id);  }
} else if (info?.role==="assistant") {
if (info.parentID!==ctx.prompts.get(id)?.id) break; ctx.candidates.delete(id); if (validID(info.id)&&Number.isFinite(info.time?.created)&&Number.isFinite(info.time?.completed)&&
info.time.completed >= info.time.created&&info.time.created >= ctx.prompts.get(id).created&&
info.finish==="stop"&&!info.error) {
ctx.candidates.set(id, { status: "completed", id: `message:${info.id}` });  }
}
break;  }
case "permission.asked": case "question.asked":
requestChange(ctx, event.type.split(".")[0], data.id, id, true, data); break; case "permission.replied": case "question.replied": case "question.rejected":
requestChange(ctx, event.type.split(".")[0], data.requestID, id, false); break; case "session.error":
ctx.candidates.delete(id); if (data.error?.name!=="ContextOverflowError") ctx.candidates.set(id, {
status: data.error?.name==="MessageAbortedError" ? "cancelled" : "failed", id: `error:${++eventCounter}` }); break;  }
}

async function hydrateV1(ctx) {
if (ctx.loading||!ctx.route||!current(ctx)) return; ctx.loading = true; try {
const [statuses, permissions, questions] = await Promise.all([
read(ctx, args => api.client.session.status(undefined, args)),
read(ctx, args => api.client.permission.list(undefined, args)),
read(ctx, args => api.client.question.list(undefined, args)),
]); if (!statuses||typeof statuses!=="object"||Array.isArray(statuses)||Object.keys(statuses).length > 128||
!Object.values(statuses).every(s => ["busy", "retry", "idle"].includes(s?.type))||
!Array.isArray(permissions)||!Array.isArray(questions)||permissions.length + questions.length > 128) throw new Error("incomplete snapshot"); const requests = new Map(); for (const [kind, values] of [["permission", permissions], ["question", questions]]) for (const value of values) {
if (!validID(value.id)||!validID(value.sessionID)) throw new Error("invalid request"); if (ctx.deleted.has(value.sessionID)) continue; if (value.tool) {
const message = await read(ctx, args => api.client.session.message({ sessionID: value.sessionID, messageID: value.tool.messageID }, args)); const part = message.parts?.find(p => p.type==="tool"&&p.callID===value.tool.callID); if (terminalTool(part)) continue;  }
requests.set(`${kind}:${value.id}`, { ...value, kind });  }
if (!current(ctx)) return; ctx.statuses = new Map(Object.entries(statuses).filter(([id, s]) => !ctx.deleted.has(id)&&s.type!=="idle").map(([id, s]) => [id, s.type])); ctx.requests = requests; for (const event of ctx.events) applyV1(ctx, event); await Promise.all([ctx.route, ...ctx.statuses.keys(), ...[...ctx.requests.values()].map(r => r.sessionID)].map(id => ancestry(ctx, id))); if (!current(ctx)) return; enforceBounds(ctx); if (ctx.overflow) throw new Error("scope overflow"); ctx.complete = true; ctx.events = []; ctx.changes.clear(); ctx.retryAt = Infinity;  } catch {
if (current(ctx)) { ctx.complete = false; ctx.retryAt = Date.now() + 500; }
} finally { ctx.loading = false; if (current(ctx)) publish(); }
}

function sync(reset = false) {
if (disposed) return; const id = route(); if (reset||!context||id!==context.route||(context.overflow&&Date.now() >= context.retryAt)) {
context?.controller.abort(); context = { route: id, generation: ++selectionGeneration, controller: new AbortController(), sessions: new Map(),
lookups: new Map(), statuses: new Map(), requests: new Map(), changes: new Map(), outcomes: new Map(), candidates: new Map(),
prompts: new Map(), turns: new Map(), statusHydrated: new Set(), deleted: new Set(), events: [], complete: !id, loading: false, retryAt: 0, overflow: false }; lastFingerprint = "";  }
const ctx = context; if (id&&version==="v1"&&!ctx.complete&&Date.now() >= ctx.retryAt) void hydrateV1(ctx); enforceBounds(ctx); publish();  }

function dispose() {
if (disposed) return; const value = snapshot(context) ?? empty(context); disposed = true; context?.controller.abort(); clearInterval(poll); for (const unsubscribe of unsubscribers) unsubscribe?.(); pending = undefined; send({ ...value, complete: false, disposed: true });  }

if (version==="v1") {
for (const type of ["session.created", "session.updated", "session.deleted", "session.status", "session.idle", "session.error",
"message.updated", "message.part.updated", "permission.asked", "permission.replied", "question.asked", "question.replied", "question.rejected"]) {
unsubscribers.push(api.event.on(type, event => {
sync(); const ctx = context; if (!ctx?.route||outsideSelection(ctx, event)) return; if (!ctx.complete||ctx.loading) {
if (ctx.events.length < 512) ctx.events.push(event); else markOverflow(ctx);  }
applyV1(ctx, event); enforceBounds(ctx); void Promise.all([ctx.route, ...ctx.statuses.keys(), ...[...ctx.requests.values()].map(r => r.sessionID)].map(id => ancestry(ctx, id)))
.then(() => { if (current(ctx)) { enforceBounds(ctx); publish(); } }).catch(() => { if (current(ctx)) { ctx.complete = false; ctx.retryAt = Date.now() + 500; publish(); } }); publish();  }));  }
for (const type of ["server.connected", "server.instance.disposed", "global.disposed"]) unsubscribers.push(api.event.on(type, () => sync(true))); api.lifecycle.onDispose(dispose);  }
const poll = setInterval(sync, pollMS); poll.unref?.(); sync(); return dispose;
}
function startControl(onMessage,providerVersion) {
const path = options.controlSocket ?? process.env.MUXHAVEN_OPENCODE_CONTROL_SOCKET; let socket, disposed = false, ready = false, bytes = Buffer.alloc(0), deadline, lastAttempt = -Infinity; const clock = () => performance.now(); function lost() {
const wasReady = ready; ready = false; clearTimeout(deadline); deadline = undefined; const previous = socket; socket = undefined; bytes = Buffer.alloc(0); previous?.destroy(); if (wasReady&&!disposed) onMessage({ type: "lost" });  }
function send(message) {
if (!socket||socket.destroyed||(!ready&&message.type!=="hello")) return false; const body = Buffer.from(JSON.stringify({ revision: 1, ...message })); if (!body.length||body.length > 4096||socket.writableLength + body.length > 8192) { lost(); return false; }
const header = Buffer.alloc(4); header.writeUInt32BE(body.length); socket.write(Buffer.concat([header, body])); return true;  }
function arm() {
clearTimeout(deadline); deadline = setTimeout(lost, 250); deadline.unref?.();  }
function heartbeat() {
if (disposed||socket||!path||clock() - lastAttempt < (options.heartbeatMilliseconds ?? 5000)) return; lastAttempt = clock(); bytes = Buffer.alloc(0); arm(); const peer = net.createConnection(path); socket = peer; peer.on("error", () => { if (socket===peer) lost(); }); peer.on("close", () => { if (socket===peer) lost(); }); peer.on("connect", () => {
if (socket===peer) send({ type: "hello", body: { terminalID, bridgeID: options.bridgeID,
providerVersion, ownerPID: process.pid } });  }); peer.on("data", chunk => {
if (socket!==peer) return; if (bytes.length===0) arm(); if (bytes.length + chunk.length > 8192) { lost(); return; }
bytes = Buffer.concat([bytes, chunk]); try {
while (bytes.length >= 4) {
const size = bytes.readUInt32BE(0); if (!size||size > 4096) throw new Error("control frame bound"); if (bytes.length < size + 4) break; const message = JSON.parse(bytes.subarray(4, size + 4).toString()); bytes = bytes.subarray(size + 4); if (message.revision!==1||!message.body||typeof message.body!=="object"||
!["welcome", "command", "cancel", "presentation"].includes(message.type)) throw new Error("control schema"); if (!ready) {
const b = message.body; if (message.type!=="welcome"||b.bridgeID?.toLowerCase()!==options.bridgeID.toLowerCase()||
b.reportRevision!==3||b.openCodeTabAttentionRevision!==1||b.openCodeNativeTabsRevision!==1) throw new Error("control launch"); ready = true;  } else if (message.type==="welcome") throw new Error("duplicate welcome"); onMessage(message);  }
if (ready&&bytes.length===0) { clearTimeout(deadline); deadline = undefined; }
} catch { lost(); }
});  }
heartbeat(); return { available: () => ready, send, heartbeat, dispose: () => { disposed = true; lost(); } };
}
function startV2(api) {
const nativeTabs=typeof api.app?.version==="string"&&/^2\.[234]\.\d+$/.test(api.app.version);
if (!enabled||installed) return () => {}; installed = true; if (Number(options.ownerPID ?? process.env.MUXHAVEN_OPENCODE_TUI_PID)!==process.pid) return () => {}; if (nativeTabs&&typeof api.storage?.memory==="function") {
[counterState, writeCounters] = api.storage.memory(`native-tabs:${options.bridgeID}`, { initial: { sequence: 0, selection: 0, layout: 0, scope: 0 } });
if (!counterState||typeof writeCounters!=="function"||!["sequence", "selection", "layout", "scope"].every(key => Number.isSafeInteger(counterState[key])&&counterState[key] >= 0)) throw new Error("bridge counters unavailable");
sequence = counterState.sequence; selectionGeneration = counterState.selection;
}
const requestKey = (...parts) => JSON.stringify(parts);
let retiredChildThrough = -Infinity;
const now = options.now ?? (() => performance.now()); const isSessionID = id => validID(id)&&id.startsWith("ses"); const validParent = value => value===undefined||value===null||isSessionID(value); const session = api?.data?.session; const supported = (api?.app?.version==="2.1.4"||nativeTabs)&&
Number(options.ownerPID ?? process.env.MUXHAVEN_OPENCODE_TUI_PID)===process.pid&&
typeof api?.ui?.router?.current==="function"&&typeof api?.client?.event?.subscribe==="function"&&
typeof session?.get==="function"&&
["get", "active"].every(key => typeof api?.client?.session?.[key]==="function")&&
typeof api?.client?.form?.list==="function"&&typeof api?.client?.permission?.request?.list==="function"; const lifetime = new AbortController(); const cursors = new Map(), executions = new Set(), replayRoots = new Set(); let disposed = false, context, activityAt, connected = false, exhausted = false, backoff = 500; let lastFingerprint = "", lastEmission = -Infinity; const pollMS = options.pollMilliseconds ?? 100, heartbeatMS = options.heartbeatMilliseconds ?? 5000; const control = supported&&nativeTabs ? startControl(message => {
if (disposed) return; if (message.type==="command") handleTabCommand(message.body); else if (message.type==="cancel") cancelTabCommand(message.body.commandID, message.body.sequence); else if (message.type==="presentation") void nativeStrip?.apply(message.body); else if (["welcome", "lost"].includes(message.type)) {
if (message.type==="lost") { tabCommand = undefined; void nativeStrip?.restore(); }
publish(true);  }
}, api.app.version) : undefined; const healthy = () => connected&&activityAt!==undefined&&now() - activityAt < 45000; function route() {
try {
const value = api.ui.router.current(); if (value?.type==="home") return { id: undefined, valid: true }; return { id: value?.type==="session"&&isSessionID(value.sessionID)&&value.sessionID!=="dummy" ? value.sessionID : undefined,
valid: value?.type==="session"&&isSessionID(value.sessionID)&&value.sessionID!=="dummy" };  } catch { return { valid: false }; }
}
const current = ctx => !disposed&&context===ctx&&route().id===ctx.route; function rootOf(graph, id) {
const seen = new Set(); while (isSessionID(id)&&seen.size < 128&&!seen.has(id)) {
seen.add(id); const info = graph.get(id); if (!info||info.id!==id) return; if (!info.parentID) return id; id = info.parentID;  }
}
let nativeGeneration = counterState?.layout ?? 0, nativeSignature = "", nativeSnapshot, scopeGeneration = counterState?.scope ?? 0, tabScope; const scopeCursors = new Map(), requestEvents = new Set(); let requestCreatedAt = -Infinity; const segmenter = new Intl.Segmenter(undefined, { granularity: "grapheme" }); const title = value => {
let output = "", count = 0; for (const { segment } of segmenter.segment((value ?? "").replace(/[\x00-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]/g, ""))) {
count += Buffer.byteLength(segment); if (count > 256) break; output += segment;  }
return output;  }; function reachable(id) {
try { return !!api.keymap?.commands?.().some(c => c.id===id&&(typeof c.enabled==="function" ? c.enabled()===true : c.enabled!==false)); }
catch { return false; }
}
function readNativeTabs() {
let value = { enabled: false, route: { type: "other" }, tabs: [], canCreate: false, canReopen: false, complete: false }; try {
const current = api.ui.router.current(); value.route = current?.type==="home" ? { type: "home" } : current?.type==="session"&&isSessionID(current.sessionID) ?
{ type: "session", sessionID: current.sessionID } : { type: "other" }; if (!nativeTabs||!counterState||typeof api.ui.tabs?.enabled!=="function"||typeof api.ui.tabs?.list!=="function") throw new Error("native API unavailable"); const enabled = api.ui.tabs.enabled(), list = enabled ? api.ui.tabs.list() : []; if (typeof enabled!=="boolean"||!Array.isArray(list)||list.length > 128) throw new Error("native list bound"); const ids = new Set(); const tabs = list.map(t => {
if (!isSessionID(t.sessionID)||ids.has(t.sessionID)||(t.title!==undefined&&typeof t.title!=="string")||
![t.active, t.busy, t.attention].every(v => typeof v==="boolean")||
(t.unread!==undefined&&!["activity", "error"].includes(t.unread))) throw new Error("unknown native tab"); ids.add(t.sessionID); return { sessionID: t.sessionID, title: title(t.title), active: t.active, busy: t.busy, attention: t.attention,
...(t.unread ? { unread: t.unread } : {}) };  }); value = { ...value, enabled, tabs, canCreate: reachable("session.new"), canReopen: reachable("session.tab.reopen"), complete: true };  } catch { /* Keep the original renderer whenever this bounded public observation is unknown. */ }
const signature = JSON.stringify([value.enabled, value.route, value.tabs.map(t => t.sessionID), value.canCreate, value.canReopen]); if (signature!==nativeSignature) { nativeSignature = signature; nativeGeneration = nextCounter("layout", nativeGeneration); }
nativeSnapshot = { layoutGeneration: nativeGeneration, ...value }; return nativeSnapshot;  }
function scopeCurrent(scope) { return !disposed&&tabScope===scope&&!scope.controller.signal.aborted; }
// Only live candidates and their proving ancestry enter the wire graph; active alone cannot establish attention.
async function readLiveScope(anchors,signal,extraOwners=[],observeAnchors=()=>{}){
const identities=new Map(),graph=new Map(),roots=new Set(),locations=new Set();
async function lookup(id){
if(!isSessionID(id))throw new Error("invalid live identity");
if(identities.has(id))return identities.get(id);
if(identities.size>=512)throw new Error("live identity lookup bound");
const info=await api.client.session.get({sessionID:id},{signal});
if(signal.aborted||!info||info.id!==id||!validParent(info.parentID))throw new Error("unknown live ancestry");
identities.set(id,info);return info;
}
async function ancestry(id){
const path=[],seen=new Set();
while(isSessionID(id)&&!seen.has(id)&&seen.size<128){
seen.add(id);const info=await lookup(id);path.push(info);
if(!info.parentID)return{root:id,path,info};
id=info.parentID;
}
throw new Error("invalid live ancestry");
}
function admit(path){
for(const info of path){
if(!graph.has(info.id)&&graph.size>=128)throw new Error("live scope bound");
graph.set(info.id,{id:info.id,...(info.parentID?{parentID:info.parentID}:{})});
}
}
for(const id of anchors){
const proof=await ancestry(id);
if(typeof proof.info.location?.directory!=="string")throw new Error("unknown live location");
roots.add(proof.root);locations.add(proof.info.location.directory);admit(proof.path);
}
observeAnchors(graph);
const active=await api.client.session.active({signal});
if(!active||typeof active!=="object"||Array.isArray(active)||Object.keys(active).length>128||
!Object.entries(active).every(([id,value])=>isSessionID(id)&&value?.type==="running"))throw new Error("invalid active snapshot");
const pending=[];
for(const directory of locations){
const[permission,forms]=await Promise.all([
api.client.permission.request.list({location:{directory}},{signal}),
api.client.form.list({location:{directory}},{signal}),
]);
for(const[kind,response]of[["permission",permission],["form",forms]]){
if(!Array.isArray(response?.data)||response.data.length>128)throw new Error("invalid live requests");
for(const item of response.data){
if(!validID(item?.id)||!isSessionID(item.sessionID))throw new Error("invalid live request");
pending.push({id:item.id,kind,sessionID:item.sessionID});
}
}
}
const statuses=new Map(),requests=new Map();
const candidates=new Set([...Object.keys(active),...pending.map(r=>r.sessionID),...extraOwners]);
if(candidates.size>512)throw new Error("live candidate bound");
for(const id of candidates){
const proof=await ancestry(id);
if(!roots.has(proof.root))continue;
admit(proof.path);
if(active[id])statuses.set(id,"busy");
}
for(const request of pending){
const root=rootOf(graph,request.sessionID);
if(!roots.has(root))continue;
requests.set(requestKey(request.kind,request.sessionID,request.id),request);
if(requests.size>128)throw new Error("live request bound");
}
return{graph,statuses,requests,roots,checked:new Set(identities.keys())};
}
function retireChildCursors(graph){
for(const id of cursors.keys())if(!replayRoots.has(id)&&!graph.has(id)&&!context?.statusChanges.has(id)){
retiredChildThrough=Math.max(retiredChildThrough,Date.now());
cursors.delete(id);
}
for(const id of scopeCursors.keys())if(!graph.has(id))scopeCursors.delete(id);
}
function scopeGap() { if (tabScope) { tabScope.epoch = (tabScope.epoch ?? 0) + 1; tabScope.changes.clear(); tabScope.ready = false; tabScope.retryAt = now() + 500; } }
function scopeBound(scope) {
if (scope.graph.size > 128||scope.requests.size > 128||
new Set([...scope.changes.keys(), ...(context?.changes.keys() ?? [])]).size > 512) {
scope.overflow = true; scope.ready = false; scope.retryAt = now() + 500;  }
}
async function hydrateScope(scope){
if(!scopeCurrent(scope)||scope.loading||!healthy())return;
scope.loading=true;scope.overflow=false;
const epoch=scope.epoch,signal=AbortSignal.any([scope.controller.signal,AbortSignal.timeout(2000)]);
try{
const owners=[...scope.changes.values()].filter(c=>c.present).map(c=>c.sessionID);
const result=await bounded(scope,()=>readLiveScope(scope.roots,signal,owners));
if(!scopeCurrent(scope)||!healthy()||scope.epoch!==epoch)return;
scope.graph=result.graph;
scope.requests=new Map([...result.requests].map(([key,r])=>[key,{...r,rootSessionID:rootOf(result.graph,r.sessionID)}]));
for(const[key,change]of scope.changes){
const root=rootOf(scope.graph,change.sessionID);
if(!scope.roots.includes(root)){
if(result.checked.has(change.sessionID)||!change.present)scope.changes.delete(key);
continue;
}
if(change.present)scope.requests.set(key,{id:change.id,kind:change.kind,sessionID:change.sessionID,rootSessionID:root});
else scope.requests.delete(key);
if(change.present===result.requests.has(key))scope.changes.delete(key);
}
scope.ready=true;scope.retryAt=Infinity;scope.refreshAt=now()+heartbeatMS;
for(const id of scopeCursors.keys())if(!scope.graph.has(id))scopeCursors.delete(id);
scopeBound(scope);
}catch{
if(scopeCurrent(scope)&&scope.epoch===epoch){scope.ready=false;scope.retryAt=now()+500;}
}finally{scope.loading=false;if(scopeCurrent(scope))publish();}
}
function syncTabScope(tabs) {
const selectedRoot = context&&rootOf(context.sessions, context.route); const roots = [...new Set([...tabs.tabs.map(t => t.sessionID), ...(selectedRoot ? [selectedRoot] : [])])]; const key = JSON.stringify(roots.slice().sort()); if (!tabScope||key!==tabScope.key) {
tabScope?.controller.abort(); tabScope = { key, roots, generation: (scopeGeneration = nextCounter("scope", scopeGeneration)), controller: new AbortController(),
graph: new Map(), requests: new Map(), changes: new Map(), ready: false, loading: false, retryAt: 0, overflow: false };  }
if (!healthy()||!tabs.complete) { scopeGap(); return; }
if (!tabScope.loading&&((!tabScope.ready&&now() >= tabScope.retryAt)||(tabScope.ready&&now() >= tabScope.refreshAt))) void hydrateScope(tabScope);  }
function receiveScope(event) {
const scope = tabScope, data = event?.data, owner = data?.sessionID ?? data?.form?.sessionID; const requestTypes = ["permission.asked", "permission.replied", "form.created", "form.replied", "form.cancelled"]; if (scope?.overflow&&requestTypes.includes(event?.type)) return false; if (!scope||scope.overflow||!healthy()||!isSessionID(owner)) return; if (!requestTypes.includes(event.type)&&!["session.created", "session.deleted"].includes(event.type)) return; if (!validID(event.id)||!event.id.startsWith("evt_")||!Number.isFinite(event.created)) { scopeGap(); return; }
if (requestTypes.includes(event.type)) {
if (requestEvents.has(event.id)) return false; if (event.created < requestCreatedAt) { scopeGap(); return false; }
requestCreatedAt = Math.max(requestCreatedAt, event.created); requestEvents.add(event.id); if (requestEvents.size > 512) requestEvents.delete(requestEvents.values().next().value);  }
if (event.durable!==undefined) {
const d = event.durable; if (d?.aggregateID!==owner||!Number.isSafeInteger(d.seq)||d.seq < 0||!Number.isSafeInteger(d.version)||d.version < 1) { scopeGap(); return; }
if (scopeCursors.has(owner)&&d.seq <= scopeCursors.get(owner)) return; if (!scopeCursors.has(owner)&&scopeCursors.size >= 128) { scopeGap(); scope.overflow = true; return; }
scopeCursors.set(owner, d.seq);  }
if (["session.created", "session.deleted"].includes(event.type)) {
if (event.type === "session.deleted") {
  for (const [key, change] of scope.changes) if (change.sessionID === owner) scope.changes.delete(key);
  for (const [key, request] of scope.requests) if (request.sessionID === owner) scope.requests.delete(key);
  scope.graph.delete(owner); scope.epoch = (scope.epoch ?? 0) + 1;
  scope.ready = false; scope.retryAt = 0; return;
}
const info = event.type==="session.created" ? { id: owner, ...(data.parentID ? { parentID: data.parentID } : {}) } : scope.graph.get(owner); const graph = new Map(scope.graph); if (info) graph.set(owner, info); if (scope.roots.includes(rootOf(graph, owner))) { scope.ready = false; scope.retryAt = 0; }
return;  }
if (!requestTypes.includes(event.type)) return; const id = event.type.startsWith("permission") ? (event.type==="permission.asked" ? data.id : data.requestID) :
event.type==="form.created" ? data.form?.id : data.id; if (!validID(id)) { scopeGap(); return; }
if (!scope.graph.has(owner) && !session.get(owner)) {
  scope.epoch = (scope.epoch ?? 0) + 1; scope.ready = false; scope.retryAt = 0; return;
}
const kind = event.type.startsWith("permission") ? "permission" : "form", key = requestKey(kind, owner, id); const change = { id, kind, sessionID: owner, present: ["permission.asked", "form.created"].includes(event.type) }; const root = rootOf(scope.graph, owner);
if (!scope.roots.includes(root)) {
  // Invalidate reads begun before this owner's discovery; retain the delta for fresh exact ancestry.
  scope.epoch = (scope.epoch ?? 0) + 1; scope.ready = false; scope.retryAt = 0;
}
if (!scope.changes.has(key)&&scope.changes.size >= 512||
change.present&&!scope.requests.has(key)&&scope.requests.size >= 128) {
scope.overflow = true; scope.ready = false; publish(); return false;  }
if (scope.graph.size > 128) { scope.overflow = true; scope.ready = false; publish(); return false; }
scope.changes.set(key, change); const verifiedRoot = rootOf(scope.graph, owner); if (scope.roots.includes(verifiedRoot)) {
if (change.present) scope.requests.set(key, { id, kind, sessionID: owner, rootSessionID: verifiedRoot }); else scope.requests.delete(key);  }
scopeBound(scope); publish();  }
function projectTabs(value) {
if (!control?.available()) return value; const tabs = readNativeTabs(); nativeStrip?.revalidate(); tabs.layoutGeneration = nativeGeneration; syncTabScope(tabs); if (tabs.route.type==="session"&&!value.selectedSessionID) return { ...value, complete: false }; const scope = tabScope; let projected = { ...value, revision: 3, nativeTabs: { ...tabs, complete: tabs.complete&&!!scope?.ready&&healthy() },
tabAttention: { scopeGeneration: scope?.generation ?? scopeGeneration, rootSessionIDs: scope?.roots ?? [],
sessions: scope ? [...scope.graph.values()] : [], requests: scope ? [...scope.requests.values()] : [],
complete: !!scope?.ready&&!scope.overflow&&healthy()&&tabs.complete } }; const ids = new Set([...value.sessions.map(s => s.id), ...projected.tabAttention.sessions.map(s => s.id)]); if (ids.size > 128||Buffer.byteLength(JSON.stringify({ bridgeID: options.bridgeID, sequence: sequence + 1, ...projected })) > 45000) {
projected.nativeTabs = { ...tabs, tabs: [], complete: false }; projected.tabAttention = { scopeGeneration: scope.generation, rootSessionIDs: value.rootSessionID ? [value.rootSessionID] : [], sessions: [], requests: [], complete: false };  }
return projected;  }

let tabCommand, lastCommand, commandSequence = 0; const sameUUID = (a, b) => typeof a==="string"&&typeof b==="string"&&a.toLowerCase()===b.toLowerCase(); function tabReceipt(command, disposition, observedReportSequence) {
const body = { commandID: command.id, bridgeID: options.bridgeID, sequence: command.sequence, disposition,
...(observedReportSequence===undefined ? {} : { observedReportSequence }) }; if (lastCommand?.command===command) lastCommand.receipt = body; control?.send({ type: "receipt", body });  }
function cancelTabCommand(id, seq) {
if (!tabCommand||!sameUUID(tabCommand.command.id, id)||tabCommand.command.sequence!==seq) return; const command = tabCommand.command; tabCommand = undefined; tabReceipt(command, "cancelled");  }
function handleTabCommand(command) {
if (!command||!/^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i.test(command.id)||
!Number.isSafeInteger(command.sequence)||command.sequence < 1||!sameUUID(command.bridgeID, options.bridgeID)) return; if (lastCommand&&sameUUID(lastCommand.command.id, command.id)&&command.sequence===lastCommand.command.sequence) {
if (lastCommand.receipt) control.send({ type: "receipt", body: lastCommand.receipt }); return;  }
if (command.sequence <= commandSequence) { tabReceipt(command, "staleTarget"); return; }
commandSequence = command.sequence; if (tabCommand) cancelTabCommand(tabCommand.command.id, tabCommand.command.sequence); lastCommand = { command }; const tabs = readNativeTabs(); syncTabScope(tabs); if (command.layoutGeneration!==tabs.layoutGeneration) { tabReceipt(command, "staleTarget"); return; }
if (!control?.available()||!healthy()||!tabs.complete||!tabScope?.ready||tabScope.overflow) { tabReceipt(command, "unavailable"); return; }
const operation = command.operation, ids = tabs.tabs.map(t => t.sessionID), beforeRoute = tabs.route; const member = id => isSessionID(id)&&ids.includes(id); const equal = (a, b) => JSON.stringify(a)===JSON.stringify(b); const stale = Symbol(), unavailable = Symbol(); let matches; try {
switch (operation?.type) {
case "select":
if (!tabs.enabled||!member(operation.sessionID)) throw stale; matches = next => next.route.type==="session"&&next.route.sessionID===operation.sessionID; if (api.ui.tabs.focus(operation.sessionID)!==true) throw unavailable; break; case "open":
if (!tabs.enabled||!isSessionID(operation.sessionID)||ids.includes(operation.sessionID)) throw unavailable; matches = next => equal(next.tabs.map(t => t.sessionID), ids.concat([operation.sessionID])); if (api.ui.tabs.open(operation.sessionID)!==true) throw unavailable; break; case "focusAttention": {
const nav = operation.navigation, key = nav?.key; const target = key&&tabScope.requests.get(requestKey(key.kind, key.sessionID, key.requestID)); if (!sameUUID(nav?.bridgeID, options.bridgeID)||!sameUUID(key?.bridgeID, options.bridgeID)||
nav.scopeGeneration!==tabScope.generation||!target) throw stale; const root = target.rootSessionID, owner = target.sessionID; if (tabs.enabled ? !member(root) : rootOf(context.sessions, context.route)!==root) throw stale; matches = next => next.route.type==="session"&&next.route.sessionID===owner; if (tabs.enabled&&api.ui.tabs.focus(root)!==true) throw unavailable; if (!tabs.enabled||owner!==root) api.ui.router.navigate({ type: "session", sessionID: owner }); break;  }
case "new":
if (!tabs.canCreate||!reachable("session.new")) throw unavailable; matches = next => next.route.type==="home"; api.keymap.dispatch("session.new"); break; case "close": {
if (!tabs.enabled||!member(operation.sessionID)) throw stale; const remaining = ids.filter(id => id!==operation.sessionID); const selected = tabs.tabs.find(t => t.active)?.sessionID; matches = next => equal(next.tabs.map(t => t.sessionID), remaining)&&
(selected!==operation.sessionID ? equal(next.route, beforeRoute) : remaining.length===0 ? next.route.type==="home" :
next.route.type==="session"&&remaining.includes(rootOf(tabScope.graph, next.route.sessionID))); if (api.ui.tabs.close(operation.sessionID)!==true) throw unavailable; break;  }
case "move": {
const id = operation.sessionID, anchor = operation.before; if (!tabs.enabled||!member(id)||(anchor != null&&(!member(anchor)||anchor===id))) throw stale; const order = ids.filter(value => value!==id), index = anchor == null ? order.length : order.indexOf(anchor); order.splice(index, 0, id); matches = next => equal(next.tabs.map(t => t.sessionID), order)&&equal(next.route, beforeRoute); if (api.ui.tabs.move(id, index)!==true) throw unavailable; break;  }
case "reopen":
if (!tabs.canReopen||!reachable("session.tab.reopen")) throw unavailable; matches = next => next.route.type==="session"&&next.tabs.some(t => t.active)&&
(!equal(next.tabs.map(t => t.sessionID), ids)||!equal(next.route, beforeRoute)); api.keymap.dispatch("session.tab.reopen"); break; default: throw unavailable;  }
tabCommand = { command, matches, afterSequence: sequence, until: now() + 2000 }; sync(); publish(true);  } catch (error) { tabReceipt(command, error===stale ? "staleTarget" : "unavailable"); }
}
observedReport = (report, seq) => {
const pending = tabCommand; if (!pending||seq <= pending.afterSequence||!control?.available()) return; if (now() >= pending.until) { tabCommand = undefined; return; }
if (report.complete&&report.nativeTabs?.complete&&pending.matches(report.nativeTabs)) {
tabCommand = undefined; tabReceipt(pending.command, "confirmed", seq);  }
};

function createNativeStripController(api) {
const R = api.renderer, wall = options.wallNow ?? Date.now; let owned, lease, lastSequence = 0, lastRequest, lastReceipt, epoch = 0, stopped = false; const waits = new Set(); const alive = n => n&&n.isDestroyed===false&&typeof n.isFreed==="function"&&!n.isFreed(); const C = n => n.getChildren(); const G = n => {
const box = n.getComputedLayout(); if (![box.left, box.top, box.width, box.height].every(Number.isFinite)) throw new Error("layout unknown"); return box;  }; function signature() {
try {
const result = [R.width, R.height], queue = [[R.root, 0]], seen = new Set(); while (queue.length&&seen.size < 32) {
const [node, depth] = queue.shift(); if (seen.has(node)) throw new Error("cyclic layout"); seen.add(node); const list = C(node); result.push(node, list.length, node.visible, node.isDestroyed, node.primaryAxis); if (depth < 5) for (const child of list.slice(0, 32 - seen.size)) queue.push([child, depth + 1]);  }
return result;  } catch { return []; }
}
const layoutChildren = n => C(n).filter(c => c.visible!==false||C(c).length||G(c).width||G(c).height);
let previousSignature = signature(); function chain(inner) {
const detail = inner?.parent, row = detail?.parent, app = row?.parent; if (![inner, detail, row, app].every(alive)||inner.primaryAxis!=="column"||detail.primaryAxis!=="column"||
row.primaryAxis!=="row"||app.primaryAxis!=="column"||app.parent!==R.root||
C(detail).length!==1||C(detail)[0]!==inner||layoutChildren(row).length!==1||layoutChildren(row)[0]!==detail) return 0;
const flow = layoutChildren(app).filter(n => n.getPositionType() !== 2), bar = flow[1], h = flow[0]!==row ? 0 : flow.length===1 ? R.height : flow.length===2&&alive(bar)&&bar.visible===true&&bar.primaryAxis==="row"&&bar.getFlexShrink()===0&&(g => g.left===0&&g.top===R.height - 1&&g.width===R.width&&g.height===1)(G(bar)) ? R.height - 1 : 0;
if (!h) return 0; const g = G(app); if (g.width!==R.width||g.height!==R.height||g.left!==0||g.top!==0) return 0;
return [inner, detail, row].every(n => { const b = G(n); return b.width===R.width&&b.height===h&&b.left===0&&b.top===0; }) ? h : 0;  }
function tail(list, from, h) {
if (list.length===from) return 0; if (nativeSnapshot?.route.type!=="home"||list.length!==from + 1) return;
const n = list[from], g = G(n); if (alive(n)&&n.visible===true&&n.primaryAxis==="column"&&n.zIndex===0&&n.getFlexShrink()===0&&g.left===0&&g.top===h - 3&&g.width===R.width&&g.height===3) return 3;
}
function stripShape(node, hidden = false) {
if (!alive(node)||node.primaryAxis!=="row"||node.zIndex!==1||node.getFlexShrink()!==0||C(node).length===0) return; const parent = node.parent, list = parent&&C(parent), h = chain(parent), footer = list&&tail(list, 2, h); if (!h||footer===undefined||list[0]!==node||!alive(list[1])) return; const g = G(node), pane = G(list[1]); if (g.height!==(hidden ? 0 : 1)||(!hidden&&(g.width!==R.width||g.left!==0||g.top!==0))||
pane.left!==0||pane.width!==R.width||pane.top!==(hidden ? 0 : 1)||pane.height!==h - pane.top - footer) return; return { node, pane: list[1] };  }
function find() {
const found = [], homes = [], stack = [[R?.root, 0]], seen = new Set(); while (stack.length) {
const [node, depth] = stack.pop(); if (!alive(node)||depth > 32||seen.has(node)||seen.size >= 512) return; seen.add(node); const list = C(node); if (list.length > 512 - seen.size) return; const match = stripShape(node); if (match&&node.visible===true) found.push(match); const home = layoutChildren(node); if (nativeSnapshot?.route.type==="home"&&nativeSnapshot.enabled&&nativeSnapshot.tabs.length===0&&alive(home[0])) {
const h = chain(node), t = h ? tail(home, 1, h) : undefined; if (t!==undefined) { const g = G(home[0]); if (g.top===0&&g.left===0&&g.width===R.width&&g.height===h - t) homes.push({ pane: home[0] }); }  }
if (found.length + homes.length > 1) return; for (const child of list) stack.push([child, depth + 1]);
}
return found.length + homes.length===1 ? found[0] ?? homes[0] : undefined;  }
function frame() {
if (!R||typeof R.once!=="function"||typeof R.off!=="function"||typeof R.requestRender!=="function") return Promise.reject(new Error("frame unavailable"));
return new Promise((resolve, reject) => {
let timer; const finish = event => { clearTimeout(timer); R.off("frame", finish); waits.delete(finish); event ? resolve() : reject(new Error("frame unavailable")); }; waits.add(finish); R.once("frame", finish); timer = setTimeout(finish, 250); timer.unref?.(); R.requestRender();  });  }
const fenceable = r => typeof R.setTerminalTitle==="function"&&typeof r.outputFence==="string"&&/^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i.test(r.outputFence);
function emit(request, restored, hidden) {
try { if (restored||hidden) { if (!fenceable(request)) throw 0; R.setTerminalTitle("MuxHaven-OpenCode-Tabs:" + request.outputFence); } } catch { restored = hidden = false; }
const body = { bridgeID: options.bridgeID, layoutGeneration: request.layoutGeneration,
presentationSequence: request.presentationSequence, restored, hidden }; lastReceipt = body; control?.send({ type: "presentationReceipt", body });  }
async function restoreOwned(token) {
const reference = owned; try { if (!reference) { await frame(); return token===epoch; }
if (alive(reference.node)) reference.node.visible = reference.visible; previousSignature = signature(); await frame(); if (token!==epoch) return false; const match = find(); if (!match||(match.node&&!match.node.visible)) return false; if (owned===reference) owned = undefined; previousSignature = signature(); return true;  } catch { return false; }
}
async function replyRestored(request, token) {
const restored = await restoreOwned(token); if (token===epoch) emit(request, restored, false);  }
async function restore(notify = true) {
lease = undefined; const token = ++epoch; const ok = await restoreOwned(token); if (notify&&token===epoch&&lastRequest) emit(lastRequest, ok, false); return ok;  }
async function apply(request) {
if (stopped||!sameUUID(request?.bridgeID, options.bridgeID)||!Number.isSafeInteger(request.presentationSequence)||
request.presentationSequence < 1||!["native", "external"].includes(request.mode)) return; if (request.presentationSequence <= lastSequence) {
if (request.presentationSequence===lastSequence&&lastReceipt&&JSON.stringify(request)===JSON.stringify(lastRequest))
control?.send({ type: "presentationReceipt", body: lastReceipt }); return;  }
lastSequence = request.presentationSequence; lastRequest = request; lastReceipt = undefined; const token = ++epoch; try {
if (!fenceable(request)) { lease = undefined; await replyRestored(request, token); return; }
const deadline = request.expiresAtMilliseconds; if (request.mode==="native") { lease = undefined; await replyRestored(request, token); return; }
if (request.layoutGeneration!==nativeGeneration||!control?.available()||!healthy()||!nativeSnapshot?.complete||nativeSnapshot.route.type==="other"||!tabScope?.ready||tabScope.overflow||
!Number.isSafeInteger(deadline)||deadline <= wall()||deadline > wall() + 15000) {
lease = undefined; await replyRestored(request, token); return;  }
if (owned&&owned.node.visible===false&&stripShape(owned.node, true)) {
lease = request; emit(request, false, true); return;  }
if (!await restoreOwned(token)||token!==epoch) { if (token===epoch) emit(request, false, false); return; }
const match = find(); if (!match) { emit(request, true, false); return; }
lease = request; if (!match.node) { emit(request, false, true); return; }
owned = { node: match.node, visible: match.node.visible }; match.node.visible = false; previousSignature = signature(); await frame(); if (token!==epoch) return; if (stripShape(match.node, true)&&match.node.visible===false) emit(request, false, true); else { lease = undefined; await replyRestored(request, token); }
} catch { if (token===epoch) { lease = undefined; await replyRestored(request, token); } }
}
function revalidate() {
if (stopped) return; const next = signature(), changed = next.length!==previousSignature.length||next.some((v, i) => v!==previousSignature[i]); previousSignature = next; if (changed) {
if (!lease||lease.layoutGeneration===nativeGeneration) nativeGeneration = nextCounter("layout", nativeGeneration); if (lease) void restore();  } else if (lease&&(wall() >= lease.expiresAtMilliseconds||lease.layoutGeneration!==nativeGeneration||!healthy()||!control?.available())) void restore();  }
return { apply, restore, revalidate, dispose() {
if (stopped) return; stopped = true; lease = undefined; epoch++; for (const finish of waits) finish(); try {
if (owned&&alive(owned.node)) { owned.node.visible = owned.visible; R.requestRender(); }
} catch { /* Disposed renderers may refuse cleanup; no successful restoration is reported. */ }
owned = undefined;  } };  }
let nativeStrip;

function snapshot() {
const ctx = context, root = ctx&&rootOf(ctx.sessions, ctx.route); const base = { revision: 2, sdk: "v2", providerVersion: api?.app?.version,
selectionGeneration: ctx?.generation ?? selectionGeneration, complete: false, upstreamConnected: healthy(), activity: "idle",
sessions: [], requests: [], activeSessionIDs: [] }; if (!root) return { ...base, complete: !!(supported&&!exhausted&&healthy()&&ctx?.ready&&!ctx.route&&route().valid) }; const owns = id => rootOf(ctx.sessions, id)===root; const requests = [...ctx.requests.values()].filter(r => owns(r.sessionID)); const activeSessionIDs = [...ctx.statuses.keys()].filter(owns); return { ...base, selectedSessionID: ctx.route, rootSessionID: root,
complete: supported&&!exhausted&&healthy()&&ctx.ready,
sessions: [...ctx.sessions.values()].filter(s => owns(s.id)), requests, activeSessionIDs,
activity: requests.length ? "waitingForInput" : activeSessionIDs.length ?
(ctx.statuses.get(root)==="retry" ? "retrying" : "working") : "idle",
...(ctx.turns.has(root) ? { turnID: ctx.turns.get(root) } : {}),
...(ctx.outcome ? { outcome: ctx.outcome } : {}) };  }
function publish(force = false) {
if (disposed) return; control?.heartbeat(); const value = projectTabs(snapshot()), fingerprint = JSON.stringify(value);  // An ordinary route change needs a fresh snapshot, not a transport-loss report.
// The bounded hydration publishes failure if it cannot verify the selection.
if (!value.complete&&supported&&!exhausted&&healthy()&&context?.initializing&&context.route) return; if (!force&&fingerprint===lastFingerprint&&now() - lastEmission < heartbeatMS) return; lastFingerprint = fingerprint; lastEmission = now(); send(value);  }
function reset() {
context?.controller.abort(); const selected = route(); context = { route: selected.id, generation: (selectionGeneration = nextCounter("selection", selectionGeneration)), controller: new AbortController(),
sessions: new Map(), statuses: new Map(), requests: new Map(), changes: new Map(), statusChanges: new Map(),
turns: new Map(), observed: new Map(), deltas: [], ready: !selected.id&&selected.valid,
loading: false, retryAt: 0, outcome: undefined, hydrationEpoch: 0,
initializing: true, earlyEvents: [], pendingOwners: new Set(), refreshEpoch: 0 }; lastFingerprint = "";  }
function gap(ctx, retry = true) {
void nativeStrip?.restore(); if (!ctx) return; ctx.ready = false; ctx.observed.clear(); ctx.outcome = undefined; ctx.initializing = false; ctx.earlyEvents = []; ctx.pendingOwners.clear(); ctx.hydrationEpoch++; ctx.statusChanges.clear(); ctx.changes.clear(); ctx.deltas = []; if (retry) ctx.retryAt = 0;  }
function enforce(ctx) {
if ([ctx.sessions, ctx.statuses, ctx.requests].some(map => map.size > 128)||
ctx.changes.size > 512||ctx.statusChanges.size > 128||ctx.deltas.length > 512) {
gap(ctx, false); ctx.retryAt = now() + 500;  }
}
async function bounded(ctx, operation) {
let timer, abort; try {
return await Promise.race([operation(), new Promise((_, reject) => {
abort = () => reject(new Error("selection cancelled")); ctx.controller.signal.addEventListener("abort", abort, { once: true }); timer = setTimeout(() => reject(new Error("cache sync timeout")), 2000); timer.unref?.();  })]);  } finally { clearTimeout(timer); ctx.controller.signal.removeEventListener("abort", abort); }
}
function mutation(ctx, change) {
if (change.kind==="status") {
ctx.statusChanges.set(change.owner, change.value); if (change.value) ctx.statuses.set(change.owner, change.value); else ctx.statuses.delete(change.owner);  } else if (change.kind==="request") {
const key = requestKey(change.requestKind, change.owner, change.id); if (!ctx.changes.has(key)&&ctx.changes.size >= 512||change.present&&!ctx.requests.has(key)&&ctx.requests.size >= 128) {
gap(ctx, false); ctx.retryAt = now() + 500; return;  }
const value = change.present ? { id: change.id, kind: change.requestKind, sessionID: change.owner } : null; ctx.changes.set(key, value); if (value) ctx.requests.set(key, value); else ctx.requests.delete(key);  }
}
async function hydrate(ctx){
if(!supported||exhausted||!ctx.route||ctx.loading||!current(ctx))return;
ctx.loading=true;ctx.deltas=[];const epoch=ctx.hydrationEpoch,refreshEpoch=ctx.refreshEpoch;
try{
const signal=AbortSignal.any([ctx.controller.signal,AbortSignal.timeout(2000)]);
const extra=[...ctx.pendingOwners,...ctx.statuses.keys(),...[...ctx.changes.values()].filter(Boolean).map(r=>r.sessionID)];
const result=await bounded(ctx,()=>readLiveScope([ctx.route],signal,extra,graph=>{
if(!current(ctx))return;
for(const[id,info]of graph)ctx.sessions.set(id,info);
replayEarlyEvents(ctx);
}));
if(!current(ctx))return;
if(ctx.hydrationEpoch!==epoch)throw new Error("snapshot preceded evidence gap");
if(ctx.refreshEpoch!==refreshEpoch||[...ctx.pendingOwners].some(id=>!result.checked.has(id))){
ctx.ready=false;ctx.retryAt=0;return;
}
for(const root of result.roots)replayRoots.add(root);
ctx.sessions=result.graph;ctx.statuses=new Map(result.statuses);ctx.requests=new Map(result.requests);
replayEarlyEvents(ctx);
ctx.earlyEvents=[];ctx.pendingOwners.clear();
for(const[id,value]of ctx.statusChanges){
if(value)ctx.statuses.set(id,value);else ctx.statuses.delete(id);
if((value===null&&!result.statuses.has(id))||(value&&result.statuses.has(id)))ctx.statusChanges.delete(id);
}
for(const[key,value]of ctx.changes){
if(value)ctx.requests.set(key,value);else ctx.requests.delete(key);
if((value===null&&!result.requests.has(key))||(value&&result.requests.has(key)))ctx.changes.delete(key);
}
for(const change of ctx.deltas)mutation(ctx,change);
// Preserve only the identities still proving the live observation set.
const keep=new Set([ctx.route,...result.roots,...ctx.statuses.keys(),...[...ctx.requests.values()].map(r=>r.sessionID)]);
for(const id of[...keep]){
let cursor=id;
for(let depth=0;cursor&&depth<128;depth++){keep.add(cursor);cursor=ctx.sessions.get(cursor)?.parentID;}
}
for(const id of ctx.sessions.keys())if(!keep.has(id))ctx.sessions.delete(id);
for(const map of[ctx.turns,ctx.observed])for(const id of map.keys())if(!keep.has(id))map.delete(id);
retireChildCursors(ctx.sessions);
ctx.deltas=[];ctx.ready=true;ctx.initializing=false;ctx.retryAt=Infinity;
ctx.refreshAt=now()+heartbeatMS;enforce(ctx);
}catch{
if(current(ctx)){gap(ctx,false);ctx.retryAt=now()+500;}
}finally{ctx.loading=false;if(current(ctx))publish();}
}
function owned(ctx, id, event) {
const root = rootOf(ctx.sessions, ctx.route);
return !!root && isSessionID(id) && rootOf(ctx.sessions, id) === root;
}
function replayEarlyEvents(ctx) {
if (!current(ctx)||!rootOf(ctx.sessions, ctx.route)) return; const events = ctx.earlyEvents, epoch = ctx.hydrationEpoch; ctx.earlyEvents = []; for (const event of events) {
if (!current(ctx)||!healthy()||ctx.hydrationEpoch!==epoch) break;
if (owned(ctx, event.data.sessionID, event)) receive(event, true); else ctx.earlyEvents.push(event);  }
}
function rememberExecution(ctx, event) {
const owner = event.data?.sessionID;
if (owner !== rootOf(ctx.sessions, ctx.route) && owner !== ctx.route) return true;
if (executions.has(event.id)) return false; if (executions.size >= 512) { exhausted = true; gap(ctx); publish(); return false; }
executions.add(event.id); return true;  }
function receive(event, buffered = false) {
if(event?.type==="server.connected"){if(nativeTabs&&activityAt===undefined&&/^evt_[0-9a-f]{12}[0-9A-Za-z]{14}$/.test(event.id)){const a=(Date.now()%2**36-parseInt(event.id.slice(4,13),16)+2**36)%2**36;if(a<45000)activityAt=now()-a;}sync();return;}
sync(); const ctx = context; if (exhausted) return; if (!ctx?.route||!event||typeof event.type!=="string") return; if (["server.instance.disposed", "global.disposed"].includes(event.type)) throw new Error("upstream disposed");
const data = event.data, id = data?.sessionID ?? data?.form?.sessionID;
const root = rootOf(ctx.sessions, ctx.route);
if (event.type === "session.deleted" && id !== ctx.route && !owned(ctx, id, event)) {
  ctx.pendingOwners.delete(id); ctx.earlyEvents = ctx.earlyEvents.filter(e => e.data.sessionID !== id);
  ctx.refreshAt = 0; ctx.refreshEpoch++; return;
}
if (id !== root && Number.isFinite(event.created) && event.created <= retiredChildThrough &&
    (event.type.startsWith("session.execution.") || ["session.step.started", "session.retry.scheduled"].includes(event.type))) {
  ctx.refreshAt = 0; ctx.refreshEpoch++; return;
}
if (!owned(ctx, id, event)) {
if (healthy()&&isSessionID(id)) {
// Text/reasoning deltas do not change status or advance durable cursors.
if (event.durable===undefined&&!event.type.startsWith("session.execution.")&&
!["permission.asked", "permission.replied", "form.created", "form.replied", "form.cancelled"].includes(event.type)) return;
const cached = session.get(id), root = rootOf(ctx.sessions, ctx.route);
if (!root && id !== ctx.route) return;
if (id !== ctx.route && !event.type.startsWith("session.execution.") &&
    !["permission.asked", "permission.replied", "form.created", "form.replied", "form.cancelled", "session.created", "session.deleted", "session.step.started", "session.retry.scheduled"].includes(event.type)) return;
if (root && cached && !cached.parentID && cached.id !== root) return;
if (!cached && id !== ctx.route) {
  // An unowned global event is a refresh hint. Current active/request snapshots
  // discover its owner if relevant; arbitrary foreign IDs cannot poison admission.
  ctx.refreshAt = 0; ctx.refreshEpoch++; return;
}
if (ctx.earlyEvents.length >= 512 || ctx.pendingOwners.size >= 128 && !ctx.pendingOwners.has(id)) {
  if (ctx.initializing && id === ctx.route) exhausted = true;
  gap(ctx, false); ctx.retryAt = now() + 500; publish(); return;
}
ctx.pendingOwners.add(id); ctx.refreshAt = 0;
if (id !== ctx.route) ctx.refreshEpoch++;
// Discarded starts stay deduplicated.
if (event.type.startsWith("session.execution.")&&validID(event.id)&&!rememberExecution(ctx, event)) return;  // Keep structural evidence only, scoped to this explicit selection and hydration.
// A snapshot, route change or reconnect cannot manufacture an observed start.
const string = value => validID(value) ? value : undefined; const number = value => typeof value==="number" ? value : undefined; ctx.earlyEvents.push({ id: string(event.id), type: event.type, created: number(event.created),
...(event.durable!==undefined ? { durable: { aggregateID: string(event.durable?.aggregateID),
seq: number(event.durable?.seq), version: number(event.durable?.version) } } : {}),
data: { sessionID: id, id: string(data.id), requestID: string(data.requestID),
reason: string(data.reason), parentID: data.parentID == null ? data.parentID : string(data.parentID) ?? false,
...(data.form ? { form: { id: string(data.form.id), sessionID: id } } : {}) } });  }
return;  }
replayEarlyEvents(ctx); const execution = event.type.startsWith("session.execution."); const requiredDurable = execution||["session.created", "session.deleted", "session.step.started", "session.retry.scheduled"].includes(event.type); if (!validID(event.id)||!event.id.startsWith("evt_")||!Number.isFinite(event.created)||!data||typeof data!=="object") { gap(ctx); publish(); return; }
if (event.durable!==undefined||requiredDurable) {
const value = event.durable, expected = ["session.deleted", "session.forked", "session.instructions.updated"].includes(event.type) ? 2 : 1; if (!value||value.aggregateID!==id||!Number.isSafeInteger(value.seq)||value.seq < 0||
!Number.isSafeInteger(value.version)||value.version < 1||
((execution||["session.created", "session.deleted", "session.step.started", "session.retry.scheduled"].includes(event.type))&&value.version!==expected)) {
gap(ctx); publish(); return;  }
const previous = cursors.get(id); if (previous!==undefined&&value.seq <= previous) return; if (!cursors.has(id)&&cursors.size >= 128) { exhausted = true; gap(ctx); publish(); return; }
// Public SSE excludes internal durable events, including title usage.
// Aggregate cursors must advance, but a skipped value is not stream loss.
cursors.set(id, value.seq);  }
if (execution&&!buffered&&!rememberExecution(ctx, event)) return; const changes = []; const status = value => changes.push({ kind: "status", owner: id, value }); const request = (kind, requestID, present) => {
if (!validID(requestID)) { gap(ctx); return; }
changes.push({ kind: "request", owner: id, requestKind: kind, id: requestID, present });  }; switch (event.type) {
case "permission.asked": request("permission", data.id, true); break; case "permission.replied": request("permission", data.requestID, false); break; case "form.created": request("form", data.form.id, true); break; case "form.replied": case "form.cancelled": request("form", data.id, false); break; case "session.execution.started":
status("busy"); ctx.turns.set(id, `v2:execution:${event.id}`); if (healthy()&&!exhausted) ctx.observed.set(id, event.id); if (id===rootOf(ctx.sessions, ctx.route)) ctx.outcome = undefined; break; case "session.retry.scheduled": status("retry"); break; case "session.step.started": status("busy"); break; case "session.execution.succeeded": case "session.execution.failed": case "session.execution.interrupted": {
status(null); const explicit = event.type!=="session.execution.interrupted"||data.reason==="user"; if (explicit&&ctx.observed.has(id)&&healthy()&&!exhausted&&id===rootOf(ctx.sessions, ctx.route)) {
ctx.outcome = { id: `v2:event:${event.id}`, status: event.type.endsWith("succeeded") ? "completed" : event.type.endsWith("failed") ? "failed" : "cancelled" };  }
ctx.observed.delete(id); if (!explicit) { gap(ctx); ctx.statusChanges.delete(id); }
break;  }
case "session.deleted": gap(ctx); ctx.sessions.delete(id); status(null); break;  }
for (const change of changes) {
mutation(ctx, change); if (ctx.loading) ctx.deltas.push(change);  }
if (id !== rootOf(ctx.sessions, ctx.route)) ctx.refreshAt = 0;
enforce(ctx); publish();  }
function sync() {
if (disposed) return; if (tabCommand&&(now() >= tabCommand.until||!healthy()||!control?.available())) tabCommand = undefined; if (!context||route().id!==context.route) reset(); const ctx = context; if (!healthy()) {
if (ctx.ready&&ctx.route) gap(ctx); ctx.observed.clear();  }
if (supported&&ctx.route&&!exhausted&&healthy()) {
try {
if (!ctx.loading&&((!ctx.ready&&now() >= ctx.retryAt)||(ctx.ready&&now() >= ctx.refreshAt))) void hydrate(ctx);  } catch { gap(ctx); }
}
publish();  }
const delay = ms => new Promise(resolve => {
const finish = () => { clearTimeout(timer); lifetime.signal.removeEventListener("abort", finish); resolve(); }; const timer = setTimeout(finish, ms); timer.unref?.(); lifetime.signal.addEventListener("abort", finish, { once: true });  }); nativeStrip = nativeTabs ? createNativeStripController(api) : undefined; const poll = setInterval(sync, pollMS); poll.unref?.(); reset(); publish(); if (supported) void (async () => {
while (!disposed) {
try {
connected = true; activityAt = undefined; const events = api.client.event.subscribe({ signal: lifetime.signal, onActivity: () => {
if (disposed) return; const recovering = activityAt!==undefined&&!healthy(); activityAt = now(); backoff = 500; if (recovering) reset(); sync();  } });  // Subscription is installed before the first fresh native snapshot read.
for await (const event of events) { if (disposed) break; if (receiveScope(event)!==false) receive(event); }
} catch { /* The owned loop below publishes loss and rehydrates after reconnect. */ }
if (disposed) break; connected = false; activityAt = undefined; scopeGap(); gap(context); publish(true); await delay(backoff); backoff = Math.min(backoff * 2, 8000); if (!disposed) reset();  }
})(); return () => {
if (disposed) return; const value = snapshot(); disposed = true; nativeStrip?.dispose(); tabScope?.controller.abort(); control?.dispose(); context?.controller.abort(); lifetime.abort(); clearInterval(poll); pending = undefined; send({ ...value, complete: false, disposed: true });  };
}
return { id: "muxhaven.opencode.status", tui: api => { start(api, "v1"); }, setup: api => startV2(api) };
}

export default createBridge(__MUXHAVEN_BRIDGE_OPTIONS__);
"""#
}
