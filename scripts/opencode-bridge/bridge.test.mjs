import test from "node:test";
import assert from "node:assert/strict";
import { readFile, mkdtemp, writeFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import net from "node:net";
import { EventEmitter } from "node:events";
import { randomUUID } from "node:crypto";
import { pathToFileURL } from "node:url";

// Execute the exact dependency-free script embedded in the production launch generator.
const swift = await readFile(new URL("../../Packages/MuxHavenIngress/Sources/MuxHavenIngress/OpenCodeBridgeScript.swift", import.meta.url), "utf8");
const script = swift.split('static let source = #"""\n')[1]?.split('\n"""#')[0];
assert.ok(script, "production bridge script is available");

const pause = ms => new Promise(resolve => setTimeout(resolve, ms));
async function until(predicate) {
  const deadline = Date.now() + 3000;
  while (!predicate() && Date.now() < deadline) await pause(5);
  assert.ok(predicate(), "expected bridge observation before deadline");
}

async function fixture(t, overrides = {}) {
  const dir = await mkdtemp(join(tmpdir(), "mh-bridge-"));
  const socket = join(dir, "s");
  const reports = [], peers = new Set();
  const server = net.createServer(peer => {
    peers.add(peer); peer.on("close", () => peers.delete(peer));
    const chunks = [];
    peer.on("data", chunk => chunks.push(chunk));
    peer.on("end", () => {
      if (!chunks.length) { peer.end(); return; } // A stale selection can close before sending a frame.
      const wire = JSON.parse(Buffer.concat(chunks).toString());
      assert.equal(wire.source, "openCodePlugin");
      assert.deepEqual(wire.terminalID, { rawValue: "00000000-0000-0000-0000-000000000001" });
      reports.push(JSON.parse(Buffer.from(wire.payload, "base64")));
      peer.end();
    });
  });
  await new Promise(resolve => server.listen(socket, resolve));
  const options = { bridgeID: "00000000-0000-0000-0000-000000000002", socket,
    terminalID: "00000000-0000-0000-0000-000000000001", controlSocket: join(dir, "b"), pollMilliseconds: 10, heartbeatMilliseconds: 50, ownerPID: process.pid };
  const file = join(dir, "bridge.mjs");
  await writeFile(file, script.replaceAll("__MUXHAVEN_BRIDGE_OPTIONS__", JSON.stringify(options)));
  const { createBridge } = await import(pathToFileURL(file));
  const plugin = createBridge({ ...options, ...overrides });
  const disposers = [];
  t.after(async () => {
    for (const dispose of disposers) dispose();
    await pause(20);
    for (const peer of peers) peer.destroy();
    await new Promise(resolve => server.close(resolve));
    await rm(dir, { recursive: true, force: true });
  });
  return { reports, plugin, disposers, options, server, socket, makeBridge: () => createBridge({ ...options, ...overrides }) };
}

function v1() {
  let route = { name: "session", params: { sessionID: "ses-a" } };
  const sessions = new Map([["ses-a", { id: "ses-a" }], ["ses-b", { id: "ses-b" }],
    ["ses-child", { id: "ses-child", parentID: "ses-a" }]]);
  const status = { "ses-a": { type: "busy" }, "ses-child": { type: "busy" } };
  const listeners = new Map();
  let dispose = () => {};
  const api = {
    route: { get current() { return route; } },
    state: { session: { get: id => sessions.get(id) } },
    client: {
      session: { get: async ({ sessionID }) => ({ data: sessions.get(sessionID) }),
        status: async () => ({ data: { ...status } }),
        message: async () => ({ data: { parts: [] } }) },
      permission: { list: async () => ({ data: [] }) }, question: { list: async () => ({ data: [] }) },
    },
    event: { on(type, receive) {
      if (!listeners.has(type)) listeners.set(type, new Set());
      listeners.get(type).add(receive);
      return () => listeners.get(type).delete(receive);
    } },
    lifecycle: { onDispose: callback => { dispose = callback; } },
  };
  return { api, sessions, status, select: id => { route = { name: "session", params: { sessionID: id } }; },
    emit: (type, properties) => { for (const listener of listeners.get(type) ?? []) listener({ type, properties }); },
    dispose: () => dispose() };
}

test("v1 tracks selected root and aggregates child requests without child completion", async t => {
  const f = await fixture(t), sdk = v1();
  await f.plugin.tui(sdk.api); f.disposers.push(sdk.dispose);
  await until(() => f.reports.some(r => r.rootSessionID === "ses-a" && r.activity === "working"));
  sdk.emit("permission.asked", { id: "p", sessionID: "ses-child" });
  sdk.emit("question.asked", { id: "q", sessionID: "ses-a" });
  await until(() => f.reports.at(-1)?.requests?.length === 2);
  assert.equal(f.reports.at(-1).activity, "waitingForInput");
  sdk.emit("permission.replied", { requestID: "p", sessionID: "ses-child" });
  sdk.emit("session.idle", { sessionID: "ses-child" });
  await until(() => f.reports.at(-1)?.requests?.length === 1);
  assert.equal(f.reports.at(-1).activity, "waitingForInput");
  sdk.emit("question.replied", { requestID: "q", sessionID: "ses-a" });
  await until(() => f.reports.at(-1)?.activity === "working");
  assert.equal(f.reports.at(-1).outcome, undefined);
});

test("v1 replays replies and idle over a late initial snapshot", async t => {
  const f = await fixture(t), sdk = v1();
  let release;
  sdk.api.client.permission.list = () => new Promise(resolve => { release = resolve; });
  await f.plugin.tui(sdk.api); f.disposers.push(sdk.dispose);
  await until(() => !!release);
  sdk.emit("permission.replied", { requestID: "old", sessionID: "ses-a" });
  sdk.emit("session.idle", { sessionID: "ses-a" });
  sdk.emit("session.idle", { sessionID: "ses-child" });
  release({ data: [{ id: "old", sessionID: "ses-a" }] });
  await until(() => f.reports.some(r => r.complete && r.activity === "idle"));
  assert.deepEqual(f.reports.at(-1).requests, []);
  assert.equal(f.reports.at(-1).outcome, undefined, "a snapshot cannot invent a result");
});

test("v1 selection A B A rejects hydration from the first A", async t => {
  const f = await fixture(t), sdk = v1();
  const pending = [];
  sdk.api.client.session.status = () => new Promise(resolve => pending.push(resolve));
  await f.plugin.tui(sdk.api); f.disposers.push(sdk.dispose);
  await until(() => pending.length === 1);
  sdk.select("ses-b"); await until(() => pending.length === 2);
  sdk.select("ses-a"); await until(() => pending.length === 3);
  pending[2]({ data: { "ses-a": { type: "busy" } } });
  await until(() => f.reports.some(r => r.complete && r.activity === "working"));
  const generation = f.reports.at(-1).selectionGeneration;
  pending[0]({ data: {} }); pending[1]({ data: {} });
  await pause(80);
  assert.equal(f.reports.at(-1).activity, "working");
  assert.equal(f.reports.at(-1).selectionGeneration, generation);
  for (let i = 1; i < f.reports.length; i++) assert.ok(f.reports[i].sequence > f.reports[i - 1].sequence);
});

test("v1 incomplete snapshots do not publish authoritative idle", async t => {
  const f = await fixture(t), sdk = v1();
  sdk.api.client.session.status = async () => ({ data: undefined });
  await f.plugin.tui(sdk.api); f.disposers.push(sdk.dispose);
  await until(() => f.reports.length > 0);
  assert.ok(f.reports.every(r => !r.complete));
  assert.ok(f.reports.every(r => r.activity !== "completed"));
});

test("v2 root completion cannot clear child blockers and unrelated roots are ignored", async t => {
  const f = await fixture(t), sdk = v2Fixture();
  sdk.sessions.set("ses-child", { id: "ses-child", parentID: "ses-a" }); sdk.family.add("ses-child");
  const { api, emit } = sdk;
  f.disposers.push(await f.plugin.setup(api));
  await until(() => f.reports.some(r => r.complete));
  emit("session.execution.started", { sessionID: "ses-a" });
  emit("form.created", { form: { id: "f", sessionID: "ses-child" } });
  emit("session.execution.succeeded", { sessionID: "ses-child" });
  emit("session.execution.succeeded", { sessionID: "ses-a" });
  emit("permission.asked", { id: "foreign", sessionID: "ses-b" });
  await until(() => f.reports.at(-1)?.requests?.length === 1);
  assert.equal(f.reports.at(-1).activity, "waitingForInput");
  emit("form.cancelled", { id: "f", sessionID: "ses-child" });
  await until(() => f.reports.at(-1)?.activity === "idle");
  assert.equal(f.reports.at(-1).outcome?.status, "completed");
});

test("v1 stop remains a candidate until root idle and later busy stays working", async t => {
  const f = await fixture(t), sdk = v1();
  delete sdk.status["ses-child"];
  await f.plugin.tui(sdk.api); f.disposers.push(sdk.dispose);
  await until(() => f.reports.some(r => r.complete));
  sdk.emit("message.updated", { sessionID: "ses-a", info: {
    id: "user", sessionID: "ses-a", role: "user", time: { created: 1 } } });
  await until(() => f.reports.at(-1)?.turnID === "prompt:user");
  sdk.emit("message.updated", { sessionID: "ses-a", info: {
    id: "reply", sessionID: "ses-a", role: "assistant", parentID: "user",
    time: { created: 2, completed: 3 }, finish: "stop" } });
  await pause(30);
  assert.equal(f.reports.at(-1).activity, "working");
  assert.equal(f.reports.at(-1).outcome, undefined);
  sdk.emit("session.idle", { sessionID: "ses-a" });
  await until(() => f.reports.at(-1)?.outcome?.id === "message:reply");
  sdk.emit("session.status", { sessionID: "ses-a", status: { type: "busy" } });
  await until(() => f.reports.at(-1)?.activity === "working");
});

test("v1 excludes aborted tool requests and clears a live request by exact tool identity", async t => {
  const f = await fixture(t), sdk = v1();
  sdk.api.client.permission.list = async () => ({ data: [
    { id: "aborted", sessionID: "ses-child", tool: { messageID: "m", callID: "aborted-call" } },
  ] });
  sdk.api.client.session.message = async () => ({ data: {
    parts: [{ type: "tool", callID: "aborted-call", state: { status: "error" } }] } });
  await f.plugin.tui(sdk.api); f.disposers.push(sdk.dispose);
  await until(() => f.reports.some(r => r.complete));
  assert.deepEqual(f.reports.at(-1).requests, []);
  sdk.emit("question.asked", { id: "active", sessionID: "ses-child",
    tool: { messageID: "m2", callID: "call2" } });
  await until(() => f.reports.at(-1)?.requests?.length === 1);
  sdk.emit("message.part.updated", { part: { type: "tool", sessionID: "ses-child",
    messageID: "m2", callID: "call2", state: { status: "completed" } } });
  await until(() => f.reports.at(-1)?.requests?.length === 0);
  assert.equal(f.reports.at(-1).activity, "working");
});

test("heartbeat retries a dropped connection and disposal stops further reports", async t => {
  const f = await fixture(t), sdk = v1();
  await new Promise(resolve => f.server.close(resolve));
  await f.plugin.tui(sdk.api); f.disposers.push(sdk.dispose);
  await pause(80);
  await new Promise(resolve => f.server.listen(f.socket, resolve));
  await until(() => f.reports.some(r => r.complete && r.activity === "working"));
  sdk.dispose();
  await until(() => f.reports.at(-1)?.disposed === true);
  const count = f.reports.length;
  sdk.emit("session.idle", { sessionID: "ses-a" });
  await pause(100);
  assert.equal(f.reports.length, count);
});

test("v1 an unsupported status invalidates a pending success candidate", async t => {
  const f = await fixture(t), sdk = v1();
  delete sdk.status["ses-child"];
  await f.plugin.tui(sdk.api); f.disposers.push(sdk.dispose);
  await until(() => f.reports.some(r => r.complete));
  sdk.emit("message.updated", { sessionID: "ses-a", info: {
    id: "u", sessionID: "ses-a", role: "user", time: { created: 1 } } });
  sdk.emit("message.updated", { sessionID: "ses-a", info: {
    id: "a", sessionID: "ses-a", role: "assistant", parentID: "u",
    time: { created: 2, completed: 3 }, finish: "stop" } });
  sdk.emit("session.status", { sessionID: "ses-a", status: { type: "future-status" } });
  sdk.emit("session.idle", { sessionID: "ses-a" });
  await pause(80);
  assert.ok(f.reports.every(r => r.outcome?.id !== "message:a"));
});


test("v1 malformed message timestamps cannot authorize a successful turn", async t => {
  const f = await fixture(t), sdk = v1();
  delete sdk.status["ses-child"];
  await f.plugin.tui(sdk.api); f.disposers.push(sdk.dispose);
  await until(() => f.reports.some(r => r.complete));
  sdk.emit("message.updated", { sessionID: "ses-a", info: {
    id: "u", sessionID: "ses-a", role: "user" } });
  sdk.emit("message.updated", { sessionID: "ses-a", info: {
    id: "a", sessionID: "ses-a", role: "assistant", parentID: "u",
    time: { completed: 3 }, finish: "stop" } });
  sdk.emit("session.idle", { sessionID: "ses-a" });
  await pause(80);
  assert.ok(f.reports.every(r => r.outcome === undefined && r.turnID === undefined));
});

test("v1 a malformed new prompt invalidates an older success candidate", async t => {
  const f = await fixture(t), sdk = v1();
  delete sdk.status["ses-child"];
  await f.plugin.tui(sdk.api); f.disposers.push(sdk.dispose);
  await until(() => f.reports.some(r => r.complete));
  sdk.emit("message.updated", { sessionID: "ses-a", info: {
    id: "u", sessionID: "ses-a", role: "user", time: { created: 1 } } });
  sdk.emit("message.updated", { sessionID: "ses-a", info: {
    id: "a", sessionID: "ses-a", role: "assistant", parentID: "u",
    time: { created: 2, completed: 3 }, finish: "stop" } });
  sdk.emit("message.updated", { sessionID: "ses-a", info: {
    id: "new-user", sessionID: "ses-a", role: "user" } });
  sdk.emit("session.idle", { sessionID: "ses-a" });
  await pause(80);
  assert.ok(f.reports.every(r => r.outcome?.id !== "message:a"));
});

function v2Fixture({ live = true, connectedAge = null, connectedID = null } = {}) {
  let selected = "ses-a", activityCallback, nextID = 0;
  const sessions = new Map([["ses-a", { id: "ses-a" }]]), family = new Set(), statuses = new Map([["ses-a", "idle"]]);
  const permissions = new Map(), forms = new Map(), counters = new Map(), subscribers = new Set();
  const collection = source => ({ list: id => source.get(id) ?? [], sync: async () => {} });
  const api = { app: { version: "2.1.4" }, ui: { router: { current: () => selected ? { type: "session", sessionID: selected } : { type: "home" } } },
    data: { session: { get: id => sessions.get(id), family: () => [...family], status: id => statuses.get(id) ?? "idle", sync: async () => {},
      permission: collection(permissions), form: collection(forms) } },
    client: { session: {
      get: async ({ sessionID }) => { const info = sessions.get(sessionID); if (!info) throw new Error("not found"); return { ...info, location: { directory: "/fixture" } }; },
      list: async ({ parentID }) => ({ data: [...sessions.values()].filter(s => s.parentID === parentID), cursor: {} }),
      active: async () => Object.fromEntries([...statuses].filter(([, s]) => s === "running").map(([id]) => [id, { type: "running" }])),
      form: { list: async ({ sessionID }) => forms.get(sessionID) ?? [] },
    }, permission: { request: { list: async () => ({ location: { directory: "/fixture" }, data: [...permissions.values()].flat() }) } },
    form: { list: async () => ({ location: { directory: "/fixture" }, data: [...forms.values()].flat() }) },
    event: { subscribe: ({ signal, onActivity }) => (async function* () {
      const state = { queue: [], wake: () => {} }; subscribers.add(state); activityCallback = onActivity;
      const abort = () => state.wake(); signal.addEventListener("abort", abort, { once: true });
      try {
        if (live) onActivity();
        yield { id: connectedID ?? (connectedAge === null ? "evt_connected" : "evt_" + ((Date.now() - connectedAge) % 2 ** 36).toString(16).padStart(9, "0") + "000" + "x".repeat(14)), type: "server.connected", data: {} };
        while (!signal.aborted) {
          if (!state.queue.length) await new Promise(resolve => { state.wake = resolve; });
          const item = state.queue.shift();
          if (item?.end) return;
          if (item?.error) throw new Error("fixture upstream loss");
          if (item) yield item;
        }
      } finally { signal.removeEventListener("abort", abort); subscribers.delete(state); }
    })() } } };
  const deliver = event => { for (const state of subscribers) { state.queue.push(event); state.wake(); } return event; };
  return { api, sessions, family, statuses, permissions, forms, subscribers,
    select: id => { selected = id; }, activity: () => activityCallback?.(), deliver,
    emit: (type, data, overrides = {}) => {
      const id = data.sessionID ?? data.form?.sessionID;
      const durable = type.startsWith("session.") && !["session.text.delta", "session.reasoning.delta", "session.usage.updated", "session.compaction.delta"].includes(type);
      const seq = (counters.get(id) ?? 0) + (durable ? 1 : 0); if (durable) counters.set(id, seq);
      return deliver({ id: `evt_${++nextID}`, type, created: Date.now(), data,
        ...(durable ? { durable: { aggregateID: id, seq, version: type === "session.deleted" ? 2 : 1 } } : {}), ...overrides });
    } };
}

for (const historical of [200, 1000]) test(`v2 live scope ignores ${historical} historical children and retains inactive requests`, async t => {
  const f = await nativeFixture(t), { sdk } = f;
  for (let i = 0; i < historical; i++) sdk.sessions.set(`ses-old-${i}`, { id: `ses-old-${i}`, parentID: "ses-a" });
  sdk.statuses.set("ses-old-0", "running");
  sdk.permissions.set("ses-old-1", [{ id: "permission", sessionID: "ses-old-1" }]);
  sdk.forms.set("ses-old-2", [{ id: "form", sessionID: "ses-old-2" }]);
  let identityReads = 0;
  const get = sdk.api.client.session.get;
  sdk.api.client.session.get = (...args) => { identityReads++; return get(...args); };
  sdk.api.client.session.list = async () => { throw new Error("Historical traversal is forbidden"); };
  sdk.api.client.session.form.list = async () => { throw new Error("Per-historical-session reads are forbidden"); };
  f.start();
  await until(() => f.reports.at(-1)?.complete && f.reports.at(-1)?.tabAttention?.complete);
  const report = f.reports.at(-1);
  assert.deepEqual(report.activeSessionIDs, ["ses-old-0"]);
  assert.equal(report.activity, "waitingForInput");
  assert.deepEqual(new Set(report.sessions.map(s => s.id)), new Set(["ses-a", "ses-old-0", "ses-old-1", "ses-old-2"]));
  assert.equal(report.requests.length, 2); assert.equal(report.tabAttention.requests.length, 2);
  assert.ok(identityReads < 30, "Work depends on live identities, not accumulated history");
});

test("v2 live scope retires idle children and reactivates them without root completion", async t => {
  const f = await fixture(t), sdk = v2Fixture();
  sdk.sessions.set("ses-child", { id: "ses-child", parentID: "ses-a" });
  sdk.statuses.set("ses-child", "running"); f.disposers.push(f.plugin.setup(sdk.api));
  await until(() => f.reports.at(-1)?.complete && f.reports.at(-1).activeSessionIDs.includes("ses-child"));
  sdk.statuses.delete("ses-child"); sdk.emit("session.execution.succeeded", { sessionID: "ses-child" });
  await until(() => f.reports.at(-1)?.complete && !f.reports.at(-1).sessions.some(s => s.id === "ses-child"));
  sdk.statuses.set("ses-child", "running"); sdk.emit("session.execution.started", { sessionID: "ses-child" });
  await until(() => f.reports.at(-1)?.complete && f.reports.at(-1).activeSessionIDs.includes("ses-child"));
  assert.equal(f.reports.at(-1).activity, "working");
  assert.ok(f.reports.every(r => !r.outcome));
});

test("v2 live scope resolves nested active ancestry and ignores a foreign root", async t => {
  const f = await fixture(t), sdk = v2Fixture();
  for (const info of [{ id: "ses-parent", parentID: "ses-a" }, { id: "ses-child", parentID: "ses-parent" }, { id: "ses-foreign" }]) sdk.sessions.set(info.id, info);
  sdk.statuses.set("ses-child", "running"); sdk.statuses.set("ses-foreign", "running");
  f.disposers.push(f.plugin.setup(sdk.api)); await until(() => f.reports.at(-1)?.complete);
  assert.deepEqual(f.reports.at(-1).activeSessionIDs, ["ses-child"]);
  assert.deepEqual(new Set(f.reports.at(-1).sessions.map(s => s.id)), new Set(["ses-a", "ses-parent", "ses-child"]));
});

test("v2 live scope overflow recovers after the actually active set shrinks", async t => {
  const f = await fixture(t), sdk = v2Fixture();
  for (let i = 0; i < 129; i++) { const id = `ses-child-${i}`; sdk.sessions.set(id, { id, parentID: "ses-a" }); sdk.statuses.set(id, "running"); }
  f.disposers.push(f.plugin.setup(sdk.api)); await until(() => f.reports.some(r => !r.complete));
  sdk.statuses.clear(); sdk.statuses.set("ses-child-0", "running");
  await until(() => f.reports.at(-1)?.complete);
  assert.deepEqual(f.reports.at(-1).activeSessionIDs, ["ses-child-0"]);
  assert.equal(f.reports.at(-1).sessions.length, 2);
});

test("v2 live scope never admits a new child from a stale foreign UI cache", async t => {
  const f = await fixture(t), sdk = v2Fixture();
  sdk.sessions.set("ses-foreign", { id: "ses-foreign" });
  const get = sdk.api.data.session.get;
  sdk.api.data.session.get = id => id === "ses-foreign" ? { id, parentID: "ses-a" } : get(id);
  f.disposers.push(f.plugin.setup(sdk.api)); await until(() => f.reports.at(-1)?.complete);
  const first = f.reports.length;
  sdk.statuses.set("ses-foreign", "running"); sdk.emit("session.execution.started", { sessionID: "ses-foreign" });
  await pause(120);
  assert.ok(f.reports.slice(first).every(r => !r.complete || !r.activeSessionIDs.includes("ses-foreign")));
  assert.equal(f.reports.at(-1).activity, "idle");
});

test("v2 live scope child turnover cannot exhaust root replay protection", async t => {
  const f = await fixture(t), sdk = v2Fixture(); f.disposers.push(f.plugin.setup(sdk.api));
  await until(() => f.reports.at(-1)?.complete);
  const start = sdk.emit("session.execution.started", { sessionID: "ses-a" });
  const finish = sdk.emit("session.execution.succeeded", { sessionID: "ses-a" });
  await until(() => f.reports.at(-1)?.outcome?.id === `v2:event:${finish.id}`);
  for (let i = 0; i < 140; i++) {
    const id = `ses-turnover-${i}`; sdk.sessions.set(id, { id, parentID: "ses-a" }); sdk.statuses.set(id, "running");
    sdk.emit("session.execution.started", { sessionID: id });
    await until(() => f.reports.at(-1)?.complete && f.reports.at(-1).activeSessionIDs.includes(id));
    sdk.statuses.delete(id); sdk.emit("session.execution.succeeded", { sessionID: id });
    await until(() => f.reports.at(-1)?.complete && !f.reports.at(-1).sessions.some(s => s.id === id));
  }
  sdk.deliver(start); sdk.deliver(finish); await pause(50);
  assert.equal(f.reports.at(-1).complete, true);
  assert.equal(f.reports.at(-1).activity, "idle");
  assert.ok(f.reports.at(-1).sessions.length <= 2);
});

test("v2 upstream connectivity is independent of snapshot completeness and local heartbeats", async t => {
  let now = 1000;
  const f = await fixture(t, { now: () => now }), sdk = v2Fixture({ live: false });
  sdk.api.client.form.list = async () => undefined;
  f.disposers.push(f.plugin.setup(sdk.api)); await until(() => f.reports.length > 0);
  assert.equal(f.reports.at(-1).upstreamConnected, false);
  sdk.activity(); await until(() => f.reports.at(-1)?.upstreamConnected === true);
  assert.equal(f.reports.at(-1).complete, false);
  sdk.api.client.form.list = async () => ({ data: [] }); now += 501;
  await until(() => f.reports.at(-1)?.complete);
  now += 45001; await until(() => f.reports.at(-1)?.upstreamConnected === false);
  assert.equal(f.reports.at(-1).complete, false);
});

test("v2 2.2.0 reports native pending permission and explicit completion", async t => {
  const f = await fixture(t), sdk = v2Fixture();
  sdk.api.app.version = "2.2.0";
  f.disposers.push(f.plugin.setup(sdk.api));
  await until(() => f.reports.at(-1)?.complete && f.reports.at(-1)?.rootSessionID === "ses-a");
  assert.equal(f.reports.at(-1).providerVersion, "2.2.0");
  sdk.emit("session.execution.started", { sessionID: "ses-a" });
  await until(() => f.reports.at(-1)?.activity === "working");
  sdk.emit("permission.asked", { sessionID: "ses-a", id: "permission220" });
  await until(() => f.reports.at(-1)?.activity === "waitingForInput");
  assert.deepEqual(f.reports.at(-1).requests, [{ id: "permission220", kind: "permission", sessionID: "ses-a" }]);
  sdk.emit("permission.replied", { sessionID: "ses-a", requestID: "permission220" });
  const finish = sdk.emit("session.execution.succeeded", { sessionID: "ses-a" });
  await until(() => f.reports.at(-1)?.outcome?.id === `v2:event:${finish.id}`);
  assert.equal(f.reports.at(-1).outcome.status, "completed");
  assert.deepEqual(f.reports.at(-1).requests, []);
});

test("v2 public sequence skips internal title accounting without losing completion", async t => {
  const f = await fixture(t), sdk = v2Fixture();
  sdk.api.app.version = "2.2.0";
  f.disposers.push(f.plugin.setup(sdk.api));
  await until(() => f.reports.at(-1)?.complete);
  sdk.emit("session.execution.started", { sessionID: "ses-a" });
  await until(() => f.reports.at(-1)?.activity === "working");
  const begin = f.reports.length;
  // Native usage.recorded consumes seq 2 but is excluded from the public feed.
  sdk.emit("session.renamed", { sessionID: "ses-a", title: "Fixture title" },
    { durable: { aggregateID: "ses-a", seq: 3, version: 1 } });
  const finish = sdk.emit("session.execution.succeeded", { sessionID: "ses-a" },
    { durable: { aggregateID: "ses-a", seq: 4, version: 1 } });
  await until(() => f.reports.at(-1)?.outcome?.id === `v2:event:${finish.id}`);
  assert.ok(f.reports.slice(begin).every(report => report.complete));
  assert.equal(f.reports.at(-1).outcome.status, "completed");
});

test("v2 new conversation hydration is not an upstream monitoring gap", async t => {
  const f = await fixture(t), sdk = v2Fixture();
  sdk.select(undefined);
  f.disposers.push(f.plugin.setup(sdk.api));
  await until(() => f.reports.at(-1)?.complete);
  const begin = f.reports.length;
  let release;
  const get = sdk.api.client.session.get;
  sdk.api.client.session.get = input => new Promise(resolve => { release = () => resolve(get(input)); });
  sdk.select("ses-a");
  await until(() => !!release);
  await pause(30);
  assert.ok(f.reports.slice(begin).every(report => report.complete), "selection verification must not publish a false transport gap");
  release();
  await until(() => f.reports.at(-1)?.complete && f.reports.at(-1)?.rootSessionID === "ses-a");
});

test("v2 first turn observed during ancestry verification survives attribution", async t => {
  const f = await fixture(t), sdk = v2Fixture();
  sdk.select(undefined);
  f.disposers.push(f.plugin.setup(sdk.api));
  await until(() => f.reports.at(-1)?.complete);
  let release;
  const get = sdk.api.client.session.get;
  sdk.api.client.session.get = input => new Promise(resolve => { release = () => resolve(get(input)); });
  sdk.select("ses-a");
  const start = sdk.emit("session.execution.started", { sessionID: "ses-a" });
  await until(() => !!release);
  const finish = sdk.emit("session.execution.succeeded", { sessionID: "ses-a" });
  await pause(30);
  assert.ok(f.reports.every(report => !report.outcome), "an unverified ancestry must not authorize a result");
  release();
  await until(() => f.reports.at(-1)?.outcome?.id === `v2:event:${finish.id}`);
  assert.equal(f.reports.at(-1).turnID, `v2:execution:${start.id}`);
  assert.equal(f.reports.at(-1).outcome.status, "completed");
  assert.equal(f.reports.at(-1).complete, true);
});

test("v2 an unsupported deferred execution cannot authorize completion", async t => {
  const f = await fixture(t), sdk = v2Fixture();
  sdk.select(undefined);
  f.disposers.push(f.plugin.setup(sdk.api));
  await until(() => f.reports.at(-1)?.complete);
  let release;
  const get = sdk.api.client.session.get;
  sdk.api.client.session.get = input => new Promise(resolve => { release = () => resolve(get(input)); });
  sdk.select("ses-a");
  sdk.emit("session.execution.started", { sessionID: "ses-a" });
  await until(() => !!release);
  sdk.emit("session.execution.succeeded", { sessionID: "ses-a" }, { durable: { aggregateID: "ses-a", seq: 9, version: 99 } });
  await pause(30);
  sdk.api.client.session.get = get;
  release();
  await until(() => f.reports.at(-1)?.complete && f.reports.at(-1)?.rootSessionID === "ses-a");
  assert.ok(f.reports.every(report => !report.outcome));
});

test("v2 stream loss discards a first turn awaiting ancestry", async t => {
  const f = await fixture(t), sdk = v2Fixture();
  sdk.select(undefined);
  f.disposers.push(f.plugin.setup(sdk.api));
  await until(() => f.reports.at(-1)?.complete);
  let release;
  const get = sdk.api.client.session.get;
  sdk.api.client.session.get = input => new Promise(resolve => { release = () => resolve(get(input)); });
  sdk.select("ses-a");
  const start = sdk.emit("session.execution.started", { sessionID: "ses-a" });
  await until(() => !!release);
  const finish = sdk.emit("session.execution.succeeded", { sessionID: "ses-a" });
  await pause(30);
  const begin = f.reports.length;
  sdk.api.client.session.get = get;
  sdk.deliver({ error: true });
  await until(() => f.reports.slice(begin).some(report => !report.complete));
  release();
  await until(() => f.reports.at(-1)?.complete && f.reports.at(-1)?.rootSessionID === "ses-a");
  sdk.deliver(start); sdk.deliver(finish);
  await pause(50);
  assert.ok(f.reports.every(report => !report.outcome));
});

test("v2 changing selections discards the first selection's deferred turn", async t => {
  const f = await fixture(t), sdk = v2Fixture();
  sdk.sessions.set("ses-b", { id: "ses-b" });
  sdk.select(undefined);
  f.disposers.push(f.plugin.setup(sdk.api));
  await until(() => f.reports.at(-1)?.complete);
  let release;
  const get = sdk.api.client.session.get;
  sdk.api.client.session.get = input => new Promise(resolve => { release = () => resolve(get(input)); });
  sdk.select("ses-a");
  sdk.emit("session.execution.started", { sessionID: "ses-a" });
  await until(() => !!release);
  sdk.api.client.session.get = get;
  sdk.select("ses-b");
  await until(() => f.reports.at(-1)?.complete && f.reports.at(-1)?.rootSessionID === "ses-b");
  sdk.select("ses-a");
  await until(() => f.reports.at(-1)?.complete && f.reports.at(-1)?.rootSessionID === "ses-a");
  release();
  sdk.emit("session.execution.succeeded", { sessionID: "ses-a" });
  await pause(50);
  assert.ok(f.reports.every(report => !report.outcome));
});

test("v2 an unobserved start cannot be reconstructed from a deferred conclusion", async t => {
  const f = await fixture(t), sdk = v2Fixture();
  sdk.select(undefined);
  f.disposers.push(f.plugin.setup(sdk.api));
  await until(() => f.reports.at(-1)?.complete);
  let release;
  const get = sdk.api.client.session.get;
  sdk.api.client.session.get = input => new Promise(resolve => { release = () => resolve(get(input)); });
  sdk.select("ses-a");
  sdk.emit("session.execution.succeeded", { sessionID: "ses-a" });
  await until(() => !!release);
  release();
  await until(() => f.reports.at(-1)?.complete && f.reports.at(-1)?.rootSessionID === "ses-a");
  assert.ok(f.reports.every(report => !report.outcome));
});

test("v2 ephemeral deltas cannot exhaust deferred structural evidence", async t => {
  const f = await fixture(t), sdk = v2Fixture();
  sdk.select(undefined);
  f.disposers.push(f.plugin.setup(sdk.api));
  await until(() => f.reports.at(-1)?.complete);
  let release;
  const get = sdk.api.client.session.get;
  sdk.api.client.session.get = input => new Promise(resolve => { release = () => resolve(get(input)); });
  sdk.select("ses-a");
  sdk.emit("session.execution.started", { sessionID: "ses-a" });
  await until(() => !!release);
  for (let i = 0; i < 600; i++) {
    for (const type of ["session.text.delta", "session.reasoning.delta", "session.usage.updated", "session.compaction.delta"]) {
      sdk.emit(type, { sessionID: "ses-a", text: "fixture" });
    }
  }
  const finish = sdk.emit("session.execution.succeeded", { sessionID: "ses-a" });
  await pause(30);
  release();
  await until(() => f.reports.at(-1)?.outcome?.id === `v2:event:${finish.id}`);
  assert.equal(f.reports.at(-1).complete, true);
});

test("v2 a deferred event overflow fails closed without accepting foreign traffic", async t => {
  const f = await fixture(t), sdk = v2Fixture();
  sdk.select(undefined);
  f.disposers.push(f.plugin.setup(sdk.api));
  await until(() => f.reports.at(-1)?.complete);
  let release;
  const get = sdk.api.client.session.get;
  sdk.api.client.session.get = input => new Promise(resolve => { release = () => resolve(get(input)); });
  sdk.select("ses-a");
  const start = sdk.emit("session.execution.started", { sessionID: "ses-a" });
  await until(() => !!release);
  for (let i = 0; i < 600; i++) sdk.emit("session.renamed", { sessionID: "ses-foreign" });
  const finish = sdk.emit("session.execution.succeeded", { sessionID: "ses-a" });
  await pause(30);
  release();
  await until(() => f.reports.at(-1)?.outcome?.id === `v2:event:${finish.id}`);
  assert.equal(f.reports.at(-1).turnID, `v2:execution:${start.id}`);
  sdk.select(undefined);
  await until(() => !f.reports.at(-1)?.rootSessionID && f.reports.at(-1)?.complete);
  release = undefined;
  sdk.select("ses-a");
  await until(() => !!release);
  for (let i = 0; i < 513; i++) sdk.emit("session.renamed", { sessionID: "ses-a" });
  await until(() => !f.reports.at(-1)?.complete);
  sdk.api.client.session.get = get;
  release();
  await pause(50);
  assert.equal(f.reports.at(-1).complete, false);
  assert.equal(f.reports.at(-1).outcome, undefined);
});

test("v2 a missing family member prevents authoritative idle until it hydrates", async t => {
  const f = await fixture(t), sdk = v2Fixture();
  sdk.family.add("ses-child"); sdk.statuses.set("ses-child", "running");
  f.disposers.push(f.plugin.setup(sdk.api));
  await until(() => f.reports.length > 0);
  assert.ok(f.reports.every(r => !r.complete));
  sdk.sessions.set("ses-child", { id: "ses-child", parentID: "ses-a" });
  await until(() => f.reports.at(-1)?.complete && f.reports.at(-1)?.activity === "working");
});

test("v2 later discovered children hydrate status without overwriting execution events", async t => {
  const f = await fixture(t), sdk = v2Fixture();
  f.disposers.push(f.plugin.setup(sdk.api));
  await until(() => f.reports.some(r => r.complete));
  sdk.family.add("ses-child"); sdk.sessions.set("ses-child", { id: "ses-child", parentID: "ses-a" });
  sdk.statuses.set("ses-child", "running");
  await until(() => f.reports.at(-1)?.activity === "working");
  sdk.emit("session.execution.succeeded", { sessionID: "ses-child" });
  await until(() => f.reports.at(-1)?.activity === "idle");
  await pause(80);
  assert.equal(f.reports.at(-1).activity, "idle", "stale running cache cannot resurrect a concluded child");
});

test("v1 ancestry is retried after a transient session lookup failure", async t => {
  const f = await fixture(t), sdk = v1();
  delete sdk.status["ses-child"]; sdk.api.state.session.get = () => undefined;
  let calls = 0;
  sdk.api.client.session.get = async ({ sessionID }) => {
    if (++calls === 1) throw new Error("temporary outage");
    return { data: { id: sessionID } };
  };
  f.plugin.tui(sdk.api); f.disposers.push(sdk.dispose);
  await until(() => calls > 1 && f.reports.at(-1)?.complete);
  assert.equal(f.reports.at(-1).activity, "working");
});

test("v1 unrelated metadata, activity and requests cannot exhaust the selected scope", async t => {
  const f = await fixture(t), sdk = v1();
  f.plugin.tui(sdk.api); f.disposers.push(sdk.dispose);
  await until(() => f.reports.some(r => r.complete));
  const start = f.reports.length;
  for (let i = 0; i < 129; i++) {
    const id = `ses-other-${i}`; sdk.sessions.set(id, { id });
    sdk.emit("session.created", { info: { id } });
    sdk.emit("session.status", { sessionID: id, status: { type: "busy" } });
    sdk.emit("permission.asked", { id: `p-${i}`, sessionID: id });
  }
  await pause(100);
  assert.ok(f.reports.slice(start).every(r => r.complete));
  assert.equal(f.reports.at(-1).activity, "working");
  assert.deepEqual(f.reports.at(-1).requests, []);
  assert.equal(f.reports.at(-1).sessions.length, 2);
});

test("v1 a fresh bounded snapshot can recover an owned-scope overflow", async t => {
  const f = await fixture(t), sdk = v1();
  f.plugin.tui(sdk.api); f.disposers.push(sdk.dispose);
  await until(() => f.reports.some(r => r.complete));
  for (let i = 0; i < 129; i++) {
    const id = `ses-child-${i}`, info = { id, parentID: "ses-a" }; sdk.sessions.set(id, info);
    sdk.emit("session.created", { info });
  }
  await until(() => f.reports.some(r => !r.complete));
  const generation = f.reports.at(-1).selectionGeneration;
  await until(() => f.reports.at(-1)?.complete && f.reports.at(-1)?.selectionGeneration > generation);
  assert.equal(f.reports.at(-1).activity, "working");
});

test("v2 native hydration, durable identities and replay survive A B A", async t => {
  const f = await fixture(t), sdk = v2Fixture();
  sdk.sessions.set("ses-b", { id: "ses-b" });
  f.disposers.push(f.plugin.setup(sdk.api));
  await until(() => f.reports.at(-1)?.complete);
  const start = sdk.emit("session.execution.started", { sessionID: "ses-a" });
  await until(() => f.reports.at(-1)?.turnID === `v2:execution:${start.id}`);
  const finish = sdk.emit("session.execution.succeeded", { sessionID: "ses-a" });
  await until(() => f.reports.at(-1)?.outcome?.id === `v2:event:${finish.id}`);
  sdk.deliver(finish); await pause(30);
  assert.equal(f.reports.at(-1).revision, 2); assert.equal(f.reports.at(-1).providerVersion, "2.1.4");
  sdk.select("ses-b"); await until(() => f.reports.at(-1)?.rootSessionID === "ses-b");
  sdk.select("ses-a"); await until(() => f.reports.at(-1)?.rootSessionID === "ses-a");
  sdk.deliver(start); sdk.deliver(finish); await pause(50);
  assert.equal(f.reports.at(-1).outcome, undefined);
});

test("v2 local heartbeats cannot renew upstream freshness or cached connected proof", async t => {
  let now = 1000;
  const f = await fixture(t, { now: () => now }), sdk = v2Fixture({ live: false });
  f.disposers.push(f.plugin.setup(sdk.api));
  await until(() => f.reports.length > 0); assert.equal(f.reports.at(-1).complete, false);
  sdk.activity(); await until(() => f.reports.at(-1)?.complete);
  for (let i = 0; i < 3; i++) { now += 15000; sdk.activity(); await pause(20); assert.equal(f.reports.at(-1).complete, true); }
  now += 45001; await until(() => f.reports.at(-1)?.complete === false);
  assert.ok(f.reports.every(r => !r.outcome));
});

// B #99 quiet-resume discriminator. The 2.2.7 shared SSE client replays its cached
// server.connected frame to a late plugin subscriber without firing onActivity, so a
// resumed but quiet TUI must seed liveness from the server registration time encoded
// in that frame's ascending ID. The seed is bounded by the same 45-second freshness
// window: a stale cached frame is rejected and still waits for a real byte. Without
// the recent-registration seed the replacement stays at revision 2 past the Host's
// 10-second tab-control wait, which is the failing two-tab replacement.
test("v2 quiet resume seeds only a recent authenticated registration", async t => {
  // A truncated prefix still parses as a recent clock value; the exact pinned
  // Event.ID form must reject it so no liveness is claimed without a real byte.
  const truncated = "evt_" + (Date.now() % 2 ** 36).toString(16).padStart(9, "0");
  for (const { connectedAge = null, connectedID = null, fresh } of [
    { connectedAge: 0, fresh: true }, { connectedAge: 60000, fresh: false }, { connectedID: truncated, fresh: false },
  ]) {
    const f = await nativeFixture(t, undefined, { live: false, connectedAge, connectedID }), { sdk } = f;
    sdk.api.app.version = "2.2.7"; sdk.tabs.splice(1); f.start();
    if (fresh) {
      await until(() => f.reports.at(-1)?.revision === 3 && f.reports.at(-1)?.complete &&
        f.reports.at(-1)?.nativeTabs?.complete && f.reports.at(-1)?.tabAttention?.complete);
      assert.equal(f.reports.at(-1).upstreamConnected, true);
      assert.deepEqual(f.reports.at(-1).nativeTabs.tabs.map(t => t.sessionID), ["ses-a"]);
      // The Host's two-tab replacement sequence must confirm on the seeded lease alone.
      const open = tabCommand(f, { type: "open", sessionID: "ses-b" });
      await until(() => receipt(f, open)?.disposition === "confirmed");
      assert.deepEqual(f.reports.at(-1).nativeTabs.tabs.map(t => t.sessionID), ["ses-a", "ses-b"]);
      const select = tabCommand(f, { type: "select", sessionID: "ses-a" });
      await until(() => receipt(f, select)?.disposition === "confirmed");
    } else {
      await pause(150);
      assert.ok(f.reports.every(r => !r.complete && !r.upstreamConnected), "a stale or truncated registration is not liveness");
      sdk.activity();
      await until(() => f.reports.at(-1)?.complete && f.reports.at(-1)?.nativeTabs?.complete);
    }
  }
});

test("v2 rejects inherited PID, unknown API and unverified versions", async t => {
  for (const mutate of [api => { api.app.version = "2.1.5"; }, api => { delete api.client.session.active; }]) {
    const f = await fixture(t), sdk = v2Fixture(); mutate(sdk.api);
    f.disposers.push(f.plugin.setup(sdk.api)); await until(() => f.reports.length > 0);
    assert.ok(f.reports.every(r => !r.complete));
  }
  const f = await fixture(t, { ownerPID: process.pid + 1 }), sdk = v2Fixture();
  f.disposers.push(f.plugin.setup(sdk.api)); await pause(50);
  assert.equal(f.reports.length, 0, "a descendant cannot publish monitoring loss under the parent identity");
  assert.equal(sdk.subscribers.size, 0);
});

for (const version of ["2.3.0-rc.1", "2.3.0+build.7", "2.4.0-rc.1", "2.4.0+build.7", "2.5.0"]) test(`v2 rejects unstable or unsupported ${version} native tabs`, async t => {
  const f = await fixture(t), sdk = v2Fixture(); sdk.api.app.version = version;
  f.disposers.push(f.plugin.setup(sdk.api)); await until(() => f.reports.length > 0);
  assert.ok(f.reports.every(r => r.revision === 2 && r.complete === false && r.providerVersion === version &&
    !r.nativeTabs && !r.tabAttention));
});

test("v2 stale cursors and unsupported envelopes cannot conclude a cached execution", async t => {
  const f = await fixture(t), sdk = v2Fixture(); f.disposers.push(f.plugin.setup(sdk.api));
  await until(() => f.reports.at(-1)?.complete);
  sdk.emit("session.execution.started", { sessionID: "ses-a" }); await until(() => f.reports.at(-1)?.activity === "working");
  sdk.emit("session.execution.succeeded", { sessionID: "ses-a" }, { durable: { aggregateID: "ses-a", seq: 1, version: 1 } });
  await pause(100); assert.ok(f.reports.every(r => !r.outcome));
  sdk.emit("session.execution.started", { sessionID: "ses-a" }, { durable: { aggregateID: "ses-a", seq: 10, version: 99 } });
  await pause(50); assert.ok(f.reports.every(r => !r.outcome));
});

test("v2 sync merges late request snapshots and ignores stale selection work", async t => {
  const f = await fixture(t), sdk = v2Fixture(); let release;
  sdk.permissions.set("ses-a", [{ id: "old", sessionID: "ses-a" }]);
  sdk.api.client.permission.request.list = () => new Promise(resolve => { release = () => resolve({ data: [{ id: "old", sessionID: "ses-a" }] }); });
  f.disposers.push(f.plugin.setup(sdk.api)); await until(() => !!release);
  sdk.emit("permission.replied", { requestID: "old", sessionID: "ses-a" });
  release(); await until(() => f.reports.at(-1)?.complete);
  assert.deepEqual(f.reports.at(-1).requests, []);
});

test("v2 recovered freshness rehydrates stale activity before authority", async t => {
  let now = 1000;
  const f = await fixture(t, { now: () => now }), sdk = v2Fixture();
  f.disposers.push(f.plugin.setup(sdk.api)); await until(() => f.reports.at(-1)?.complete);
  sdk.emit("session.execution.started", { sessionID: "ses-a" }); await until(() => f.reports.at(-1)?.activity === "working");
  now += 45001; await until(() => f.reports.at(-1)?.complete === false);
  sdk.activity(); await until(() => f.reports.at(-1)?.complete && f.reports.at(-1)?.activity === "idle");
  assert.ok(f.reports.every(r => !r.outcome));
});

test("v2 an upstream failure discards stale activity overrides", async t => {
  const f = await fixture(t), sdk = v2Fixture();
  f.disposers.push(f.plugin.setup(sdk.api)); await until(() => f.reports.at(-1)?.complete);
  sdk.emit("session.execution.started", { sessionID: "ses-a" }); await until(() => f.reports.at(-1)?.activity === "working");
  sdk.deliver({ error: true });
  await until(() => !f.reports.at(-1)?.complete);
  await until(() => f.reports.at(-1)?.complete && f.reports.at(-1)?.activity === "idle");
  assert.ok(f.reports.every(r => !r.outcome));
});

test("v2 stream loss and reconnect preserve replay protection and cancel on dispose", async t => {
  const f = await fixture(t), sdk = v2Fixture(); const dispose = f.plugin.setup(sdk.api); f.disposers.push(dispose);
  await until(() => f.reports.at(-1)?.complete);
  const start = sdk.emit("session.execution.started", { sessionID: "ses-a" });
  await until(() => f.reports.at(-1)?.activity === "working");
  const finish = sdk.emit("session.execution.succeeded", { sessionID: "ses-a" });
  await until(() => f.reports.at(-1)?.outcome);
  sdk.deliver({ error: true }); await until(() => !f.reports.at(-1)?.complete);
  await until(() => f.reports.at(-1)?.complete && !f.reports.at(-1)?.outcome);
  sdk.deliver(start); sdk.deliver(finish); await pause(50);
  assert.equal(f.reports.at(-1).outcome, undefined);
  dispose(); await until(() => sdk.subscribers.size === 0);
});

test("v2 retry and interruption reasons retain explicit result semantics", async t => {
  for (const reason of ["user", "shutdown", "superseded", "inactivity", "future-reason"]) {
    const f = await fixture(t), sdk = v2Fixture(); f.disposers.push(f.plugin.setup(sdk.api));
    await until(() => f.reports.at(-1)?.complete);
    sdk.emit("session.execution.started", { sessionID: "ses-a" });
    sdk.emit("session.retry.scheduled", { sessionID: "ses-a", assistantMessageID: "msg_fixture", attempt: 1, at: Date.now(), error: { _tag: "UnknownError", message: "fixture" } });
    await until(() => f.reports.at(-1)?.activity === "retrying");
    sdk.emit("session.step.started", { sessionID: "ses-a", assistantMessageID: "msg_fixture", agent: "build", model: { providerID: "fixture", model: "model" }, started: Date.now() });
    await until(() => f.reports.at(-1)?.activity === "working");
    sdk.emit("session.execution.interrupted", { sessionID: "ses-a", reason });
    await until(() => f.reports.at(-1)?.activity === "idle");
    assert.equal(f.reports.at(-1).outcome?.status, reason === "user" ? "cancelled" : undefined);
  }
});

test("v2 replay exhaustion fails closed for the invocation", async t => {
  const f = await fixture(t), sdk = v2Fixture(); f.disposers.push(f.plugin.setup(sdk.api));
  await until(() => f.reports.at(-1)?.complete);
  for (let i = 0; i < 513; i++) sdk.emit("session.execution.started", { sessionID: "ses-a" });
  await until(() => f.reports.at(-1)?.complete === false);
  sdk.emit("session.execution.started", { sessionID: "ses-a" }); sdk.emit("session.execution.succeeded", { sessionID: "ses-a" });
  sdk.activity(); await pause(100);
  assert.equal(f.reports.at(-1).complete, false); assert.ok(f.reports.every(r => !r.outcome));
});

test("v2 undefined request caches cannot publish idle authority", async t => {
  const f = await fixture(t), sdk = v2Fixture(); sdk.api.client.form.list = async () => undefined;
  f.disposers.push(f.plugin.setup(sdk.api)); await until(() => f.reports.length > 0); await pause(40);
  assert.ok(f.reports.every(r => !r.complete));
  sdk.api.client.form.list = async () => ({ data: [] }); await until(() => f.reports.at(-1)?.complete);
});

test("v2 selection generations cancel the first A hydration", async t => {
  const f = await fixture(t), sdk = v2Fixture(); let release, calls = 0;
  sdk.sessions.set("ses-b", { id: "ses-b" });
  const get = sdk.api.client.session.get;
  sdk.api.client.session.get = ({ sessionID }) => sessionID === "ses-a" && ++calls === 1 ?
    new Promise(resolve => { release = () => resolve({ id: sessionID, location: { directory: "/fixture" } }); }) : get({ sessionID });
  f.disposers.push(f.plugin.setup(sdk.api)); await until(() => !!release);
  sdk.select("ses-b"); await until(() => f.reports.at(-1)?.rootSessionID === "ses-b");
  sdk.select("ses-a"); await until(() => f.reports.at(-1)?.rootSessionID === "ses-a" && f.reports.at(-1)?.complete);
  release(); await pause(50); assert.equal(f.reports.at(-1).activity, "idle"); assert.ok(f.reports.at(-1).complete);
});

test("v2 malformed parent identities cannot establish a root", async t => {
  for (const parentID of ["", false, 0, {}]) {
    const f = await fixture(t), sdk = v2Fixture(); sdk.sessions.set("ses-a", { id: "ses-a", parentID });
    f.disposers.push(f.plugin.setup(sdk.api)); await until(() => f.reports.length > 0); await pause(30);
    assert.ok(f.reports.every(r => !r.complete), "an invalid parent cannot be treated as no parent");
  }
});


test("v2 ephemeral root requests do not create durable sequence gaps", async t => {
  const f = await fixture(t), sdk = v2Fixture(); f.disposers.push(f.plugin.setup(sdk.api));
  await until(() => f.reports.at(-1)?.complete);
  sdk.emit("session.execution.started", { sessionID: "ses-a" });
  sdk.emit("permission.asked", { id: "p", sessionID: "ses-a" });
  sdk.emit("session.execution.succeeded", { sessionID: "ses-a" });
  await until(() => f.reports.at(-1)?.outcome?.status === "completed");
  assert.equal(f.reports.at(-1).activity, "waitingForInput");
  sdk.emit("permission.replied", { requestID: "p", sessionID: "ses-a" });
  await until(() => f.reports.at(-1)?.activity === "idle");
  assert.equal(f.reports.at(-1).outcome?.status, "completed");
});

// Native data.session reads are memoized UI projections, not snapshot barriers.
test("v2 waits for fresh active state and discovers children absent from UI caches", async t => {
  const f = await fixture(t), sdk = v2Fixture(); let release;
  sdk.sessions.set("ses-unloaded", { id: "ses-unloaded", parentID: "ses-a" });
  sdk.forms.set("ses-unloaded", [{ id: "pending", sessionID: "ses-unloaded" }]);
  sdk.api.data.session.get = id => id === "ses-a" ? { id } : undefined;
  sdk.api.client.session.active = () => new Promise(resolve => { release = resolve; });
  f.disposers.push(f.plugin.setup(sdk.api));
  await pause(80); assert.ok(f.reports.every(r => !r.complete));
  assert.equal(typeof release, "function", "fresh native active read must be awaited");
  release({ "ses-a": { type: "running" } });
  await until(() => f.reports.at(-1)?.complete);
  assert.equal(f.reports.at(-1).activity, "waitingForInput");
  assert.deepEqual(f.reports.at(-1).activeSessionIDs, ["ses-a"]);
  assert.equal(f.reports.at(-1).requests[0].sessionID, "ses-unloaded");
});

test("v2 reconnect replaces memoized request caches with fresh native reads", async t => {
  const f = await fixture(t), sdk = v2Fixture();
  sdk.permissions.set("ses-a", [{ id: "old", sessionID: "ses-a" }]);
  sdk.api.data.session.permission.list = () => [{ id: "old", sessionID: "ses-a" }];
  f.disposers.push(f.plugin.setup(sdk.api));
  await until(() => f.reports.at(-1)?.requests?.length === 1);
  sdk.permissions.clear(); for (const state of sdk.subscribers) { state.queue.push({ end: true }); state.wake(); }
  await until(() => f.reports.at(-1)?.complete === false);
  await until(() => f.reports.at(-1)?.complete && f.reports.at(-1)?.requests.length === 0);
  assert.ok(f.reports.every(r => !r.outcome));
});

test("v2 dummy routes cannot bind and independent bridges keep separate histories", async t => {
  const invalid = await fixture(t), dummy = v2Fixture(); dummy.select("dummy");
  invalid.disposers.push(invalid.plugin.setup(dummy.api));
  await until(() => invalid.reports.length > 0); await pause(30);
  assert.ok(invalid.reports.every(r => !r.complete && !r.rootSessionID && !r.outcome));
  const a = await fixture(t), b = await fixture(t), first = v2Fixture(), second = v2Fixture();
  a.disposers.push(a.plugin.setup(first.api)); b.disposers.push(b.plugin.setup(second.api));
  await until(() => a.reports.at(-1)?.complete && b.reports.at(-1)?.complete);
  first.emit("session.execution.started", { sessionID: "ses-a" }); second.emit("session.execution.started", { sessionID: "ses-a" });
  await until(() => a.reports.at(-1)?.activity === "working" && b.reports.at(-1)?.activity === "working");
  first.emit("session.execution.succeeded", { sessionID: "ses-a" });
  await until(() => a.reports.at(-1)?.outcome?.status === "completed");
  assert.equal(b.reports.at(-1).activity, "working"); assert.equal(b.reports.at(-1).outcome, undefined);
});

test("v2 live scope verifies exact active ancestry instead of historical page cursors", async t => {
  for (const missing of [false, true]) {
    const f = await fixture(t), sdk = v2Fixture();
    sdk.api.client.session.list = async () => { throw new Error("Historical pagination is outside the live scope"); };
    sdk.sessions.set("ses-second", { id: "ses-second", parentID: missing ? "ses-missing" : "ses-a" });
    sdk.statuses.set("ses-second", "running"); f.disposers.push(f.plugin.setup(sdk.api));
    if (missing) { await until(() => f.reports.length > 0); await pause(40); assert.ok(f.reports.every(r => !r.complete)); }
    else { await until(() => f.reports.at(-1)?.complete); assert.deepEqual(f.reports.at(-1).activeSessionIDs, ["ses-second"]); }
  }
});

async function controlFixture(t, f, { welcome = true, bridgeID = f.options.bridgeID } = {}) {
  const messages = [], peers = new Set(); let connections = 0;
  const frame = (type, body) => {
    const payload = Buffer.from(JSON.stringify({ revision: 1, type, body }));
    const header = Buffer.alloc(4); header.writeUInt32BE(payload.length); return Buffer.concat([header, payload]);
  };
  const server = net.createServer(peer => {
    connections++; peers.add(peer); peer.on("close", () => peers.delete(peer)); peer.on("error", () => {});
    let bytes = Buffer.alloc(0);
    peer.on("data", chunk => {
      bytes = Buffer.concat([bytes, chunk]);
      while (bytes.length >= 4 && bytes.length >= bytes.readUInt32BE(0) + 4) {
        const size = bytes.readUInt32BE(0); assert.ok(size <= 4096);
        const message = JSON.parse(bytes.subarray(4, size + 4)); bytes = bytes.subarray(size + 4);
        messages.push(message);
        if (message.type === "hello" && welcome) peer.write(frame("welcome", {
          bridgeID, reportRevision: 3, openCodeTabAttentionRevision: 1, openCodeNativeTabsRevision: 1 }));
      }
    });
  });
  await new Promise(resolve => server.listen(f.options.controlSocket, resolve));
  t.after(async () => { for (const peer of peers) peer.destroy(); await new Promise(resolve => server.close(resolve)); });
  return { messages, peers, frame, get connections() { return connections; }, send: (type, body) => {
    for (const peer of peers) peer.write(frame(type, body));
  } };
}

test("v2 control wrong launch rejected", async t => {
  const f = await fixture(t), sdk = v2Fixture(); sdk.api.app.version = "2.2.0";
  const control = await controlFixture(t, f, { bridgeID: "00000000-0000-0000-0000-000000000099" });
  f.disposers.push(f.plugin.setup(sdk.api));
  await until(() => control.messages.length > 0 && f.reports.some(r => r.complete));
  assert.equal(control.messages[0].type, "hello");
  assert.equal(control.messages[0].body.ownerPID, process.pid);
  assert.ok(f.reports.every(r => r.revision === 2 && !r.nativeTabs && !r.tabAttention));
});

test("v2 control old Host keeps revision 2", async t => {
  const f = await fixture(t), sdk = v2Fixture(); sdk.api.app.version = "2.2.0";
  const control = await controlFixture(t, f, { welcome: false });
  f.disposers.push(f.plugin.setup(sdk.api));
  await until(() => control.messages.length === 1 && f.reports.some(r => r.complete));
  assert.ok(f.reports.every(r => r.revision === 2 && !r.nativeTabs && !r.tabAttention));
});

test("v2 control disconnect preserves selected status", async t => {
  const f = await fixture(t), sdk = v2Fixture(); sdk.api.app.version = "2.2.0";
  const control = await controlFixture(t, f);
  f.disposers.push(f.plugin.setup(sdk.api));
  await until(() => control.messages.length === 1 && f.reports.some(r => r.complete));
  await pause(120); assert.equal(control.connections, 1, "one healthy lifetime peer");
  for (const peer of control.peers) peer.destroy();
  sdk.emit("session.execution.started", { sessionID: "ses-a" });
  await until(() => f.reports.at(-1)?.activity === "working");
  assert.equal(f.reports.at(-1).selectedSessionID, "ses-a");
});

test("v2 control dispose restores and closes peer", async t => {
  const f = await fixture(t), sdk = v2Fixture(); sdk.api.app.version = "2.2.0";
  const control = await controlFixture(t, f);
  const dispose = f.plugin.setup(sdk.api); f.disposers.push(dispose);
  await until(() => control.messages.length === 1 && control.peers.size === 1);
  dispose(); await until(() => control.peers.size === 0);
  const count = control.connections; await pause(100); assert.equal(control.connections, count);
});

function nativeV2({ live = true, connectedAge = null, connectedID = null } = {}) {
  const sdk = v2Fixture({ live, connectedAge, connectedID }); sdk.api.app.version = "2.2.0";
  const memory = new Map(); sdk.api.storage = { memory(key, { initial }) {
    if (!memory.has(key)) memory.set(key, structuredClone(initial));
    const value = memory.get(key); return [value, mutation => mutation(value)];
  } };
  for (const id of ["ses-b", "ses-c"]) sdk.sessions.set(id, { id });
  let selected = "ses-a", enabled = true;
  const tabs = ["ses-a", "ses-b", "ses-c"].map(sessionID => ({ sessionID, title: sessionID, busy: false, attention: false }));
  const closed = [], calls = [], select = sdk.select;
  sdk.select = id => { selected = id; select(id); };
  const root = id => sdk.sessions.get(id)?.parentID ?? id;
  sdk.api.data.session.family = id => [...sdk.sessions.values()].filter(s => s.id !== id && s.parentID === id).map(s => s.id);
  sdk.api.ui.tabs = {
    enabled: () => enabled,
    list: () => tabs.map(tab => ({ ...tab, active: root(selected) === tab.sessionID })),
    open: id => { calls.push(["open", id]); if (!tabs.some(t => t.sessionID === id)) tabs.push({ sessionID: id, title: id, busy: false, attention: false }); return true; },
    focus: id => { calls.push(["focus", id]); if (!enabled) return false;
      if (!tabs.some(t => t.sessionID === id)) tabs.push({ sessionID: id, title: id, busy: false, attention: false }); sdk.select(id); return true; },
    close: id => { calls.push(["close", id]); const index = tabs.findIndex(t => t.sessionID === id); if (!enabled || index < 0) return false;
      closed.push(tabs.splice(index, 1)[0]); if (root(selected) === id) sdk.select(tabs[Math.max(0, index - 1)]?.sessionID); return true; },
    move: (id, index) => { calls.push(["move", id, index]); const source = tabs.findIndex(t => t.sessionID === id); if (!enabled || source < 0) return false;
      tabs.splice(index, 0, tabs.splice(source, 1)[0]); return true; },
  };
  sdk.api.ui.router.navigate = destination => { calls.push(["navigate", destination]); sdk.select(destination.type === "session" ? destination.sessionID : undefined); };
  sdk.api.keymap = {
    commands: () => [{ id: "session.new", run() {} }, ...(closed.length ? [{ id: "session.tab.reopen", run() {} }] : [])],
    dispatch: id => { calls.push(["dispatch", id]); if (id === "session.new") sdk.select(undefined);
      if (id === "session.tab.reopen" && closed.length) { const tab = closed.pop(); tabs.push(tab); sdk.select(tab.sessionID); } },
  };
  return Object.assign(sdk, { tabs, closed, calls, setEnabled: value => { enabled = value; } });
}

async function nativeFixture(t, overrides, { live = true, connectedAge = null, connectedID = null } = {}) {
  const f = await fixture(t, overrides), sdk = nativeV2({ live, connectedAge, connectedID }), control = await controlFixture(t, f);
  return { ...f, sdk, control, start: () => f.disposers.push(f.plugin.setup(sdk.api)) };
}

test("v2 2.2.5 negotiates its actual version and preserves native status across selection", async t => {
  const f = await nativeFixture(t), { sdk } = f;
  sdk.api.app.version = "2.2.5"; f.start();
  await until(() => f.reports.at(-1)?.revision === 3 && f.reports.at(-1)?.complete);
  assert.equal(f.control.messages.find(m => m.type === "hello").body.providerVersion, "2.2.5");
  assert.equal(f.reports.at(-1).providerVersion, "2.2.5");
  assert.equal(f.reports.at(-1).nativeTabs.tabs.length, 3);
  sdk.emit("session.execution.started", { sessionID: "ses-a" });
  await until(() => f.reports.at(-1)?.activity === "working");
  sdk.emit("permission.asked", { id: "permission225", sessionID: "ses-a" });
  await until(() => f.reports.at(-1)?.activity === "waitingForInput");
  sdk.emit("permission.replied", { sessionID: "ses-a", requestID: "permission225" });
  const finish = sdk.emit("session.execution.succeeded", { sessionID: "ses-a" });
  await until(() => f.reports.at(-1)?.outcome?.id === `v2:event:${finish.id}`);
  assert.equal(f.reports.at(-1).outcome.status, "completed");
  sdk.select("ses-b"); await until(() => f.reports.at(-1)?.rootSessionID === "ses-b");
  sdk.select("ses-a"); await until(() => f.reports.at(-1)?.rootSessionID === "ses-a");
  sdk.deliver(finish); await pause(50);
  assert.equal(f.reports.at(-1).outcome, undefined);
});

test("v2 2.2.7 keeps revision 3 native reports and control negotiation", async t => {
  const f = await nativeFixture(t), { sdk } = f;
  sdk.api.app.version = "2.2.7"; f.start();
  await until(() => f.reports.at(-1)?.revision === 3 && f.reports.at(-1)?.nativeTabs?.complete && f.reports.at(-1)?.tabAttention?.complete);
  assert.equal(f.control.messages.find(m => m.type === "hello").body.providerVersion, "2.2.7");
  assert.equal(f.reports.at(-1).providerVersion, "2.2.7");
  assert.deepEqual(f.reports.at(-1).nativeTabs.tabs.map(t => t.sessionID), ["ses-a", "ses-b", "ses-c"]);
});

test("v2 2.3.0 reports native tabs, applies a tab command and preserves counters across reload", async t => {
  const f = await nativeFixture(t), { sdk } = f;
  sdk.api.app.version = "2.3.0"; f.start();
  await until(() => f.reports.at(-1)?.revision === 3 && f.reports.at(-1)?.complete &&
    f.reports.at(-1)?.nativeTabs?.complete && f.reports.at(-1)?.tabAttention?.complete);
  const before = f.reports.at(-1);
  assert.equal(f.control.messages.find(m => m.type === "hello").body.providerVersion, "2.3.0");
  assert.equal(before.providerVersion, "2.3.0");
  assert.deepEqual(before.nativeTabs.tabs.map(t => t.sessionID), ["ses-a", "ses-b", "ses-c"]);
  const command = tabCommand(f, { type: "select", sessionID: "ses-b" });
  await until(() => receipt(f, command)?.disposition === "confirmed");
  assert.equal(f.reports.at(-1).selectedSessionID, "ses-b");
  f.disposers.forEach(dispose => dispose());
  const afterDispose = f.reports.length;
  f.disposers.push(f.makeBridge().setup(f.sdk.api));
  await until(() => f.reports.length > afterDispose && f.reports.at(-1)?.complete &&
    f.reports.at(-1)?.nativeTabs?.complete && f.reports.at(-1)?.tabAttention?.complete);
  const next = f.reports.at(-1);
  assert.equal(next.providerVersion, "2.3.0"); assert.equal(next.revision, 3);
  assert.ok(next.sequence > before.sequence);
  assert.ok(next.selectionGeneration > before.selectionGeneration);
  assert.ok(next.nativeTabs.layoutGeneration > before.nativeTabs.layoutGeneration);
  assert.ok(next.tabAttention.scopeGeneration > before.tabAttention.scopeGeneration);
});

test("v2 2.4.0 reports native tabs, applies a tab command and preserves counters across reload", async t => {
  const f = await nativeFixture(t), { sdk } = f;
  sdk.api.app.version = "2.4.0"; f.start();
  await until(() => f.reports.at(-1)?.revision === 3 && f.reports.at(-1)?.complete &&
    f.reports.at(-1)?.nativeTabs?.complete && f.reports.at(-1)?.tabAttention?.complete);
  const before = f.reports.at(-1);
  assert.equal(f.control.messages.find(m => m.type === "hello").body.providerVersion, "2.4.0");
  assert.equal(before.providerVersion, "2.4.0");
  assert.deepEqual(before.nativeTabs.tabs.map(t => t.sessionID), ["ses-a", "ses-b", "ses-c"]);
  const command = tabCommand(f, { type: "select", sessionID: "ses-b" });
  await until(() => receipt(f, command)?.disposition === "confirmed");
  assert.equal(f.reports.at(-1).selectedSessionID, "ses-b");
  f.disposers.forEach(dispose => dispose());
  const afterDispose = f.reports.length;
  f.disposers.push(f.makeBridge().setup(f.sdk.api));
  await until(() => f.reports.length > afterDispose && f.reports.at(-1)?.complete &&
    f.reports.at(-1)?.nativeTabs?.complete && f.reports.at(-1)?.tabAttention?.complete);
  const next = f.reports.at(-1);
  assert.equal(next.providerVersion, "2.4.0"); assert.equal(next.revision, 3);
  assert.ok(next.sequence > before.sequence);
  assert.ok(next.selectionGeneration > before.selectionGeneration);
  assert.ok(next.nativeTabs.layoutGeneration > before.nativeTabs.layoutGeneration);
  assert.ok(next.tabAttention.scopeGeneration > before.tabAttention.scopeGeneration);
});

test("v2 native tabs wait for selected ancestry before projecting a session route", async t => {
  const f = await nativeFixture(t), { sdk } = f, releases = [];
  const get = sdk.api.client.session.get;
  sdk.api.client.session.get = (...args) => new Promise(resolve => releases.push(() => resolve(get(...args))));
  f.start();
  await until(() => f.control.messages.length > 0 && releases.length >= 2);
  await until(() => f.reports.some(r => r.sequence > 1 && !r.selectedSessionID));
  const loading = f.reports.filter(r => !r.selectedSessionID);
  assert.ok(loading.length > 0);
  assert.ok(loading.every(r => r.revision === 2 && r.complete === false && !r.nativeTabs && !r.tabAttention),
    "An unbound selected route must remain a coherent incomplete legacy report");
  sdk.api.client.session.get = get;
  for (const release of releases) release();
  await until(() => f.reports.at(-1)?.complete && f.reports.at(-1)?.nativeTabs?.complete && f.reports.at(-1)?.tabAttention?.complete);
  const report = f.reports.at(-1);
  assert.equal(report.revision, 3);
  assert.equal(report.nativeTabs.route.sessionID, report.selectedSessionID);
  assert.ok(f.reports.every(r => !r.outcome));
});

test("v2 native tabs project order flags sanitized titles and native keyboard selection", async t => {
  const f = await nativeFixture(t), { sdk } = f;
  sdk.tabs[1].title = "\x1b" + "👨‍👩‍👧‍👦".repeat(30); sdk.tabs[1].busy = true; sdk.tabs[2].unread = "error";
  f.start(); await until(() => f.reports.at(-1)?.nativeTabs?.complete && f.reports.at(-1)?.tabAttention?.complete);
  let report = f.reports.at(-1), generation = report.nativeTabs.layoutGeneration;
  assert.equal(report.revision, 3); assert.equal(report.selectedSessionID, "ses-a");
  assert.deepEqual(report.nativeTabs.tabs.map(t => t.sessionID), ["ses-a", "ses-b", "ses-c"]);
  assert.equal(report.nativeTabs.tabs[1].title, "👨‍👩‍👧‍👦".repeat(10));
  assert.equal(report.nativeTabs.tabs[1].busy, true); assert.equal(report.nativeTabs.tabs[2].unread, "error");
  sdk.tabs[0].title = "Renamed"; await until(() => f.reports.at(-1)?.nativeTabs?.tabs[0].title === "Renamed");
  assert.equal(f.reports.at(-1).nativeTabs.layoutGeneration, generation);
  sdk.select("ses-c"); await until(() => f.reports.at(-1)?.nativeTabs?.route.sessionID === "ses-c" && f.reports.at(-1)?.complete);
  assert.ok(f.reports.at(-1).nativeTabs.layoutGeneration > generation);
  assert.deepEqual(sdk.calls, []);
});

test("v2 native tabs background permission and child form do not change selected execution", async t => {
  const f = await nativeFixture(t), { sdk } = f;
  sdk.sessions.set("ses-child", { id: "ses-child", parentID: "ses-c" });
  sdk.permissions.set("ses-b", [{ id: "same", sessionID: "ses-b" }]);
  sdk.forms.set("ses-child", [{ id: "same", sessionID: "ses-child" }]); f.start();
  await until(() => f.reports.at(-1)?.tabAttention?.requests.length === 2);
  let report = f.reports.at(-1); assert.equal(report.selectedSessionID, "ses-a");
  assert.equal(report.activity, "idle"); assert.equal(report.outcome, undefined);
  assert.equal(report.tabAttention.requests[0].sessionID, "ses-b");
  assert.equal(report.tabAttention.requests[1].rootSessionID, "ses-c");
  sdk.emit("permission.replied", { sessionID: "ses-b", requestID: "same" });
  await until(() => f.reports.at(-1)?.tabAttention?.requests.length === 1);
  assert.equal(f.reports.at(-1).tabAttention.requests[0].sessionID, "ses-child");
  assert.deepEqual(sdk.calls, []);
});

test("v2 native tabs Home retains open roots and last close has no fake session", async t => {
  const f = await nativeFixture(t), { sdk } = f;
  sdk.select(undefined); sdk.permissions.set("ses-b", [{ id: "p", sessionID: "ses-b" }]); f.start();
  await until(() => f.reports.at(-1)?.tabAttention?.requests.length === 1);
  assert.deepEqual(f.reports.at(-1).nativeTabs.route, { type: "home" });
  assert.equal(f.reports.at(-1).selectedSessionID, undefined);
  sdk.tabs.splice(0); await until(() => f.reports.at(-1)?.nativeTabs?.tabs.length === 0 && f.reports.at(-1)?.tabAttention?.complete);
  assert.equal(f.reports.at(-1).tabAttention.requests.length, 0);
  assert.equal(f.reports.at(-1).selectedSessionID, undefined);
});

test("v2 native tabs reply during hydration cannot be resurrected and IDs include owner", async t => {
  const f = await nativeFixture(t), { sdk } = f;
  const releases = [];
  sdk.api.client.permission.request.list = () => new Promise(resolve => { releases.push(resolve); }); f.start();
  await until(() => releases.length >= 2);
  sdk.emit("permission.replied", { sessionID: "ses-b", requestID: "same" });
  for (const release of releases) release({ data: [{ id: "same", sessionID: "ses-b" }, { id: "same", sessionID: "ses-c" }] });
  sdk.api.client.permission.request.list = async () => ({ data: [{ id: "same", sessionID: "ses-b" }, { id: "same", sessionID: "ses-c" }] });
  await until(() => f.reports.at(-1)?.tabAttention?.complete);
  assert.deepEqual(f.reports.at(-1).tabAttention.requests.map(r => r.sessionID), ["ses-c"]);
});

test("v2 native tabs removed root retires scope and reopening reconciles fresh requests", async t => {
  const f = await nativeFixture(t), { sdk } = f;
  sdk.permissions.set("ses-b", [{ id: "p", sessionID: "ses-b" }]); f.start();
  await until(() => f.reports.at(-1)?.tabAttention?.requests.length === 1);
  const tab = sdk.tabs.splice(1, 1)[0];
  await until(() => f.reports.at(-1)?.tabAttention?.complete && f.reports.at(-1)?.tabAttention?.requests.length === 0);
  sdk.tabs.push(tab); await until(() => f.reports.at(-1)?.tabAttention?.requests.length === 1);
});

for (const limit of [128, 129]) test(`v2 native tabs combined ${limit} unique sessions are bounded`, async t => {
  const f = await nativeFixture(t), { sdk } = f;
  sdk.tabs.splice(0); sdk.sessions.clear();
  for (let i = 0; i < limit; i++) { const id = i === 0 ? "ses-a" : `ses-${i}`; sdk.sessions.set(id, { id }); sdk.tabs.push({ sessionID: id, title: id, busy: false, attention: false }); }
  f.start(); await until(() => f.reports.some(r => r.revision === 3)); await pause(80);
  assert.equal(f.reports.at(-1).nativeTabs.complete, limit === 128);
  assert.equal(f.reports.at(-1).tabAttention.complete, limit === 128);
});

test("v2 native tabs unknown flags APIs plugin route and monitoring loss fail closed", async t => {
  const f = await nativeFixture(t), { sdk } = f; f.start();
  await until(() => f.reports.at(-1)?.nativeTabs?.complete);
  sdk.tabs[0].unread = "unknown";
  await until(() => f.reports.at(-1)?.nativeTabs?.complete === false);
  delete sdk.tabs[0].unread;
  sdk.api.ui.router.current = () => ({ type: "plugin", id: "fixture", name: "page" });
  await until(() => f.reports.at(-1)?.nativeTabs?.route.type === "other");
  assert.equal(f.reports.at(-1).complete, false);
  sdk.api.ui.tabs = undefined;
  await until(() => f.reports.at(-1)?.nativeTabs?.enabled === false);
});

test("v2 native tabs request delta and report overflow stay incomplete", async t => {
  const f = await nativeFixture(t), { sdk } = f;
  sdk.permissions.set("ses-b", Array.from({ length: 129 }, (_, i) => ({ id: `p-${i}`, sessionID: "ses-b" }))); f.start();
  await until(() => f.reports.some(r => r.revision === 3)); await pause(80);
  assert.equal(f.reports.at(-1).tabAttention.complete, false);
  assert.equal(f.reports.at(-1).outcome, undefined);
  assert.ok(f.reports.every(r => Buffer.byteLength(JSON.stringify(r)) <= 45000));
});

test("v2 native tabs oversized complete projection is replaced by explicit incomplete blocks", async t => {
  const f = await nativeFixture(t), { sdk } = f;
  sdk.tabs.splice(1); const title = "a".repeat(256);
  for (let i = 1; i < 128; i++) {
    const id = `ses-${i}-` + "x".repeat(120); sdk.sessions.set(id, { id }); sdk.tabs.push({ sessionID: id, title, busy: false, attention: false });
  }
  f.start(); await until(() => f.reports.some(r => r.revision === 3)); await pause(150);
  assert.equal(f.reports.at(-1).nativeTabs.complete, false);
  assert.equal(f.reports.at(-1).tabAttention.complete, false);
  assert.ok(f.reports.every(r => Buffer.byteLength(JSON.stringify(r)) <= 45000));
});

test("v2 native tabs replayed request cannot resurrect a resolved owner", async t => {
  const f = await nativeFixture(t), { sdk } = f; f.start();
  await until(() => f.reports.at(-1)?.tabAttention?.complete);
  const asked = sdk.emit("permission.asked", { id: "p", sessionID: "ses-b" });
  await until(() => f.reports.at(-1)?.tabAttention?.requests.length === 1);
  sdk.emit("permission.replied", { requestID: "p", sessionID: "ses-b" });
  await until(() => f.reports.at(-1)?.tabAttention?.requests.length === 0);
  sdk.deliver(asked); await pause(80);
  assert.equal(f.reports.at(-1).tabAttention.requests.length, 0);
});

test("v2 native tabs 513 distinct buffered changes never claim complete", async t => {
  const f = await nativeFixture(t), { sdk } = f;
  const releases = []; sdk.api.client.permission.request.list = () => new Promise(resolve => releases.push(resolve));
  f.start(); await until(() => releases.length >= 2);
  for (let i = 0; i < 513; i++) sdk.emit("permission.replied", { requestID: `p-${i}`, sessionID: "ses-b" });
  await until(() => [...sdk.subscribers].every(s => s.queue.length === 0));
  for (const release of releases) release({ data: [] });
  await until(() => f.reports.at(-1)?.tabAttention?.complete === false);
});

test("v2 native tabs selected request overflow never transmits an over-budget projection", async t => {
  const f = await nativeFixture(t), { sdk } = f; f.start();
  await until(() => f.reports.at(-1)?.tabAttention?.complete);
  for (let i = 0; i < 1000; i++) sdk.emit("permission.asked", { id: `p-${i}`, sessionID: "ses-a" });
  await until(() => f.reports.at(-1)?.tabAttention?.complete === false);
  assert.ok(f.reports.every(r => r.requests.length <= 128));
});

test("v2 native tabs disabled mode limits attention to the verified selected family", async t => {
  const f = await nativeFixture(t), { sdk } = f; sdk.setEnabled(false);
  sdk.permissions.set("ses-b", [{ id: "foreign", sessionID: "ses-b" }]);
  sdk.permissions.set("ses-a", [{ id: "own", sessionID: "ses-a" }]); f.start();
  await until(() => f.reports.at(-1)?.tabAttention?.complete);
  assert.equal(f.reports.at(-1).nativeTabs.enabled, false);
  assert.deepEqual(f.reports.at(-1).nativeTabs.tabs, []);
  assert.deepEqual(f.reports.at(-1).tabAttention.requests.map(r => r.id), ["own"]);
});

test("v2 native tabs healthy polling does not hydrate all families repeatedly", async t => {
  const f = await nativeFixture(t), { sdk } = f;
  const original = sdk.api.client.session.list; let reads = 0;
  sdk.api.client.session.list = (...args) => { reads++; return original(...args); }; f.start();
  await until(() => f.reports.at(-1)?.tabAttention?.complete && f.reports.at(-1)?.complete);
  const first = reads; await pause(180); assert.equal(reads, first);
});

test("v2 native tabs separate launches keep selected routes and requests independent", async t => {
  const a = await nativeFixture(t), b = await nativeFixture(t);
  b.sdk.select("ses-c"); a.sdk.permissions.set("ses-b", [{ id: "p", sessionID: "ses-b" }]); a.start(); b.start();
  await until(() => a.reports.at(-1)?.tabAttention?.complete && b.reports.at(-1)?.tabAttention?.complete);
  assert.equal(a.reports.at(-1).selectedSessionID, "ses-a"); assert.equal(b.reports.at(-1).selectedSessionID, "ses-c");
  assert.equal(a.reports.at(-1).tabAttention.requests.length, 1); assert.equal(b.reports.at(-1).tabAttention.requests.length, 0);
});

async function commandFixture(t, setup = () => {}) {
  const f = await nativeFixture(t); setup(f.sdk); f.start();
  await until(() => f.reports.at(-1)?.nativeTabs?.complete && f.reports.at(-1)?.tabAttention?.complete && f.reports.at(-1)?.complete);
  return f;
}
function tabCommand(f, operation, extra = {}) {
  const report = f.reports.at(-1);
  const body = { id: randomUUID(), bridgeID: report.bridgeID, layoutGeneration: report.nativeTabs.layoutGeneration,
    sequence: f.commandSequence = (f.commandSequence ?? 0) + 1, operation, ...extra };
  f.control.send("command", body); return body;
}
function receipt(f, command) { return f.control.messages.find(m => m.type === "receipt" && m.body.commandID === command.id)?.body; }

test("openOperationCallsTabsOpen", async t => {
  const f = await commandFixture(t, sdk => sdk.sessions.set("ses-d", { id: "ses-d" }));
  const command = tabCommand(f, { type: "open", sessionID: "ses-d" });
  await until(() => receipt(f, command)?.disposition === "confirmed");
  assert.deepEqual(f.sdk.calls.filter(c => c[0] === "open"), [["open", "ses-d"]]);
  assert.equal(f.reports.at(-1).nativeTabs.tabs.some(t => t.sessionID === "ses-d"), true);
});

test("openOperationDisabledTabsIsUnavailable", async t => {
  const f = await commandFixture(t, sdk => sdk.sessions.set("ses-e", { id: "ses-e" }));
  const enabled = tabCommand(f, { type: "open", sessionID: "ses-e" });
  await until(() => receipt(f, enabled)?.disposition === "confirmed");
  f.sdk.setEnabled(false);
  await until(() => f.reports.at(-1)?.nativeTabs?.enabled === false);
  const command = tabCommand(f, { type: "open", sessionID: "ses-e" });
  await until(() => receipt(f, command)?.disposition === "unavailable");
  assert.equal(f.sdk.calls.filter(c => c[0] === "open").length, 1);
  assert.equal(f.reports.at(-1).nativeTabs.enabled, false);
});

test("v2 tab command direct select is not redirected to background attention", async t => {
  const f = await commandFixture(t, sdk => sdk.permissions.set("ses-b", [{ id: "p", sessionID: "ses-b" }]));
  const command = tabCommand(f, { type: "select", sessionID: "ses-a" });
  await until(() => receipt(f, command)?.disposition === "confirmed");
  assert.equal(f.reports.at(-1).selectedSessionID, "ses-a");
  assert.deepEqual(f.sdk.calls, [["focus", "ses-a"]]);
  assert.ok(f.reports.some(r => r.sequence === receipt(f, command).observedReportSequence));
});

test("v2 tab command API true without route change never confirms", async t => {
  const f = await commandFixture(t); f.sdk.api.ui.tabs.focus = () => true;
  const command = tabCommand(f, { type: "select", sessionID: "ses-b" });
  await pause(150); assert.equal(receipt(f, command)?.disposition, undefined);
  f.control.send("cancel", { commandID: command.id, sequence: command.sequence });
  await until(() => receipt(f, command)?.disposition === "cancelled");
  f.sdk.select("ses-b"); await pause(80);
  assert.equal(f.control.messages.filter(m => m.type === "receipt" && m.body.commandID === command.id && m.body.disposition === "confirmed").length, 0);
});

test("v2 tab command stale generation cannot implicitly reopen a removed root", async t => {
  const f = await commandFixture(t), generation = f.reports.at(-1).nativeTabs.layoutGeneration;
  f.sdk.tabs.splice(1, 1);
  const command = tabCommand(f, { type: "select", sessionID: "ses-b" }, { layoutGeneration: generation });
  await until(() => receipt(f, command)?.disposition === "staleTarget");
  assert.deepEqual(f.sdk.calls, []); assert.equal(f.sdk.tabs.some(t => t.sessionID === "ses-b"), false);
});

test("v2 tab command native child attention focuses the root and then exact owner", async t => {
  const f = await commandFixture(t, sdk => {
    sdk.sessions.set("ses-child", { id: "ses-child", parentID: "ses-b" });
    sdk.forms.set("ses-child", [{ id: "form", sessionID: "ses-child" }]);
  });
  const report = f.reports.at(-1);
  const command = tabCommand(f, { type: "focusAttention", navigation: { bridgeID: report.bridgeID,
    scopeGeneration: report.tabAttention.scopeGeneration,
    key: { bridgeID: report.bridgeID, kind: "form", requestID: "form", sessionID: "ses-child" } } });
  await until(() => receipt(f, command)?.disposition === "confirmed");
  assert.deepEqual(f.sdk.calls, [["focus", "ses-b"], ["navigate", { type: "session", sessionID: "ses-child" }]]);
  assert.equal(f.reports.at(-1).selectedSessionID, "ses-child");
  assert.equal(f.reports.at(-1).rootSessionID, "ses-b");
});

test("v2 tab command duplicate and older sequences cannot repeat a native operation", async t => {
  const f = await commandFixture(t);
  const command = tabCommand(f, { type: "select", sessionID: "ses-b" });
  await until(() => receipt(f, command)?.disposition === "confirmed");
  f.control.send("command", command); await pause(80);
  assert.equal(f.sdk.calls.filter(c => c[0] === "focus").length, 1);
  const old = tabCommand(f, { type: "close", sessionID: "ses-a" }, { sequence: command.sequence });
  await until(() => receipt(f, old)?.disposition === "staleTarget");
  assert.equal(f.sdk.tabs.length, 3);
});

test("v2 tab command new close reopen and stable-anchor move reflect native authority", async t => {
  const f = await commandFixture(t);
  let command = tabCommand(f, { type: "move", sessionID: "ses-a", before: null });
  await until(() => receipt(f, command)?.disposition === "confirmed");
  assert.deepEqual(f.reports.at(-1).nativeTabs.tabs.map(t => t.sessionID), ["ses-b", "ses-c", "ses-a"]);
  command = tabCommand(f, { type: "close", sessionID: "ses-b" });
  await until(() => receipt(f, command)?.disposition === "confirmed");
  assert.equal(f.reports.at(-1).selectedSessionID, "ses-a", "closing a background tab keeps the selected route");
  command = tabCommand(f, { type: "reopen" }); await until(() => receipt(f, command)?.disposition === "confirmed");
  assert.equal(f.reports.at(-1).selectedSessionID, "ses-b");
  command = tabCommand(f, { type: "new" }); await until(() => receipt(f, command)?.disposition === "confirmed");
  assert.deepEqual(f.reports.at(-1).nativeTabs.route, { type: "home" });
  assert.equal(f.reports.at(-1).selectedSessionID, undefined);
  assert.equal(f.sdk.calls.some(c => c[0] === "create" || c[0] === "prompt"), false);
  assert.equal(f.sdk.calls.filter(c => c[0] === "dispatch" && c[1] === "session.new").length, 1);
});

test("v2 tab command close-last confirms Home without creating a conversation", async t => {
  const f = await commandFixture(t);
  for (const sessionID of ["ses-c", "ses-b", "ses-a"]) {
    const command = tabCommand(f, { type: "close", sessionID });
    await until(() => receipt(f, command)?.disposition === "confirmed");
  }
  assert.deepEqual(f.reports.at(-1).nativeTabs.tabs, []);
  assert.deepEqual(f.reports.at(-1).nativeTabs.route, { type: "home" });
  assert.equal(f.sdk.sessions.size, 3, "tab closure leaves native conversations stored");
});

test("v2 tab command newer explicit intent cancels an older waiter", async t => {
  const f = await commandFixture(t), focus = f.sdk.api.ui.tabs.focus;
  f.sdk.api.ui.tabs.focus = id => id === "ses-b" ? true : focus(id);
  const old = tabCommand(f, { type: "select", sessionID: "ses-b" }); await pause(40);
  const next = tabCommand(f, { type: "select", sessionID: "ses-a" });
  await until(() => receipt(f, old)?.disposition === "cancelled" && receipt(f, next)?.disposition === "confirmed");
  assert.equal(f.sdk.calls.filter(c => c[0] === "focus").length, 1);
});

// A synthetic OpenTUI boundary: geometry changes only when the renderer finishes a frame.
function renderer220() {
  let id = 500;
  class Box {
    constructor(axis = "column", width = 120, height = 40) {
      this.id = `box-${++id}`; this.primaryAxis = axis; this.width = width; this.height = height;
      this.zIndex = 0; this.isDestroyed = false; this.children = []; this._visible = true; this.parent = null;
      this.positionType = 0; this.geometry = { left: 0, top: 0, width, height }; this.failRestore = false;
    }
    get visible() { return this._visible; }
    set visible(value) { if (value && this.failRestore) throw new Error("synthetic cleanup failure"); this._visible = value; }
    isFreed() { return this.isDestroyed; }
    // Real @opentui/core Renderable.getPositionType(): 0=Static, 1=Relative, 2=Absolute.
    getPositionType() { return this.positionType; }
    getFlexShrink() { return this === strip || this === footer || this === bar ? 0 : 1; }
    getFlexGrow() { return this === strip || this === bar ? 0 : 1; }
    getComputedLayout() { return { ...this.geometry }; }
    getChildren() { return [...this.children]; }
    add(child) { child.parent = this; this.children.push(child); return child; }
  }
  const renderer = new EventEmitter(); renderer.width = 120; renderer.height = 40;
  const root = new Box(), app = root.add(new Box()), row = app.add(new Box("row")), detail = row.add(new Box()), inner = detail.add(new Box());
  let strip = inner.add(new Box("row", 120, 1)); strip.zIndex = 1;
  const pane = inner.add(new Box());
  let footer, bar;
  Object.defineProperty(pane, "plainText", { get() { throw new Error("Conversation text is outside the detector boundary"); } });
  strip.add(new Box("row", 40, 1)); strip.add(new Box("row", 40, 1)); strip.add(new Box("row", 40, 1));
  function layout() {
    const visible = inner.children.includes(strip) && !strip.isDestroyed && strip.visible;
    // A verified bottom DevTools bar takes one normal-flow row, shrinking the main column.
    const h = bar ? renderer.height - 1 : renderer.height;
    strip.geometry.height = visible ? 1 : 0;
    strip.geometry.width = renderer.width;
    pane.geometry.top = visible ? 1 : 0; pane.geometry.height = h - pane.geometry.top - (footer ? 3 : 0);
    if (footer) footer.geometry = { left: 0, top: h - 3, width: renderer.width, height: 3 };
    for (const node of [root, app, row, detail, inner, pane]) node.geometry.width = renderer.width;
    for (const node of [root, app]) node.geometry.height = renderer.height;
    for (const node of [row, detail, inner]) node.geometry.height = h;
    if (bar) bar.geometry = bar.layoutGeometry ?? { left: 0, top: renderer.height - 1, width: renderer.width, height: 1 };
  }
  renderer.root = root;
  renderer.outputTitles = []; renderer.setTerminalTitle = value => renderer.outputTitles.push(value);
  renderer.requestRender = () => queueMicrotask(() => { layout(); renderer.emit("frame", { frameId: ++id }); });
  layout();
  function homeFooter() { footer ??= inner.add(new Box("column", renderer.width, 3)); layout(); return footer; }
  function showBar() { if (!bar) { bar = new Box("row", renderer.width, 1); app.add(bar); bar.add(new Box("row", 20, 1)); bar.add(new Box("row", 20, 1)); } layout(); return bar; }
  function hideBar() { if (bar) { app.children = app.children.filter(node => node !== bar); bar.parent = null; bar = undefined; } layout(); }
  function toast() { const node = new Box("column", 30, 4); node.positionType = 2; node.geometry = { left: 2, top: 2, width: 30, height: 4 }; app.add(node); return node; }
  return { renderer, root, app, row, detail, inner, get strip() { return strip; }, get bar() { return bar; }, pane, Box, homeFooter, showBar, hideBar, toast, layout,
    replace() { const previous = strip; strip = new Box("row", 120, 1); strip.zIndex = 1; strip.parent = inner; for (let i = 0; i < 3; i++) strip.add(new Box("row", 40, 1)); inner.children[0] = strip; layout(); return previous; },
    home() { const empty = new Box("column", 0, 0); empty.visible = false; empty.parent = inner; inner.children[0] = empty; homeFooter(); return empty; } };
}
async function stripFixture(t, overrides) {
  const f = await nativeFixture(t, overrides), shape = renderer220(); f.sdk.api.renderer = shape.renderer; f.start();
  await until(() => f.reports.at(-1)?.nativeTabs?.complete && f.reports.at(-1)?.tabAttention?.complete);
  return { ...f, shape };
}
function presentation(f, mode = "external", extra = {}) {
  const report = f.reports.at(-1), body = { bridgeID: report.bridgeID, layoutGeneration: report.nativeTabs.layoutGeneration,
    presentationSequence: f.presentationSequence = (f.presentationSequence ?? 0) + 1, mode, outputFence: randomUUID(),
    ...(mode === "external" ? { expiresAtMilliseconds: Date.now() + 14000 } : {}), ...extra };
  f.control.send("presentation", body); return body;
}
function presentationReceipt(f, request) {
  return f.control.messages.find(m => m.type === "presentationReceipt" && m.body.presentationSequence === request.presentationSequence)?.body;
}

test("v2 native strip verifies reclaimed row and preserves enabled tabs", async t => {
  const f = await stripFixture(t), request = presentation(f);
  await until(() => presentationReceipt(f, request)?.hidden === true);
  assert.equal(f.shape.strip.visible, false); assert.equal(f.shape.strip.getComputedLayout().height, 0);
  assert.equal(f.shape.pane.getComputedLayout().top, 0); assert.equal(f.shape.pane.getComputedLayout().height, 40);
  assert.equal(f.sdk.api.ui.tabs.enabled(), true); assert.equal(f.sdk.api.ui.tabs.list().length, 3);
  const restore = presentation(f, "native"); await until(() => presentationReceipt(f, restore)?.restored === true);
  assert.equal(f.shape.strip.getComputedLayout().height, 1); assert.equal(f.shape.pane.getComputedLayout().top, 1);
});

test("v2 native strip emits its ordered private output fence only after geometry proof", async t => {
  const f = await stripFixture(t), observed = [];
  f.shape.renderer.setTerminalTitle = value => observed.push([value, f.shape.strip.getComputedLayout().height, f.shape.pane.getComputedLayout().top]);
  const hide = presentation(f); await until(() => !!presentationReceipt(f, hide));
  assert.deepEqual(observed, [[`MuxHaven-OpenCode-Tabs:${hide.outputFence}`, 0, 0]]);
  f.control.send("presentation", hide); await pause(40); assert.equal(observed.length, 1);
  const restore = presentation(f, "native"); await until(() => presentationReceipt(f, restore)?.restored);
  assert.deepEqual(observed.at(-1), [`MuxHaven-OpenCode-Tabs:${restore.outputFence}`, 1, 1]);
});
for (const invalid of ["api", "token"]) test(`v2 native strip missing output fence ${invalid} cannot hide`, async t => {
  const f = await stripFixture(t);
  if (invalid === "api") f.shape.renderer.setTerminalTitle = undefined;
  const request = presentation(f, "external", invalid === "token" ? {outputFence:undefined} : {});
  await until(() => !!presentationReceipt(f, request));
  assert.equal(presentationReceipt(f, request).hidden, false); assert.equal(f.shape.strip.visible, true);
});
test("v2 native strip computed geometry without a presented frame cannot emit a fence", async t => {
  const f = await stripFixture(t);
  f.shape.renderer.requestRender = () => {
    const visible = f.shape.strip.visible;
    f.shape.strip.geometry.height = visible ? 1 : 0;
    f.shape.pane.geometry.top = visible ? 1 : 0;
    f.shape.pane.geometry.height = visible ? 39 : 40;
  };
  const request = presentation(f); await until(() => !!presentationReceipt(f, request));
  assert.equal(presentationReceipt(f, request).hidden, false);
  assert.deepEqual(f.shape.renderer.outputTitles, []);
});
test("v2 native strip unowned restoration also requires a presented frame", async t => {
  const f = await stripFixture(t); f.shape.renderer.requestRender = () => {};
  const request = presentation(f, "native"); await until(() => !!presentationReceipt(f, request));
  assert.equal(presentationReceipt(f, request).restored, false);
  assert.deepEqual(f.shape.renderer.outputTitles, []);
});

for (const invalid of [false, "visible", "occupied", "subtree"]) test(`v2 native strip empty conditional sibling ${invalid}`, async t => {
  const f = await stripFixture(t), generation = f.reports.at(-1).nativeTabs.layoutGeneration;
  const placeholder = f.shape.row.add(new f.shape.Box("column", 0, 0));
  placeholder.visible = invalid === "visible";
  if (invalid === "occupied") placeholder.geometry.width = 1;
  if (invalid === "subtree") placeholder.add(new f.shape.Box("column", 0, 0));
  await until(() => f.reports.at(-1).nativeTabs.layoutGeneration > generation);
  const request = presentation(f); await until(() => !!presentationReceipt(f, request));
  assert.equal(presentationReceipt(f, request).hidden, invalid === false);
  assert.equal(f.shape.strip.visible, invalid !== false);
});

test("v2 native strip tolerates ScrollBox virtual children outside the verified strip chain", async t => {
  const f = await stripFixture(t), scroll = f.shape.pane.add(new f.shape.Box());
  const content = new f.shape.Box(), child = content.add(new f.shape.Box("row", 0, 0));
  scroll.children = [child]; // Public ScrollBox.getChildren exposes content children; their parent stays content.
  const request = presentation(f); await until(() => !!presentationReceipt(f, request));
  assert.equal(presentationReceipt(f, request).hidden, true);
  assert.equal(f.shape.strip.visible, false);
});

for (const shape of ["vertical", "ambiguous", "budget", "depth"]) test(`v2 native strip ${shape} keeps native presentation`, async t => {
  const f = await stripFixture(t);
  if (shape === "vertical") f.shape.strip.primaryAxis = "column";
  if (shape === "ambiguous") {
    const twin = renderer220(); twin.app.parent = f.shape.root; f.shape.root.children.push(twin.app);
  }
  if (shape === "budget") for (let i = 0; i < 513; i++) f.shape.pane.add(new f.shape.Box());
  if (shape === "depth") { let node = f.shape.pane; for (let i = 0; i < 34; i++) node = node.add(new f.shape.Box()); }
  const request = presentation(f); await until(() => !!presentationReceipt(f, request));
  assert.equal(presentationReceipt(f, request).hidden, false); assert.equal(f.shape.strip.visible, true);
});

test("v2 native strip expires absolute lease and delayed requests cannot extend it", async t => {
  let wall = 1_000_000;
  const f = await stripFixture(t, { wallNow: () => wall }), request = presentation(f, "external", { expiresAtMilliseconds: wall + 15000 });
  await until(() => presentationReceipt(f, request)?.hidden === true);
  wall += 15000; await until(() => f.shape.strip.visible === true);
  const stale = presentation(f, "external", { expiresAtMilliseconds: wall - 1 });
  await until(() => !!presentationReceipt(f, stale)); assert.equal(presentationReceipt(f, stale).hidden, false);
  const future = presentation(f, "external", { expiresAtMilliseconds: wall + 15001 });
  await until(() => !!presentationReceipt(f, future)); assert.equal(presentationReceipt(f, future).hidden, false);
  const missing = presentation(f, "external", { expiresAtMilliseconds: undefined });
  await until(() => !!presentationReceipt(f, missing)); assert.equal(presentationReceipt(f, missing).hidden, false);
});

test("v2 native strip stale sequence and generation cannot rehide after restoration", async t => {
  const f = await stripFixture(t), request = presentation(f); await until(() => presentationReceipt(f, request)?.hidden);
  const restore = presentation(f, "native"); await until(() => presentationReceipt(f, restore)?.restored);
  f.control.send("presentation", request); await pause(40); assert.equal(f.shape.strip.visible, true);
  const stale = presentation(f, "external", { layoutGeneration: 0 });
  await until(() => !!presentationReceipt(f, stale)); assert.equal(presentationReceipt(f, stale).hidden, false);
});

test("v2 native strip replacement restores only the owned live node and requires fresh authorization", async t => {
  const f = await stripFixture(t), request = presentation(f); await until(() => presentationReceipt(f, request)?.hidden);
  const previous = f.shape.replace(); previous.isDestroyed = true;
  await pause(60); assert.equal(f.shape.strip.visible, true); assert.equal(previous.visible, false);
  assert.ok(f.reports.at(-1).nativeTabs.layoutGeneration > request.layoutGeneration);
  const next = presentation(f); await until(() => presentationReceipt(f, next)?.hidden); assert.equal(f.shape.strip.visible, false);
});

test("v2 native strip resize and Home revalidate without generated ID assumptions", async t => {
  const f = await stripFixture(t), request = presentation(f); await until(() => presentationReceipt(f, request)?.hidden);
  f.shape.renderer.width = 100; f.shape.renderer.height = 35; f.shape.renderer.requestRender();
  await until(() => f.reports.at(-1).nativeTabs.layoutGeneration > request.layoutGeneration);
  await until(() => f.shape.strip.visible === true);
  const next = presentation(f); await until(() => presentationReceipt(f, next)?.hidden);
  f.sdk.select(undefined); f.sdk.tabs.splice(0); f.shape.home();
  await until(() => f.reports.at(-1)?.nativeTabs?.route.type === "home" && f.reports.at(-1)?.nativeTabs?.complete);
  const home = presentation(f); await until(() => presentationReceipt(f, home)?.hidden);
  assert.equal(f.shape.pane.getComputedLayout().top, 0);
});

test("v2 native strip Home retains its three-row footer while hiding and restoring tabs", async t => {
  const f = await stripFixture(t), initial = presentation(f);
  await until(() => presentationReceipt(f, initial)?.hidden);
  f.sdk.select(undefined); const footer = f.shape.homeFooter();
  Object.defineProperty(footer, "plainText", { get() { throw new Error("Footer text is outside the detector boundary"); } });
  await until(() => f.reports.at(-1)?.nativeTabs?.route.type === "home" && f.reports.at(-1)?.nativeTabs?.complete);
  const home = presentation(f); await until(() => presentationReceipt(f, home)?.hidden);
  assert.equal(f.shape.strip.visible, false); assert.equal(f.sdk.tabs.length, 3);
  assert.equal(f.shape.pane.geometry.top, 0); assert.equal(f.shape.pane.geometry.height, 37);
  assert.deepEqual(footer.geometry, { left: 0, top: 37, width: 120, height: 3 });
  const restore = presentation(f, "native"); await until(() => presentationReceipt(f, restore)?.restored);
  assert.equal(f.shape.strip.visible, true); assert.equal(f.shape.pane.geometry.height, 36);
  assert.deepEqual(footer.geometry, { left: 0, top: 37, width: 120, height: 3 });
});

for (const invalid of ["visible", "occupied", "subtree"]) test(`v2 native strip empty Home rejects conditional sibling ${invalid}`, async t => {
  const f = await stripFixture(t); f.sdk.select(undefined); f.sdk.tabs.splice(0); const empty = f.shape.home();
  if (invalid === "visible") empty.visible = true;
  if (invalid === "occupied") empty.geometry.height = 1;
  if (invalid === "subtree") empty.add(new f.shape.Box("column", 0, 0));
  await until(() => f.reports.at(-1)?.nativeTabs?.route.type === "home" && f.reports.at(-1)?.nativeTabs?.complete);
  const request = presentation(f); await until(() => !!presentationReceipt(f, request));
  assert.equal(presentationReceipt(f, request).hidden, false);
});

for (const invalid of ["height", "width", "axis", "session"]) test(`v2 native strip rejects an unknown footer ${invalid}`, async t => {
  const f = await stripFixture(t); f.sdk.select(undefined); const footer = f.shape.homeFooter();
  if (invalid === "axis") footer.primaryAxis = "row";
  if (invalid === "session") f.sdk.select("ses-a");
  await until(() => f.reports.at(-1)?.nativeTabs?.complete);
  if (invalid === "height") footer.geometry.height = 2;
  if (invalid === "width") footer.geometry.width = 119;
  f.shape.renderer.requestRender = () => queueMicrotask(() => f.shape.renderer.emit("frame", { frameId: 99 }));
  const request = presentation(f); await until(() => !!presentationReceipt(f, request));
  assert.equal(presentationReceipt(f, request).hidden, false); assert.equal(f.shape.strip.visible, true);
});

test("v2 native strip control loss and plugin disposal restore immediately", async t => {
  const f = await stripFixture(t), request = presentation(f); await until(() => presentationReceipt(f, request)?.hidden);
  for (const peer of f.control.peers) peer.destroy(); await until(() => f.shape.strip.visible === true);
  await until(() => f.control.connections >= 2 && f.reports.at(-1)?.nativeTabs?.complete);
  const again = presentation(f); await until(() => presentationReceipt(f, again)?.hidden);
  f.disposers.forEach(dispose => dispose()); await until(() => f.shape.strip.visible === true);
});

test("v2 native strip failed cleanup is explicit", async t => {
  const f = await stripFixture(t), request = presentation(f); await until(() => presentationReceipt(f, request)?.hidden);
  f.shape.strip.failRestore = true;
  const restore = presentation(f, "native"); await until(() => !!presentationReceipt(f, restore));
  assert.equal(presentationReceipt(f, restore).restored, false);
  f.shape.strip.failRestore = false;
});

test("v2 native strip refuses an empty lookalike row", async t => {
  const f = await stripFixture(t); f.shape.strip.children = [];
  const request = presentation(f); await until(() => !!presentationReceipt(f, request));
  assert.equal(presentationReceipt(f, request).hidden, false);
  assert.equal(f.shape.strip.visible, true);
});

// OpenCode 2.2.5 renders a one-row DevTools bar as a sibling after the main column
// (packages/tui/src/app.tsx:1472-1474, component/devtools-bar.tsx:231-232). The
// controller must reclaim the pane row while leaving that verified bar visible and
// unmodified.
async function freshDuringToggle(f, toggle) {
  const generation = f.reports.at(-1).nativeTabs.layoutGeneration;
  toggle(); f.shape.renderer.requestRender();
  await until(() => f.reports.at(-1).nativeTabs.layoutGeneration > generation);
}

test("v2 native strip reclaims its pane row while an OpenCode DevTools bar stays visible", async t => {
  const f = await stripFixture(t);
  await freshDuringToggle(f, () => f.shape.showBar());
  const request = presentation(f);
  await until(() => presentationReceipt(f, request)?.hidden === true);
  assert.equal(f.shape.strip.visible, false);
  assert.equal(f.shape.strip.getComputedLayout().height, 0);
  assert.equal(f.shape.bar.visible, true);
  assert.deepEqual(f.shape.bar.getComputedLayout(), { left: 0, top: 39, width: 120, height: 1 });
  assert.equal(f.shape.pane.getComputedLayout().top, 0);
  assert.equal(f.shape.pane.getComputedLayout().height, 39);
  const restore = presentation(f, "native");
  await until(() => presentationReceipt(f, restore)?.restored === true);
  assert.equal(f.shape.strip.getComputedLayout().height, 1);
  assert.equal(f.shape.pane.getComputedLayout().top, 1);
  assert.equal(f.shape.pane.getComputedLayout().height, 38);
  assert.deepEqual(f.shape.bar.getComputedLayout(), { left: 0, top: 39, width: 120, height: 1 });
});

test("v2 native strip Home keeps a three-row footer above an OpenCode DevTools bar", async t => {
  const f = await stripFixture(t);
  f.sdk.select(undefined); const footer = f.shape.homeFooter();
  Object.defineProperty(footer, "plainText", { get() { throw new Error("Footer text is outside the detector boundary"); } });
  await until(() => f.reports.at(-1)?.nativeTabs?.route.type === "home" && f.reports.at(-1)?.nativeTabs?.complete);
  await freshDuringToggle(f, () => f.shape.showBar());
  await until(() => f.reports.at(-1)?.nativeTabs?.route.type === "home" && f.reports.at(-1)?.nativeTabs?.complete);
  const initial = presentation(f);
  await until(() => presentationReceipt(f, initial)?.hidden === true);
  assert.equal(f.shape.strip.visible, false);
  assert.equal(f.sdk.tabs.length, 3);
  assert.equal(f.shape.pane.geometry.top, 0);
  assert.equal(f.shape.pane.geometry.height, 36);
  assert.deepEqual(footer.geometry, { left: 0, top: 36, width: 120, height: 3 });
  assert.deepEqual(f.shape.bar.getComputedLayout(), { left: 0, top: 39, width: 120, height: 1 });
  const restore = presentation(f, "native");
  await until(() => presentationReceipt(f, restore)?.restored === true);
  assert.equal(f.shape.strip.visible, true);
  assert.equal(f.shape.pane.geometry.height, 35);
  assert.deepEqual(footer.geometry, { left: 0, top: 36, width: 120, height: 3 });
});

test("v2 native strip empty Home reclaims its pane above an OpenCode DevTools bar", async t => {
  const f = await stripFixture(t);
  f.sdk.select(undefined); f.sdk.tabs.splice(0); f.shape.home();
  await until(() => f.reports.at(-1)?.nativeTabs?.route.type === "home" && f.reports.at(-1)?.nativeTabs?.complete);
  await freshDuringToggle(f, () => f.shape.showBar());
  await until(() => f.reports.at(-1)?.nativeTabs?.route.type === "home" && f.reports.at(-1)?.nativeTabs?.complete);
  const request = presentation(f);
  await until(() => presentationReceipt(f, request)?.hidden === true);
  assert.equal(f.shape.pane.geometry.top, 0);
  assert.equal(f.shape.pane.geometry.height, 36);
  assert.equal(f.shape.bar.visible, true);
  assert.deepEqual(f.shape.bar.getComputedLayout(), { left: 0, top: 39, width: 120, height: 1 });
  const restore = presentation(f, "native");
  await until(() => presentationReceipt(f, restore)?.restored === true);
  assert.equal(f.shape.pane.geometry.top, 0);
  assert.equal(f.shape.pane.geometry.height, 36);
});

test("v2 native strip renegotiates a fresh generation across DevTools bar toggles", async t => {
  const f = await stripFixture(t);
  // Hide once, then toggle the bar while the hide lease is active: revalidation must
  // restore the strip and bump the generation before a new hide is authorized.
  await freshDuringToggle(f, () => f.shape.showBar());
  let request = presentation(f);
  await until(() => presentationReceipt(f, request)?.hidden === true);
  for (const on of [false, true, false]) {
    await freshDuringToggle(f, () => on ? f.shape.showBar() : f.shape.hideBar());
    await until(() => f.shape.strip.visible === true);
    request = presentation(f);
    await until(() => presentationReceipt(f, request)?.hidden === true);
    assert.equal(f.shape.strip.visible, false);
    assert.equal(f.shape.bar ? f.shape.bar.visible : true, true);
    const restore = presentation(f, "native");
    await until(() => presentationReceipt(f, restore)?.restored === true);
    assert.equal(f.shape.strip.visible, true);
  }
});

test("v2 native strip ignores an absolute full-height overlay outside the verified region", async t => {
  const f = await stripFixture(t);
  const overlay = f.shape.toast();
  await freshDuringToggle(f, () => f.shape.showBar());
  const request = presentation(f);
  await until(() => presentationReceipt(f, request)?.hidden === true);
  assert.equal(f.shape.strip.visible, false);
  assert.equal(f.shape.bar.visible, true);
  assert.equal(f.shape.pane.getComputedLayout().top, 0);
  assert.equal(f.shape.pane.getComputedLayout().height, 39);
  assert.deepEqual(overlay.geometry, { left: 2, top: 2, width: 30, height: 4 });
});

test("v2 native strip refuses an absolute main column with an extra normal-flow region", async t => {
  const f = await stripFixture(t);
  f.shape.showBar();
  const initial = f.reports.at(-1).nativeTabs.layoutGeneration;
  // Make the real main column absolute and insert a separate normal-flow child before the bar:
  // its filtered flow no longer starts at the verified main chain, so hiding must fail closed.
  f.shape.row.positionType = 2;
  const extra = new f.shape.Box("column", 120, 39);
  extra.parent = f.shape.app;
  f.shape.app.children.splice(1, 0, extra);
  f.shape.renderer.requestRender();
  await until(() => f.reports.at(-1).nativeTabs.layoutGeneration > initial);
  const request = presentation(f);
  await until(() => !!presentationReceipt(f, request));
  assert.equal(presentationReceipt(f, request).hidden, false);
  assert.equal(f.shape.strip.visible, true);
});

for (const withBar of [false, true]) test(`v2 native strip allows hide with an explicit absolute overlay before main (${withBar ? "bar" : "full height"})`, async t => {
  const f = await stripFixture(t);
  const overlay = new f.shape.Box("column", 30, 4);
  overlay.positionType = 2; overlay.geometry = { left: 2, top: 2, width: 30, height: 4 };
  overlay.parent = f.shape.app;
  f.shape.app.children.unshift(overlay);
  if (withBar) f.shape.showBar();
  const initial = f.reports.at(-1).nativeTabs.layoutGeneration;
  f.shape.renderer.requestRender();
  await until(() => f.reports.at(-1).nativeTabs.layoutGeneration > initial);
  const request = presentation(f);
  await until(() => !!presentationReceipt(f, request));
  assert.equal(presentationReceipt(f, request).hidden, true);
  assert.equal(f.shape.strip.visible, false);
  assert.equal(f.shape.pane.getComputedLayout().top, 0);
  assert.equal(f.shape.pane.getComputedLayout().height, withBar ? 39 : 40);
});

for (const invalid of ["multirow", "narrow", "offset", "unknownMethod", "multiple", "reordered"]) test(`v2 native strip rejects an unverified DevTools bar ${invalid}`, async t => {
  const f = await stripFixture(t), bar = f.shape.showBar();
  const initial = f.reports.at(-1).nativeTabs.layoutGeneration;
  await until(() => f.reports.at(-1).nativeTabs.layoutGeneration > initial);
  if (invalid === "multirow") bar.layoutGeometry = { left: 0, top: 38, width: 120, height: 2 };
  if (invalid === "narrow") bar.layoutGeometry = { left: 0, top: 39, width: 119, height: 1 };
  if (invalid === "offset") bar.layoutGeometry = { left: 0, top: 38, width: 120, height: 1 };
  // A renderable without the verified position API must fail closed.
  if (invalid === "unknownMethod") bar.getPositionType = undefined;
  if (invalid === "multiple") { const twin = new f.shape.Box("row", 120, 1); twin.geometry = { left: 0, top: 39, width: 120, height: 1 }; f.shape.app.add(twin); }
  // Reordering the auxiliary region before the main column no longer matches the chain.
  if (invalid === "reordered") f.shape.app.children = [bar, f.shape.row];
  f.shape.renderer.requestRender();
  await pause(40);
  const request = presentation(f);
  await until(() => !!presentationReceipt(f, request));
  assert.equal(presentationReceipt(f, request).hidden, false);
  assert.equal(f.shape.strip.visible, true);
});

test("embedded plugin stays inside the production launch source budget", () => {
  const generated = script.replaceAll("__MUXHAVEN_BRIDGE_OPTIONS__", JSON.stringify({ bridgeID: "00000000-0000-0000-0000-000000000002" }));
  assert.ok(Buffer.byteLength(generated) < 65536, "production launch refuses an oversized generated plugin");
});

test("v2 native strip reload keeps report and generation counters increasing", async t => {
  const f = await stripFixture(t), before = f.reports.at(-1), request = presentation(f);
  await until(() => presentationReceipt(f, request)?.hidden);
  f.disposers.forEach(dispose => dispose()); await until(() => f.shape.strip.visible);
  const afterDispose = f.reports.length;
  f.disposers.push(f.makeBridge().setup(f.sdk.api));
  await until(() => f.reports.length > afterDispose && f.reports.at(-1)?.nativeTabs?.complete);
  const next = f.reports.at(-1);
  assert.ok(next.sequence > before.sequence);
  assert.ok(next.selectionGeneration > before.selectionGeneration);
  assert.ok(next.nativeTabs.layoutGeneration > before.nativeTabs.layoutGeneration);
  assert.ok(next.tabAttention.scopeGeneration > before.tabAttention.scopeGeneration);
});

test("v2 native strip SDK loss restores and unknown runtime never hides", async t => {
  const f = await stripFixture(t), request = presentation(f); await until(() => presentationReceipt(f, request)?.hidden);
  f.sdk.deliver({ end: true }); await until(() => f.shape.strip.visible);
  const other = await nativeFixture(t), shape = renderer220(); other.sdk.api.renderer = shape.renderer;
  other.sdk.api.app.version = "2.5.0"; other.start(); await pause(60);
  assert.equal(other.control.connections, 0); assert.equal(shape.strip.visible, true);
});

test("v2 native tabs composite request identities cannot collide through delimiters", async t => {
  const f = await nativeFixture(t), { sdk } = f;
  sdk.sessions.set("ses-b:x", { id: "ses-b:x", parentID: "ses-b" });
  sdk.permissions.set("ses-b", [{ id: "y", sessionID: "ses-b:x" }, { id: "x:y", sessionID: "ses-b" }]); f.start();
  await until(() => f.reports.at(-1)?.tabAttention?.complete);
  assert.equal(f.reports.at(-1).tabAttention.requests.length, 2);
  sdk.emit("permission.replied", { sessionID: "ses-b:x", requestID: "y" });
  await until(() => f.reports.at(-1)?.tabAttention?.requests.length === 1);
  assert.equal(f.reports.at(-1).tabAttention.requests[0].sessionID, "ses-b");
});

for (const kind of ["permission", "form"]) test(`v2 aggregate scope reconnect retires stale ${kind} overlays`, async t => {
  const f = await nativeFixture(t), { sdk } = f; f.start();
  await until(() => f.reports.at(-1)?.tabAttention?.complete);
  const item = { id: "pending", sessionID: "ses-b" };
  const source = kind === "permission" ? sdk.permissions : sdk.forms;
  source.set("ses-b", [item]);
  sdk.emit(kind === "permission" ? "permission.asked" : "form.created",
    kind === "permission" ? item : { form: item });
  await until(() => f.reports.at(-1)?.tabAttention?.requests.length === 1);
  source.clear(); // Reply occurred upstream while this client was disconnected.
  sdk.deliver({ error: true });
  await until(() => !f.reports.at(-1)?.tabAttention?.complete);
  await until(() => f.reports.at(-1)?.tabAttention?.complete);
  assert.deepEqual(f.reports.at(-1).tabAttention.requests, []);
  assert.equal(f.reports.at(-1).outcome, undefined);
});

test("v2 aggregate scope recovers from activity expiry without changing tab roots", async t => {
  let now = 1000;
  const f = await nativeFixture(t, { now: () => now }); f.start();
  await until(() => f.reports.at(-1)?.tabAttention?.complete);
  const generation = f.reports.at(-1).tabAttention.scopeGeneration;
  now += 45001;
  await until(() => !f.reports.at(-1)?.tabAttention?.complete);
  now += 501; f.sdk.activity();
  await until(() => f.reports.at(-1)?.complete && f.reports.at(-1)?.tabAttention?.complete);
  assert.equal(f.reports.at(-1).tabAttention.scopeGeneration, generation);
  assert.equal(f.reports.at(-1).outcome, undefined);
});

test("v2 aggregate scope rejects a read started before its gap", async t => {
  let now = 1000;
  const f = await nativeFixture(t, { now: () => now }), { sdk } = f; f.start();
  await until(() => f.reports.at(-1)?.tabAttention?.complete);
  let release;
  sdk.api.client.permission.request.list = () => new Promise(resolve => { release = resolve; });
  sdk.sessions.set("ses-child-b", { id: "ses-child-b", parentID: "ses-b" });
  sdk.emit("session.created", { sessionID: "ses-child-b", parentID: "ses-b" });
  await until(() => !!release);
  sdk.emit("permission.asked", { id: "invalid", sessionID: "ses-b" }, { id: "malformed" });
  await until(() => !f.reports.at(-1)?.tabAttention?.complete);
  release({ data: [{ id: "old", sessionID: "ses-b" }] });
  await pause(80);
  assert.equal(f.reports.at(-1).tabAttention.complete, false, "A pre-gap read cannot restore authority");
  sdk.api.client.permission.request.list = async () => ({ data: [] });
  now += 501; sdk.activity();
  await until(() => f.reports.at(-1)?.tabAttention?.complete);
  assert.deepEqual(f.reports.at(-1).tabAttention.requests, []);
});

test("v2 delayed initial upstream activity cannot strand a resumed snapshot", async t => {
  const f = await fixture(t), sdk = v2Fixture({ live: false });
  f.disposers.push(f.plugin.setup(sdk.api));
  // The resumed root can hydrate before the first SSE activity callback.
  // Let multiple local polls run before admitting live transport evidence.
  await pause(100);
  assert.ok(f.reports.every(report => !report.complete));
  sdk.activity();
  await until(() => f.reports.at(-1)?.complete && f.reports.at(-1)?.rootSessionID === "ses-a");
  assert.equal(f.reports.at(-1).outcome, undefined);
});

test("v2 review regression: new child delta during snapshot must prevent false complete idle", async t => {
  const f = await fixture(t, { heartbeatMilliseconds: 10000 }), sdk = v2Fixture();
  let release;
  sdk.api.client.form.list = () => new Promise(resolve => { release = resolve; });
  f.disposers.push(f.plugin.setup(sdk.api));
  await until(() => !!release);
  sdk.sessions.set("ses-late", { id: "ses-late", parentID: "ses-a" });
  sdk.statuses.set("ses-late", "running");
  sdk.emit("session.execution.started", { sessionID: "ses-late" });
  await pause(30);
  sdk.api.client.form.list = async () => ({data: []});
  release({ data: [] });
  await until(() => f.reports.some(r => r.complete));
  assert.equal(f.reports.at(-1).activity, "working");
  assert.ok(f.reports.at(-1).activeSessionIDs.includes("ses-late"));
});

test("v2 review regression: retired child replay cannot resurrect permanent busy state", async t => {
  const f = await fixture(t), sdk = v2Fixture();
  f.disposers.push(f.plugin.setup(sdk.api));
  await until(() => f.reports.at(-1)?.complete);
  sdk.sessions.set("ses-child", {id:"ses-child", parentID:"ses-a"});
  sdk.statuses.set("ses-child", "running");
  const start = sdk.emit("session.execution.started", {sessionID:"ses-child"});
  await until(() => f.reports.at(-1)?.activeSessionIDs.includes("ses-child"));
  sdk.statuses.delete("ses-child");
  sdk.emit("session.execution.succeeded", {sessionID:"ses-child"});
  await until(() => f.reports.at(-1)?.complete && !f.reports.at(-1).sessions.some(s => s.id === "ses-child"));
  sdk.deliver(start);
  await pause(250);
  assert.equal(f.reports.at(-1).activity, "idle");
});

test("v2 review regression: deleted retired child cannot poison all future reconciliations", async t => {
  const f = await fixture(t), sdk = v2Fixture();
  f.disposers.push(f.plugin.setup(sdk.api));
  await until(() => f.reports.at(-1)?.complete);
  const begin = f.reports.length;
  sdk.emit("session.deleted", { sessionID: "ses-already-deleted" });
  await pause(1200);
  assert.equal(f.reports.at(-1).complete, true);
});

test("v2 review regression: a retired child cannot replay a conclusion into its next active epoch", async t => {
  const f = await fixture(t), sdk = v2Fixture();
  f.disposers.push(f.plugin.setup(sdk.api)); await until(() => f.reports.at(-1)?.complete);
  sdk.sessions.set("ses-child", { id: "ses-child", parentID: "ses-a" }); sdk.statuses.set("ses-child", "running");
  const start = sdk.emit("session.execution.started", { sessionID: "ses-child" });
  await until(() => f.reports.at(-1)?.activeSessionIDs.includes("ses-child"));
  sdk.statuses.delete("ses-child"); const finish = sdk.emit("session.execution.succeeded", { sessionID: "ses-child" });
  await until(() => f.reports.at(-1)?.complete && !f.reports.at(-1).sessions.some(s => s.id === "ses-child"));
  // The next execution is discovered from fresh activity before its event is delivered.
  sdk.statuses.set("ses-child", "running"); await until(() => f.reports.at(-1)?.activeSessionIDs.includes("ses-child"));
  sdk.deliver(start); sdk.deliver(finish); await pause(150);
  assert.equal(f.reports.at(-1).activity, "working");
  assert.ok(f.reports.every(r => !r.outcome));
});

test("v2 review regression: deleted unknown native request owners cannot poison attention", async t => {
  const f = await nativeFixture(t), { sdk } = f; f.start();
  await until(() => f.reports.at(-1)?.tabAttention?.complete);
  sdk.sessions.set("ses-gone", { id: "ses-gone", parentID: "ses-b" });
  sdk.forms.set("ses-gone", [{ id: "gone-form", sessionID: "ses-gone" }]);
  sdk.emit("form.created", { form: { id: "gone-form", sessionID: "ses-gone" } });
  sdk.forms.delete("ses-gone"); sdk.sessions.delete("ses-gone"); sdk.emit("session.deleted", { sessionID: "ses-gone" });
  await pause(1200);
  assert.equal(f.reports.at(-1).tabAttention.complete, true);
  assert.deepEqual(f.reports.at(-1).tabAttention.requests, []);
});

test("v2 review regression: native unselected child attention arriving during discovery remains authoritative", async t => {
  const f = await nativeFixture(t, { heartbeatMilliseconds: 10000 }), {sdk} = f;
  const releases = [];
  sdk.api.client.form.list = () => new Promise(resolve => releases.push(resolve));
  f.start(); await until(() => releases.length >= 2);
  sdk.sessions.set("ses-late-tab-child", {id: "ses-late-tab-child", parentID: "ses-b"});
  sdk.forms.set("ses-late-tab-child", [{id:"late-form", sessionID:"ses-late-tab-child"}]);
  sdk.emit("form.created", {form:{id:"late-form", sessionID:"ses-late-tab-child"}});
  await pause(30);
  sdk.api.client.form.list = async () => ({data:[...sdk.forms.values()].flat()});
  for (const release of releases) release({data:[]});
  await until(() => f.reports.at(-1)?.complete && f.reports.at(-1)?.tabAttention?.complete);
  assert.ok(f.reports.at(-1).tabAttention.requests.some(r => r.id === "late-form"));
});
