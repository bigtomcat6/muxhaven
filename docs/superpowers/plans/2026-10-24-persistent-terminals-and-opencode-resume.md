# Persistent Terminals and OpenCode Resume Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Keep owned terminals alive across GUI exit/crash, retain every session record across Host loss, and restore OpenCode conversations with explicit consent and the original selected configuration.

**Architecture:** A SQLite-backed `PersistentTerminalHost` wraps the current PTY owner. A versioned private Unix-socket service exposes `TerminalHost` to a `RemoteTerminalHost` client. Durable workbench IDs identify records; each recreated PTY receives a new terminal ID, and the existing UI displays the record's current/last attempt with persisted metadata.

**Tech Stack:** Swift 6 / SwiftPM 6.2, Foundation, system SQLite, Darwin Unix sockets, ServiceManagement LaunchAgent, SwiftUI/AppKit.

**Spec:** `docs/superpowers/specs/2026-10-24-persistent-terminals-and-opencode-resume-design.md` (approved 2026-10-24; the user explicitly authorized immediate execution after writing this plan).

## Global Constraints

- Core is Foundation-only; Host does not import SwiftUI.
- No raw PTY forwarding, command replay, credential/environment/transcript persistence, external database dependency, tmux requirement or public control listener.
- Preserve current uncommitted work and do not stage, commit, push or install without a request.
- Keep **all** durable records until explicit removal. Runtime screen retention remains bounded at **100 ended records** and **32 live terminals**.
- GUI disconnect never terminates healthy Host-owned terminals. Recovery always creates a new `TerminalSessionID` under a stable `SessionRecordID`.
- Exact `opencode -s` recovery requires consent, validated conversation/context and the record's original configuration path. Missing files never fall back silently. Project overrides and latest original-file contents remain native behavior.
- No real Mac restart or termination of user-owned processes during acceptance without specific authorization.
- Execute inline; the user waived a further plan-review pause. A fresh whole-change reviewer is required at the end by executing-plans; no implementer subagents are used.

## Review Focus

1. A shell changes directory or data-root variables before OpenCode starts: recover the actual OpenCode context, not the shell's initial directory.
2. A library configuration is renamed/reselected/removed while a record exists: recover its stored original path or require correction, never another file implicitly.
3. A create/recovery reply is lost or a user double-clicks: exactly one current runtime attempt per workbench record.
4. A service is unreachable or version-incompatible: preserve records, show uncertainty, and do not launch a second owner or mark tasks ended.
5. A GUI exits during metadata save or termination: acknowledge only committed metadata, retain records and never broaden a reviewed termination target set.

---

### Task 1: Durable record and resume contracts

**Files:** Create Core `RetainedSession.swift`, `OpenCodeResumeContext.swift`; modify `TerminalSession.swift`, `TerminalProcessState.swift`, `NeedsYou.swift`, `HarnessActivity.swift`; tests `RetainedSessionTests.swift`.

**Interfaces:** `SessionRecordID` wraps UUID. `SessionMetadata: Codable, Equatable, Sendable` stores optional group/name, pin and ReadState. `OpenCodeLaunchContext` stores cwd plus allowlisted HOME/XDG path values. `OpenCodeResumeContext` stores session ID, launch context, evidence/time and selected configuration. `RetainedSession` stores stable record ID, latest terminal attempt, metadata, revision and end/recovery reason. Optional `TerminalSession.recordID`, `.metadata`, `.openCodeResume`, `.retentionReason` expose this projection without reusing a PTY identity. Add `.interrupted` process state and optional validated `HarnessStartup.resumeSessionID`.

- [x] Write tests proving old terminal/startup JSON decodes, record and attempt IDs remain distinct, interrupted is nonlive, resume validates IDs and selected configuration survives serialization without an environment/prompt journal.
- [x] Run `swift test --filter RetainedSessionTests`; observe missing behavior RED.
- [x] Implement the contracts and exact `-s` argv handling in `HarnessStartupArguments` for OpenCode only; reject prompt+resume ambiguity and unsupported harness recovery.
- [x] Run Core/argument tests GREEN; update exhaustive process-state switches without changing old behavior.

### Task 2: SQLite durable catalogue

**Files:** Create `Packages/CSQLite/{module.modulemap,shim.h}`, Host `Persistence/SessionStore.swift`, `Persistence/SessionStore+Queries.swift`; modify Package.swift; tests `SessionStoreTests.swift`.

**Interfaces:** `SessionStore(directory: URL)` throws; `hostID: UUID`; `save(_ record: RetainedSession) throws`, `record(terminalID:) throws -> RetainedSession?`, `record(id:)`, `page(limit:offset:)`, `count`, `remove(id:)`, `reconcile(generation: UUID)`. Keep attempts in a separate table. Store only typed metadata/attempt DTOs.

- [x] Write real temporary-SQLite regressions: committed reopen, 150 ended records retained, old-generation live attempts become interrupted, never replayed; rename/config snapshot/read state retained; schema mismatch/corruption and unsafe directory/link fail without replacing files.
- [x] Run `swift test --filter SessionStoreTests` RED.
- [x] Add system SQLite target and transactional store with WAL/FULL, private permissions, stable HostID, migrations and attempt history. Reject unsupported schema versions. Page metadata rather than loading unbounded history.
- [x] Run store tests GREEN and inspect actual file permissions and reconnect results.

### Task 3: Persisted Host lifecycle and metadata

**Files:** Create Host `Persistence/PersistentTerminalHost.swift`; modify `TerminalHost.swift`, `LocalTerminalHost.swift`; tests `PersistentTerminalHostTests.swift`.

**Interfaces:** `PersistentTerminalHost(local: LocalTerminalHost, store: SessionStore, generation: UUID)`; delegates normal TerminalHost calls. Extend TerminalHost with default legacy implementations for `updateMetadata(_:metadata:)`, `recover(_:configuration:operationID:)`, `terminateForQuit(_:)`, `loadMoreHistory()`, `moreHistoryAvailable()`. New façade persists intent before allocation, coalesces observations, retains committed records and serves latest/current terminal projections. `stopIfIdle()` refuses live tasks.

- [x] Write real Host tests: metadata/ended entries survive owner recreation; ordinary detach leaves live PTY; natural end versus quit termination reasons; new recovery attempt ID under the same record; metadata save failure visible; 150 records remain after runtime eviction.
- [x] Run focused tests RED.
- [x] Implement façade and safe terminal-to-record mapping, update subscriptions, metadata commits and paging. Observe read state in the Host so work completed while GUI absent remains discoverable.
- [x] Run Host/store tests GREEN. Assert saved rows contain no startup prompt, arbitrary argv or environment values.

### Task 4: OpenCode identity, context capture and exact recovery

**Files:** Modify Core ingress start message, `Apps/MuxHavenHook/main.swift`, Host router/HostedTerminal/monitor; create `Harness/OpenCodeRecovery.swift`; tests `OpenCodeRecoveryTests.swift`, hook/router tests.

**Interfaces:** Optional typed `OpenCodeLaunchContext` on harness start. Hook derives only cwd/HOME/XDG path values from its actual process context; direct launch derives the same from its launch spec. Session observations produce `OpenCodeResumeContext` only after validating exact ID and matching native context. `OpenCodeRecovery.validate(_:executable:configuration:) async throws` checks native session metadata with bounded output/deadline before returning a typed recovery launch.

- [x] Write tests for changed cwd/data-root, config snapshot changes/removal, unavailable config/session, child-session traffic, malformed IDs, last-confirmed confidence and both startup paths carrying `-s` plus original `OPENCODE_CONFIG`.
- [x] Run recovery/ingress tests RED.
- [x] Implement context capture without environment journaling; obtain native metadata through bounded local API/CLI calls and persist exact target/context/config together. Permit explicit session correction; never infer current TUI selection from timestamps.
- [x] Run focused tests GREEN; use isolated OpenCode 1.19.3 fixtures to establish `-s` behavior, missing-ID behavior and configuration markers without model requests or user credentials.

### Task 5: Versioned private local IPC

**Files:** Create Host `Service/HostWire.swift`, `Service/HostSocket.swift`, `Service/HostRPCServer.swift`, `Service/RemoteTerminalHost.swift`; make transport DTOs Codable; tests `HostRPCTests.swift`.

**Interfaces:** `HostServicePaths(namespace:base:)` produces short private runtime socket/lock paths. `HostRPCServer(host:paths:buildID:)` starts/stops a sole owner, peer-UID-authenticated server. `RemoteTerminalHost(paths:)` conforms to TerminalHost, performs handshake and reconnects subscriptions/attachments using fresh grants. Requests carry request ID, protocol version and Host generation; only hello is generation-free.

- [x] Write real socket tests: two clients reconnect to same PTY; client disconnect releases attachment only; create request idempotency, stale generation rejection, invalid/oversized frames, slow client bounds and ownership lock refusal; metadata/recovery errors survive transport.
- [x] Run RPC tests RED.
- [x] Implement framed Codable messages and bounded writes on independent connection queues so PTY draining never waits for a client. Cap request size at 1 MiB, snapshot at 64 MiB and queued deltas at 1 MiB; chunk transmission and reconnect/resync on discontinuity. Keep snapshots generated by the Host.
- [x] Run real socket tests GREEN, including snapshot/sequence consistency and no raw-output forwarding.

### Task 6: Background executable and macOS service packaging

**Files:** Create `Apps/MuxHavenHostService/main.swift`, `Apps/MuxHavenMac/BackgroundHostService.swift`, LaunchAgent plist; modify Package.swift, build-app.sh and packaging tests.

**Interfaces:** `muxhaven-host` thin service executable runs PersistentTerminalHost/RPC server. It supports namespace-scoped `--stop-if-idle` through authenticated RPC, never signal-by-name. Mac `BackgroundHostService.makeHost()` returns the remote client; availability uses ServiceManagement registration and namespace-specific launchd start. Expose registration/approval/mismatch errors without an in-process fallback.

- [x] Write executable/package tests: bundled helper/plist/signatures; owner lock and service-only quit independence; stop-if-idle refuses live tasks; build publication refuses either running GUI or its Host executable.
- [x] Observe RED, then implement service entrypoint and ServiceManagement registration. LaunchAgent uses background lifetime independent of the GUI, restarts failed exits, and permits successful idle exit for controlled updates.
- [x] Run build/package tests GREEN; validate service in a disposable namespace. Do not register production until final build passes and current GUI/live-work migration is handled.

### Task 7: Native retained-session UI, quit choices and recovery sheet

**Files:** Modify AppDelegate, AppModel/store/organization, Home/Session views, Strings and both localizations; create `AppModel+SessionRetention.swift`, `Views/SessionRecoverySheet.swift`; Mac tests `SessionRetentionModelTests.swift`.

**Interfaces:** Existing UI still addresses the latest runtime attempt. Persisted `recordID` joins old/new attempts; recovery routes to the new attempt without duplicating the workbench row. Model methods commit metadata through TerminalHost before publishing. Recovery sheet enumerates eligible records, confidence, cwd and actual original configuration path; exact target/context/config corrections are explicit.

- [x] Write model tests: quit decision keep/end/cancel; no automatic recovery on start/unreachability; new attempt preserves name/group/pin/read/config; failed restore stays listed; Later never deletes; only confirmed active OpenCode receives `-s`; missing sources and missing IDs remain actionable; load-more keeps older records discoverable.
- [x] Run model tests RED.
- [x] Integrate remote Host, committed metadata projection, persisted attention acknowledgement, three-action quit UI and one startup recovery sheet with Restore selected/Later. Show interrupted/connection uncertainty truthfully. Ordinary ended records retain manual reopen; live reattachment does not hot-reload config.
- [x] Run Mac model tests GREEN and inspect native UI/localizations.

### Task 8: Migration and complete runtime acceptance

**Files:** Add focused integration tests and evidence helper under this plan's private workspace; update README and create acceptance report.

- [x] Preserve current process-owned metadata before any necessary GUI transition; never claim existing in-process PTYs migrated. If live user tasks exist, prepare the final build and request specific restart/transition permission only at that point.
- [x] Run `swift test`, `swift build`, `swift build --product MuxHavenMac`, `scripts/app/test-build-app.sh`, and `git diff --check`; inspect every result.
- [x] Verify real GUI quit/reopen, owned GUI crash, owned Host crash, retained ended history, exact OpenCode recovery using two configurations, missed reply/double recovery suppression, and no provider requests solely from opening history.
- [x] Verify runtime/context capture or demonstrate truthful last-confirmed selection fallback. A real logout/reboot remains a separately authorized physical acceptance gate; do not claim it from simulated process death.
- [x] Publish only a verified local bundle after checking no active supplying executable is replaced. Keep original config library/files, workspace assignments and unrelated user processes intact.

### Task 9: Fresh whole-change review and final handoff

- [x] Prepare a patch including these new files and the pre-existing dirty baseline boundaries. Dispatch one fresh reviewer as required by executing-plans, restricted to this feature/spec/plan and the ledger's rulings.
- [x] Reproduce material findings with RED tests, fix them, run the full suite/builds again when code changes. Record remaining evidence limits rather than signing acceptance for the user.
- [x] Update report, plan checkboxes and ledger. Keep all changes uncommitted and retain evidence because it has not been committed elsewhere. Leave the verified app in a usable state, with test-only services/tasks cleaned up.

## Current handoff state

Implementation and review fixes are complete. Native GUI acceptance was completed through system screenshots and keyboard/mouse control explicitly requested by the user. Native testing found and fixed first-launch `.notFound` registration handling and launchd short-argv publication protection; regression evidence is RED then GREEN. Latest full suite: 562 tests in 66 suites PASS (110.000s), debug/Mac/release builds and packaging PASS. GUI quit/reopen, GUI/Host crashes, retained ended screen, native exact OpenCode recovery, same-file configuration reread and saved library selection passed.

The old user GUI was observed already exited; no agent command targeted it for termination. After checking no active supplying executable, the workspace bundle was rebuilt. Known `123` metadata was imported into an empty production catalogue as interrupted, preserving its name/directory/workspace with a fresh durable identity. No PTY migration or command replay occurred. Original preferences and config references were preserved. The current app is open at recovery confirmation with its idle independent Host; no user session was automatically reopened. Acceptance tasks/GUI/Host are stopped; isolated registration/catalogue/evidence are retained. No commits, push, Home Applications installation or real Mac reboot.

Remaining evidence limits: actual logout/reboot has not been exercised; history-only OpenCode selection may require explicit ID confirmation, and child-session attribution has not been fully accepted. Deferred minor focus/WAL companion findings are recorded in the report.
