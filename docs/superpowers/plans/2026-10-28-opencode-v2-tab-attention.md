# OpenCode v2 Tab Attention and Navigation Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Keep one OpenCode sidebar entry while detecting pending requests across its native TUI tabs and navigating to the requesting conversation on explicit user action.

**Architecture:** Add an independent launch-scoped attention projection alongside selected-conversation status. Host validates and orders pending requests; a bounded private control connection delivers authorized focus commands to the bridge, whose observed native route confirms navigation. Existing PTYs, selected-root outcomes and recovery bindings keep their current owners.

**Tech Stack:** SwiftPM tools 6.2, Swift 6 language mode, Foundation, Swift Testing, macOS 26+ on Apple Silicon, SwiftUI/AppKit, dependency-free embedded JavaScript, Node's built-in test runner and Unix sockets.

**Spec:** [Approved design](../specs/2026-10-28-opencode-v2-tab-attention-design.md). Read both files before execution. The user also approved a simulated interactive preview; it is interaction evidence, not native acceptance.

**Status:** Historical attention-only plan; do not execute unchanged. The user
subsequently requested a native top strip, plugin-only hiding and a single local
OpenCode 2.2.0 target. The
[current native-tabs plan](2026-10-28-opencode-native-tabs.md) replaces these tasks
and implements the [approved revised design](../specs/2026-10-28-opencode-native-tabs-design.md).
No tasks below have been implemented or verified by writing this plan; the old
dual-version acceptance matrix is not the current feature requirement.

## Global Constraints

- Keep exactly one sidebar entry for each Host-owned OpenCode terminal.
- Viewing a terminal, selecting a tab, typing, or acknowledging an unread notification does not resolve a request.
- Background requests update attention without moving the current TUI route automatically.
- Preserve Swift 6 isolation, macOS 26+ / Apple Silicon, Foundation-only Core and UI-free Host/Ingress; add no dependency.
- Retain exact verified OpenCode versions **2.1.4** and **2.2.0**, v1 behavior, PID/launch checks, first-turn buffering and durable-event replay protection.
- At most **128 unique sessions**, **128 pending requests** and **512 buffered deltas** across selected and attention projections; retain the **45,000-byte report / 65,536-byte ingress envelope**, **100 ms route poll**, **5-second heartbeat**, **15-second Host lease** and **45-second upstream freshness** bounds.
- Control protocol **revision 1**, fixed socket name **`b`**, **4-byte big-endian length + JSON**, at most **4,096 JSON bytes**, **32 peers**, **250 ms handshake/started-frame deadline**, **15-second authenticated idle lease** and **two-second navigation deadline**.
- One pending navigation per terminal; command sequences increase per bridge; only the current command disposition is retained. No automatic replay of a failed focus.
- Optional Host capability **`openCodeTabAttentionRevision = 1`**; keep Host wire version **1**, existing launch capability and selected-only v2 report revision **2**. New reports use revision **3** only after negotiation.
- All pending attention is live launch state, never a persisted recovery descriptor. The UI consumes Host presentation data, never raw PTY output.
- English identifiers/comments/docs; user-facing copy uses `Strings`, `en.lproj` and `zh-Hans.lproj`.
- Preserve unrelated changes, user terminals, launch configuration and notify/hook chains. No global configuration edits, installs, Host replacement, forced termination or release.
- Run commands from the package root. Apply red-green-refactor; use controlled external boundaries and synthetic fixtures, never real accounts in automated tests.

## Review Focus

1. Two roots reuse the same native request ID: replying in one must not clear the other; tests in Tasks 1, 2 and 5.
2. A tab is closed after a click, or control moves to another client while focus is pending: never reopen it or continue a stale control operation; tests in Tasks 6–8 and 11.
3. GUI reconnect or Host restart exposes stored catalogue rows: old pending requests must not become live attention; tests in Tasks 2 and 8.
4. Sidebar selection and tap handlers both fire, or the already-selected row is activated by keyboard: produce one explicit navigation without treating catalogue refresh as a click; tests in Task 11.
5. Embedded bridge growth reaches the existing **65,536-byte generated source limit**, or the new socket cannot start: report a concrete unavailable feature while preserving existing status/process behavior; tests in Tasks 3, 4 and 12.

---

## Execution baseline and file map

This document and its spec are on `hao/cwt/opencode-v2-tab-attention-design`, whose
product source predates v2. Plan signatures/paths were checked read-only against
local commit `258312a`, which contains `bf336ff` (v2 integration), `d9604ec`
(first-turn repair) and `258312a` (2.2.0 support).

At execution time, inspect current refs/worktrees, use the worktree skill if
isolation is needed, and create a focused `hao/cwt/` implementation branch from
the current reviewed integration base containing all three commits. Bring only
this plan/spec onto it. Do not change another chat's worktree, reset this checkout,
copy its unrelated untracked documents, or implement v2 again in the old base.
Record the actual execution base and running-product identities in the report.

Paths in the tasks are repository-relative; use these existing roots:

| Area | Existing root and focused additions |
| --- | --- |
| Contracts | `Packages/MuxHavenCore/Sources/MuxHavenCore/`: add `OpenCodeAttention.swift` and `OpenCodeBridgeControl.swift`; extend the existing snapshot/catalogue/runtime contracts. |
| Host state | `Packages/MuxHavenHost/Sources/MuxHavenHost/Harness/`: add `OpenCodeAttentionReducer.swift` and `OpenCodeAttentionNavigator.swift`; keep selected-result logic in `OpenCodeBridgeState.swift`. |
| Control transport | `Packages/MuxHavenHost/Sources/MuxHavenHost/StatusIngress/OpenCodeBridgeControlServer.swift`; reuse socket/directory primitives without broadening the general status-ingress protocol. |
| Bridge/launch | `Packages/MuxHavenIngress/Sources/MuxHavenIngress/OpenCodeBridgeScript.swift`, existing launch/configuration paths and Host runtime wiring; one embedded production source. |
| Mac UI | Existing attention/notifier/sidebar/status files; add `Apps/MuxHavenMac/AppModel+OpenCodeAttention.swift` for pending navigation ownership. |
| Tests | Corresponding `Packages/*/Tests`, `Tests/MuxHavenMacTests`, `scripts/opencode-bridge/bridge.test.mjs` and native smoke-tool tests. |

For every task changing Swift, including the embedded JavaScript string, run
`swift test` and `swift build` after the focused green check. Tasks changing Mac
UI/resources also run `swift build --product MuxHavenMac`. These are task
verification requirements; they have not been run during planning.

## Task 1: Define structural attention and control contracts

**Files:** Create Core `OpenCodeAttention.swift`, `OpenCodeBridgeControl.swift`;
modify Core `OpenCodeBridgeSnapshot.swift`, `TerminalSession.swift`;
create `Packages/MuxHavenCore/Tests/MuxHavenCoreTests/OpenCodeAttentionTests.swift`
and `OpenCodeBridgeControlTests.swift`.

**Interfaces:** Produce public `Codable`, `Equatable`, `Sendable` values below;
keys and request kind also conform to `Hashable`.

- `OpenCodeRequestKind: String { permission, form }`.
- `OpenCodeAttentionKey(bridgeID: UUID, kind: OpenCodeRequestKind, requestID: String, sessionID: HarnessSessionID)`.
- `OpenCodeAttentionTarget(key: OpenCodeAttentionKey, rootSessionID: HarnessSessionID, firstObservedAt: Date, admissionOrder: UInt64)`.
- `OpenCodeAttentionState(bridgeID: UUID, scopeGeneration: UInt64, selectedSessionID: HarnessSessionID?, complete: Bool, navigationAvailable: Bool, targets: [OpenCodeAttentionTarget])`; computed `oldest: OpenCodeAttentionTarget?` orders by first-observed time then admission order.
- Optional `TerminalSession.openCodeAttention: OpenCodeAttentionState?`.
- `OpenCodeBridgeSnapshot.TabAttention(scopeGeneration: UInt64, rootSessionIDs: [String], sessions: [Session], requests: [TabRequest], complete: Bool)`; `TabRequest(id: String, kind: OpenCodeRequestKind, sessionID: String, rootSessionID: String)`; optional snapshot property `tabAttention`.
- `OpenCodeAttentionNavigation(id: UUID, bridgeID: UUID, scopeGeneration: UInt64, key: OpenCodeAttentionKey)` and `OpenCodeFocusCommand(sequence: UInt64, terminalID: TerminalSessionID, request: OpenCodeAttentionNavigation)`.
- `OpenCodeFocusReceipt(commandID: UUID, sequence: UInt64, disposition: Disposition, selectedSessionID: HarnessSessionID?)`; dispositions `confirmed`, `staleTarget`, `unavailable`, `cancelled`.
- `OpenCodeAttentionNavigationError: String, Error, Codable { unsupported, unavailable, staleTarget, readOnly, cancelled, unconfirmed }`.
- `OpenCodeBridgeControlMessage`: `hello(terminalID:bridgeID:providerVersion:)`, `welcome`, `focus(OpenCodeFocusCommand)`, `cancel(commandID:sequence:)`, `receipt(OpenCodeFocusReceipt)`. Wire JSON is `{ "revision": 1, "type": <case-name>, "body": <named-fields> }`; UUID/terminal/session IDs inside this private protocol are plain strings.
- `OpenCodeBridgeControlWire.encode(_ message: OpenCodeBridgeControlMessage) throws -> Data` returns framed bytes; `decode(_ payload: Data) throws -> OpenCodeBridgeControlMessage` accepts JSON payload only. Reject unknown revisions/tags, zero/oversized frames, malformed IDs and direction violations at the receiving boundary.

- [ ] **1. Write failing tests** for missing optional legacy fields, round trips, key collision isolation and 4,096/4,097-byte limits. Include:

  ```swift
  @Test func requestIdentityIncludesOwningSession() {
      let bridge = UUID()
      let a = OpenCodeAttentionKey(bridgeID: bridge, kind: .permission,
          requestID: "p", sessionID: HarnessSessionID("ses-a"))
      let b = OpenCodeAttentionKey(bridgeID: bridge, kind: .permission,
          requestID: "p", sessionID: HarnessSessionID("ses-b"))
      #expect(Set([a, b]).count == 2)
  }
  ```

- [ ] **2. Run** `swift test --filter 'OpenCodeAttentionTests|OpenCodeBridgeControlTests'`; observe missing-contract failures, not an unrelated baseline failure.
- [ ] **3. Implement** these values and bounded wire encoding; validate UTF-8 byte lengths with existing ID rules. Keep frame buffering and process ownership out of Core.
- [ ] **4. Run** the focused command and the common Swift checks; require no failures.
- [ ] **5. Commit** only Task 1 files as `feat(core): define OpenCode tab attention contracts`.

## Task 2: Validate and publish independent Host attention

**Files:** Create Host `Harness/OpenCodeAttentionReducer.swift`; modify
`Harness/OpenCodeBridgeState.swift`, `Status/TerminalStatusRouter.swift`,
`Terminal/HostedTerminal.swift`, `Persistence/PersistentTerminalHost.swift`;
create Host tests `OpenCodeTabAttentionTests.swift`; extend
`PersistentTerminalHostTests.swift` and `OpenCodeBridgeTests.swift`.

**Interfaces:** `OpenCodeAttentionReducer.init(bridgeID: UUID)`;
`mutating apply(_ report: OpenCodeBridgeSnapshot, at: Date) throws`;
`mutating monitoringGap()`, `mutating setNavigationAvailable(_ available: Bool)`;
`state: OpenCodeAttentionState?`. Router publishes `openCodeAttention` separately
from its selected `activity`. Use existing terminal serial-queue ownership.

- [ ] **1. Write failing tests** named `backgroundRequestDoesNotRebindSelectedRoot`, `replyCannotClearAnotherOwnerWithSameID`, `selectionChangePreservesRequestAge`, `incompleteSnapshotPreservesStalePending`, `newScopeRetiresOnlyRemovedRoots`, `persistedCatalogueCannotRestoreLiveAttention`. Synthetic test fixtures must encode production snapshot values with an A selected root, B/C roots and a child of B; never create their own status reducer. Pin the main result:

  ```swift
  // After the production router consumes A-working / B-pending reports:
  #expect(router.activity?.status.boundSession == HarnessSessionID("ses-a"))
  #expect(router.openCodeAttention?.oldest?.key.sessionID == HarnessSessionID("ses-b"))
  #expect(router.openCodeAttention?.targets.count == 2)
  ```

- [ ] **2. Run** `swift test --filter 'OpenCodeTabAttentionTests|PersistentTerminalHostTests|OpenCodeBridgeTests'`; observe the specific missing projection/incorrect behavior.
- [ ] **3. Implement** revision-3 recognition and independent attention validation: matching bridge/version, increasing report sequence, nondecreasing scope generation, unique verified roots, acyclic ancestry, per-request root membership and global limits. Scope additions may arrive while selected-state hydration is incomplete. Preserve the old selected-state validation/results.
- [ ] **4. Implement** stable first-observed ordering and publish through `HostedTerminal.statusChanged()`. Do not reset attention on ordinary route changes or input. On gap retain stale targets with `complete = false`; explicit launch disposal/end clears live state. Strip `openCodeAttention` from store writes and from records loaded as interrupted/history, while retaining it in the live catalogue.
- [ ] **5. Run** focused and common Swift checks; also assert selected-root recovery descriptors and first-turn results are unchanged.
- [ ] **6. Commit** Task 2 files as `feat(host): track OpenCode tab requests independently`.

## Task 3: Add the private Host control listener and lifecycle

**Files:** Create Host `StatusIngress/OpenCodeBridgeControlServer.swift`; modify
Host `HostRuntime.swift`, `LocalTerminalHost.swift`, `Terminal/HostedTerminal.swift`,
`ShellIntegration/ZshIntegration.swift`; modify Ingress `OpenCodeBridgeLaunch.swift`
and Core `StatusIngressMessage.swift`; create Host tests
`OpenCodeBridgeControlServerTests.swift`; extend `HostRuntimeTests.swift`,
`OpenCodeBridgeLaunchTests.swift` and `OpenCodeV2LaunchTests.swift`.

**Interfaces:** `OpenCodeBridgeControlServer.init(socketURL: URL, onMessage: @escaping @Sendable (UUID, OpenCodeBridgeControlMessage) -> Void, onClose: @escaping @Sendable (UUID) -> Void)`;
`start() throws`, `stop()`, `send(_ message: OpenCodeBridgeControlMessage, to peer: UUID) throws`,
`close(_ peer: UUID)`, `renewLease(_ peer: UUID)`.
HostRuntime adds `bridgeControlSocket: URL` for root child `b`;
`MuxHavenEnvironment.openCodeControlSocket = "MUXHAVEN_OPENCODE_CONTROL_SOCKET"`.
Transport peer UUID is connection identity; it is not a terminal/conversation ID.

- [ ] **1. Write failing tests** for 0600 socket/0700 directory, identity-pinned cleanup, wrong/replaced filesystem entry, 32 admitted peers, fragmented 4-byte headers, oversized payloads, 250 ms handshake/partial-frame expiry, 15-second lease renewal and idle expiry. Verify direct managed launches and zsh launches pass the same launch-only endpoint; v1 still works without it.

  In `slowHandshakeDoesNotBlockValidPeer`, capture decoded messages through the
  server's real `onMessage` callback and advance the controlled deadline:
  ```swift
  #expect(handshakeElapsed >= .milliseconds(250))
  #expect(slowPeerClosed)
  #expect(receivedMessages.contains(validHello))
  #expect(socketPermissions == 0o600)
  ```
- [ ] **2. Run** `swift test --filter 'OpenCodeBridgeControlServerTests|HostRuntimeTests|OpenCodeBridgeLaunchTests|OpenCodeV2LaunchTests'`; observe missing-listener/environment failures.
- [ ] **3. Implement** a Darwin-only bounded listener using `IngressDirectory`, socket ownership checks and nonblocking poll/write handling. Reuse stateless existing helpers; do not reuse `HostSocketConnection` unchanged because its receive loop lacks the required started-frame deadline. Reject non-owner peers before handshake decoding. Keep tests' shorter clock bounds injectable through an internal initializer, not product configuration.
- [ ] **4. Wire** listener ownership into LocalTerminalHost startup/shutdown and terminal registration. Listener startup failure records explicit navigation unavailability while leaving working status ingress intact. Authenticated leases renew only from the terminal's validated live bridge, not arbitrary channel traffic. Stop connections before removing the runtime directory; GUI detach alone does not stop the bridge.
- [ ] **5. Run** focused and common Swift checks; confirm long runtime paths fail under existing socket-path validation and cleanup does not remove a replacement inode.
- [ ] **6. Commit** Task 3 files as `feat(host): add private OpenCode focus transport`.

## Task 4: Negotiate the bridge control channel without changing status ownership

**Files:** Modify Ingress `OpenCodeBridgeScript.swift`; extend
`scripts/opencode-bridge/bridge.test.mjs` and
`Packages/MuxHavenIngress/Tests/MuxHavenIngressTests/OpenCodeBridgeLaunchTests.swift`.

**Interfaces:** Inside `createBridge`, add one lifetime-owned control client:
`startControl(onCommand)` returns `{ available(), dispose() }`, with the callback
receiving decoded focus/cancel messages. Register the real handler in Task 6;
before then reject focus explicitly. Revision-3 reports are enabled only after
the revision-1 `welcome` handshake. Retain one embedded production script/export.

- [ ] **1. Extend** the real-Unix-socket Node fixture with a bounded control endpoint and production-format handshake frames. Add tests `v2 control negotiates only for the matching owner PID`, `v2 old Host retains revision 2 reports`, `v2 control loss preserves healthy status`, `v2 disposal closes its sole control peer`.

  In `v2 old Host retains revision 2 reports`, leave the fixture control endpoint
  unavailable while continuing valid SDK activity:
  ```javascript
  assert.equal(f.reports.at(-1).revision, 2);
  assert.equal(f.reports.at(-1).complete, true);
  assert.equal(f.reports.at(-1).tabAttention, undefined);
  ```
- [ ] **2. Run** `node --test --test-name-pattern='v2 control|v2 old Host|v2 disposal' scripts/opencode-bridge/bridge.test.mjs`; observe absent handshake/lifetime behavior.
- [ ] **3. Implement** framed buffering bounded to 4,096 bytes, known message tags/directions, one connection per invocation, callback delivery and disposal. A failed connection may reconnect on the existing five-second heartbeat; do not add a timer, retry worker, second status subscription or automatic command replay.
- [ ] **4. Add** a generated-artifact test asserting the replaced production source stays strictly below **65,536 UTF-8 bytes** and preserves plugins/configuration. Keep tests extracting that exact production script.
- [ ] **5. Run** the complete bridge suite and common Swift checks; require the v1, version/PID, upstream-loss and replay cases to remain green.
- [ ] **6. Commit** Task 4 files as `feat(ingress): negotiate launch-scoped OpenCode control`.

## Task 5: Observe requests across native tabs

**Files:** Modify Ingress `OpenCodeBridgeScript.swift` and
`scripts/opencode-bridge/bridge.test.mjs`.

**Interfaces:** Produce Task 1's `tabAttention` block from a tab-scope context
independent of the selected execution context. Membership is `ui.tabs.list()`
roots plus the selected real root; permission/form reconciliation uses verified
families and existing version-specific native reads. Tabs-disabled uses only the
selected family; missing APIs retain the selected-only integration.

- [ ] **1. Write failing bridge tests** using the existing v2 fixture extended with mutable native tabs. Pin this assertion after receiving a B request while A is selected:

  ```javascript
  assert.equal(report.selectedSessionID, "ses-a");
  assert.equal(report.rootSessionID, "ses-a");
  assert.deepEqual(report.tabAttention.requests.map(r => r.sessionID), ["ses-b"]);
  assert.equal(report.outcome, undefined);
  ```

  Cover B/C and B's child, Home/dummy transitions, disabled/missing tabs, unrelated traffic, persisted shared tabs and two independent TUI launches. Also cover same request ID in two roots, reply during hydration, A -> B -> A, late removed-scope snapshots, deleted/missing parents, undefined lists, sequence gaps and 128/129-session/request plus 512/513-delta bounds.
- [ ] **2. Run** `node --test --test-name-pattern='v2 tabs' scripts/opencode-bridge/bridge.test.mjs`; prefix the added names `v2 tabs` and observe the selected-only failure.
- [ ] **3. Implement** subscription-before-hydration and bounded delta merging per scope generation, with no full-family fetch on each route poll. Explicit replies remove only their request key. Incomplete scopes retain uncertainty, and confirmed removed roots stop participating without cancelling their work. Background starts/conclusions never enter selected-root execution/result reducers.
- [ ] **4. Run** all bridge tests and common Swift checks; verify first-turn, durable cursor and selected outcome tests were not weakened to obtain a pass.
- [ ] **5. Commit** Task 5 files as `feat(opencode): observe attention across native tabs`.

## Task 6: Execute focus only for a fresh pending target and confirm the native route

**Files:** Modify Ingress `OpenCodeBridgeScript.swift` and
`scripts/opencode-bridge/bridge.test.mjs`.

**Interfaces:** Bind Task 4's command callback to
`handleFocus(command: OpenCodeFocusCommand)` and `handleCancel(commandID, sequence)`
inside the v2 bridge. Emit Task 1's receipt on the control connection after actual
route confirmation; `selectedSessionID` must be the request owner's exact ID.

- [ ] **1. Write failing tests** with a controllable native router: `v2 focus waits for the observed route`, `v2 focus never reopens a closed root`, `v2 focus navigates a verified child`, `v2 focus rejects an old scope or launch`, `v2 focus deduplicates the current command`, `v2 focus cancellation prevents a later route action`. Assert that `ui.tabs.focus` returning `true` without a route change produces no confirmed receipt.

  In the route-confirmation test, capture the wire receipts and the native
  focus-call arguments; after the delayed router actually reaches B:
  ```javascript
  assert.equal(receiptsBeforeRouteChange.length, 0);
  assert.deepEqual(nativeFocusCalls, ["ses-b"]);
  assert.equal(receipts.at(-1).disposition, "confirmed");
  assert.equal(receipts.at(-1).selectedSessionID, "ses-b");
  ```
- [ ] **2. Run** `node --test --test-name-pattern='v2 focus' scripts/opencode-bridge/bridge.test.mjs`; observe missing navigation/receipt behavior.
- [ ] **3. Implement** exact launch/scope/request membership checks immediately before navigation. For a root call `ui.tabs.focus(rootID)` after verifying it remains open; for a child focus its root then `ui.router.navigate({ type: "session", sessionID: ownerID })`. Tabs-disabled may navigate inside the verified selected family. Do not answer requests or synthesize keyboard bytes.
- [ ] **4. Implement** one pending command and increasing command sequence. Repeat the current command's disposition, reject older sequences, and discard late receipts after cancel/disposal. Confirm only the observed exact route. Resolve B without automatically moving to C; leave the next switch to the next user action.
- [ ] **5. Run** all bridge tests and common Swift checks; assert no navigation occurs on request arrival, reconciliation, replay or status heartbeat.
- [ ] **6. Commit** Task 6 files as `feat(opencode): confirm explicit attention navigation`.

## Task 7: Coordinate Host navigation deadlines and validated bridge receipts

**Files:** Create Host `Harness/OpenCodeAttentionNavigator.swift`; modify
`LocalTerminalHost.swift`, `Status/TerminalStatusRouter.swift`,
`Terminal/HostedTerminal.swift`; create Host `OpenCodeAttentionNavigationTests.swift`.

**Interfaces:** A terminal-queue-owned `OpenCodeAttentionNavigator` has
`init(queue: DispatchQueue, attention: @escaping () -> OpenCodeAttentionState?, peer: @escaping () -> UUID?, send: @escaping @Sendable (OpenCodeBridgeControlMessage, UUID) throws -> Void)`;
`begin(_ request: OpenCodeAttentionNavigation, completion: @escaping @Sendable (Result<Void, OpenCodeAttentionNavigationError>) -> Void)`,
`receive(_ receipt: OpenCodeFocusReceipt, from peer: UUID)`,
`cancel(_ commandID: UUID)` and `invalidate()`. Keep injected clock/deadline
controls internal to tests. LocalTerminalHost uses a checked continuation and
enqueues begin/cancel/receipt on the existing terminal queue; no new isolation
escape or synchronous queue wait is needed. No public client chooses a peer.

- [ ] **1. Write failing tests** through a fake external control peer: one pending command, matching/current receipt succeeds, wrong peer/launch/command/sequence/route cannot confirm, no receipt at two seconds throws `.unconfirmed`, stale target throws `.staleTarget`, bridge loss throws `.unavailable`. Verify a second command cancels the first, and monitor loss, control revocation and launch end invalidate waiters.

  In `unconfirmedRouteExpiresAtTwoSeconds`, capture the `begin` completion result
  and advance the injected clock to the deadline:
  ```swift
  #expect(completionBeforeDeadline == nil)
  #expect(completionAtDeadline == .failure(.unconfirmed))
  #expect(dispatchedFocusCommands.count == 1)
  ```
- [ ] **2. Run** `swift test --filter OpenCodeAttentionNavigationTests`; observe absent navigator behavior.
- [ ] **3. Implement** revalidation before dispatch, command sequencing and receipts against the verified pending owner's native session. Recompute an already-resolved target once before dispatch; after dispatch never substitute a different target. Control loss revokes the operation even if its terminal is still visible.
- [ ] **4. Implement** cancellation/deadline cleanup on the owning queue. A deadline after dispatch reports unconfirmed navigation; do not undo native route changes or replay the command. Do not synchronously wait on the terminal queue from socket callbacks.
  The async LocalTerminalHost wrapper checks cancellation before enqueueing and
  uses `withTaskCancellationHandler` to enqueue cancellation for its command ID.
- [ ] **5. Run** focused and common Swift checks; use controlled clocks/continuations so boundary tests do not depend on sleep races.
- [ ] **6. Commit** Task 7 files as `feat(host): coordinate confirmed OpenCode attention focus`.

## Task 8: Expose capability-gated navigation through local and service clients

**Files:** Modify Host `TerminalHost.swift`, `LocalTerminalHost.swift`,
`Persistence/PersistentTerminalHost.swift`, `Service/HostWire.swift`,
`Service/HostRPCServer.swift`, `Service/RemoteTerminalHost.swift`;
modify Core `RuntimeBuildIdentity.swift`;
extend Host `HostRPCTests.swift`, `OpenCodeAttentionNavigationTests.swift`,
and Core `StatusCompatibilityTests.swift`.

**Interfaces:** Public TerminalHost method
`focusOpenCodeAttention(_ terminalID: TerminalSessionID, request: OpenCodeAttentionNavigation) async throws`;
default implementation throws `.unsupported`, not success. Add typed
`TerminalHostError.openCodeAttentionNavigation(OpenCodeAttentionNavigationError)`.
Wire operation `focusOpenCodeAttention(TerminalSessionID, UUID, OpenCodeAttentionNavigation)`
carries the controlling attachment. Hello/runtime info add optional
`openCodeTabAttentionRevision: Int?`. PersistentTerminalHost forwards to the live
local terminal without persisting the command or target.

- [ ] **1. Write failing tests** for absent legacy capabilities, service/local equivalence, wrong generation, stale attachment and another client's control grant. Assert an old Host receives **zero** new operation frames and still supports list/attach/input/resize. Simulate a Host restart and ensure stale request targets cannot be reused.

  In `legacyHostNeverReceivesAttentionOperation`, capture operation tags at the
  fake old-service boundary after a new client requests focus:
  ```swift
  #expect(navigationError == .unsupported)
  #expect(receivedOperationTags.contains("focusOpenCodeAttention") == false)
  #expect(existingTerminal.process.isLive)
  ```
- [ ] **2. Run** `swift test --filter 'HostRPCTests|OpenCodeAttentionNavigationTests|StatusCompatibilityTests'`; observe missing operation/capability behavior.
- [ ] **3. Implement** capability validation before enum encoding. RemoteTerminalHost resolves its existing synchronized controlling attachment just as input does; HostRPCEngine checks that client/attachment still owns control. Recheck it immediately before terminal dispatch. Cancellation uses the request's existing cancellation lifecycle, not a second unbounded operation queue.
  Track each active focus Task by terminal/attachment in the RPC engine; revoking
  that grant or removing the client cancels its Task and therefore the queue-owned
  navigator. Preserve the normal input/control paths.
- [ ] **4. Implement** runtime capability propagation without incrementing the baseline's selected-status revision solely for this optional feature. Old clients continue receiving compatible catalogue fields and no new error enum for old operations. Listener/handshake failures are `.unavailable`; missing Host feature is `.unsupported`.
- [ ] **5. Run** focused and common Swift checks; existing temporary service-loss attachment, explicit Take Control and retained-terminal tests must remain green.
- [ ] **6. Commit** Task 8 files as `feat(host): expose capability-gated OpenCode tab focus`.

## Task 9: Display one aggregate Needs you state without changing selected activity

**Files:** Modify Core `NeedsYou.swift`, `StatusLabel.swift`;
Mac `AppModel.swift`, `Views/SidebarView.swift`, `Views/MainWindowToolbar.swift`,
`Views/SessionStatusPopover.swift`, `Views/StatusIndicatorSpec.swift`, `Strings.swift`
and both localization files; extend Core `NeedsYouTests.swift`,
`StatusPresentationTests.swift`, Mac `StatusIndicatorSpecTests.swift`,
`LocalizationTests.swift`; create Mac `OpenCodeAttentionPresentationTests.swift`.

**Interfaces:** Extend
`NeedsYou.since(activity: HarnessActivity?, read: ReadState, openCodeAttention: OpenCodeAttentionState? = nil) -> Date?`;
add `StatusLabel.label(for session: TerminalSession) -> StatusLabel` alongside the
existing nonoptional activity overload. App row, toolbar, summaries and popover use the session-aware
projection; do not mutate `HarnessActivity` to make the display wait.

- [ ] **1. Write failing tests** for A working/B waiting, read/typing/tab selection retaining attention, stale last-known pending plus degraded monitoring, last request removed, and two requests counting as one terminal in group/Dock summaries. Assert the selected `lastTurnResult` and recovery target remain unchanged.

  In `readingTerminalKeepsBackgroundRequestPending`, use the production NeedsYou
  and StatusLabel projections after `ReadState.markRead` and selected-root input:
  ```swift
  #expect(NeedsYou.since(activity: session.activity, read: read,
      openCodeAttention: session.openCodeAttention) == firstObservedAt)
  #expect(StatusLabel.label(for: session) == .waiting(since: firstObservedAt, stale: false))
  #expect(session.activity?.status.agent == .working)
  ```
- [ ] **2. Run** `swift test --filter 'NeedsYouTests|StatusPresentationTests|OpenCodeAttentionPresentationTests|StatusIndicatorSpecTests|LocalizationTests'`; observe missing aggregate precedence/read behavior.
- [ ] **3. Implement** pending-attention precedence, stable oldest request age and normal selected-activity fallback. Stale pending remains Needs you with the existing monitoring-degraded indication; details identify unverified state. Do not add sidebar children, a conversation list or another tab strip.
- [ ] **4. Add** localized unavailable/unconfirmed navigation and degraded-attention copy through Strings. All read-acknowledgement paths preserve the independent pending projection.
- [ ] **5. Run** focused, common Swift and Mac product checks; inspect a labelled demo for one row and state fallback. Label this simulated evidence.
- [ ] **6. Commit** Task 9 files as `feat(mac): surface aggregate OpenCode tab attention`.

## Task 10: Preserve request identity and visibility through notifications

**Files:** Modify Core `NotificationPolicy.swift`; Mac
`AppModel+Attention.swift`, `Notifications/AttentionNotifier.swift`;
extend Core `NotificationPolicyTests.swift`;
create Mac `OpenCodeAttentionNotificationTests.swift`.

**Interfaces:** Add optional
`AttentionTransition.openCodeTarget: OpenCodeAttentionNavigation?` with nil default;
add terminal-aware `AttentionTransition.between(_ previous: TerminalSession?, _ current: TerminalSession) -> [AttentionTransition]`.
Notifier callback becomes `open: ([AttentionTransition]) -> Void`; retain the old
session-list notification payload decoder as a compatibility input. Add the
target's structural identities only, never request contents, to new payloads.

- [ ] **1. Write failing tests** for B needing input while A is visible in the key window, an exact visible owner suppressing a banner, a second request while already waiting, replay/switch not generating new notifications, mute/coalescing behavior, legacy payloads and a resolved target falling back only inside its notified terminal.

  In `newBackgroundRequestNotifiesWhileAnotherTabIsVisible`, capture notifier
  boundary calls after delivering B twice, then a distinct C request:
  ```swift
  #expect(observedTransitions.map(\.openCodeTarget?.key.sessionID) ==
      [HarnessSessionID("ses-b"), HarnessSessionID("ses-c")])
  #expect(observedVisibility == [false, false])
  ```
- [ ] **2. Run** `swift test --filter 'NotificationPolicyTests|OpenCodeAttentionNotificationTests'`; observe terminal-only visibility/target loss.
- [ ] **3. Implement** new-request-key transitions and suppress duplicate old waiting/attention transitions for the same new request. Keep completion/failure notifications selected-root based. Same-terminal visibility alone does not suppress a background-tab request; unknown selected-session evidence remains unseen.
- [ ] **4. Implement** click-time target revalidation: original request if live, otherwise oldest current pending request of that notified terminal, otherwise plain terminal open. Combined notifications keep terminal-based oldest-first selection and existing three-second coalescing/mute rules.
- [ ] **5. Run** focused, common Swift and Mac product checks. Fake notification-center boundaries test routing; they do not establish native macOS banner delivery.
- [ ] **6. Commit** Task 10 files as `feat(notifications): route OpenCode request attention`.

## Task 11: Unify explicit row, Command-J and notification navigation

**Files:** Create Mac `AppModel+OpenCodeAttention.swift`; modify Mac
`AppModel.swift`, `AppModel+Attention.swift`, `AppModel+SessionControl.swift`,
`Views/SidebarView.swift`, `Views/SessionPageView.swift`;
create Mac `OpenCodeAttentionNavigationTests.swift` with suite name
`OpenCodeAttentionModelNavigationTests`; extend `SessionControlTests.swift`.

**Interfaces:** `AppModel.openAttention(_ id: TerminalSessionID, preferred: OpenCodeAttentionNavigation? = nil)`
owns one cancellable navigation task/intent per current terminal activation.
`open(_:)`, `openNextNeedingYou()` and notification activation call it only on
explicit user actions. `reportControl(_:controlling:)` completes a waiting intent
only after the real attachment is synchronized and controlling.

- [ ] **1. Write failing model tests** with a recording TerminalHost fake at the external boundary. Assert row activation, repeated same-row activation, Command-J and notification produce one focus request each; mere route/catalogue refresh produces none. Test combined selection/tap delivery, keyboard row activation, already-resolved targets, leaving during attach, delayed/failed attachment, cancellation and explicit read-only Take Control.

  In `replyDoesNotAutoAdvanceButRepeatedRowClickDoes`, record the fake Host's
  focus requests after opening B, resolving B, then explicitly reopening the row:
  ```swift
  #expect(focusRequestsBeforeSecondClick.map(\.key.sessionID) == [HarnessSessionID("ses-b")])
  #expect(focusRequestsAfterSecondClick.map(\.key.sessionID) ==
      [HarnessSessionID("ses-b"), HarnessSessionID("ses-c")])
  #expect(takeControlCalls.isEmpty)
  ```
- [ ] **2. Run** `swift test --filter 'OpenCodeAttentionModelNavigationTests|SessionControlTests'`; observe the missing explicit navigation/attachment lifecycle.
- [ ] **3. Implement** open -> synchronized attachment -> control check -> fresh target -> Task 8 Host call. Defer until attach is ready instead of adding a sleep/retry loop. If another client owns control, show the existing Take Control action and preserve the intent until explicit grant or cancellation; do not take control automatically.
- [ ] **4. Implement** route-change/detach/generation cancellation, error localization and idempotence for one physical activation. Do not trigger focus from `route.didSet` or automatic updates. After a provider reply, keep the current tab until another explicit activation requests the next pending target.
- [ ] **5. Run** focused, common Swift and Mac product checks. Exercise actual row re-click and Command-J with an isolated candidate; preserve active personal terminals and record exact App/Host identities.
- [ ] **6. Commit** Task 11 files as `feat(mac): jump to pending OpenCode conversations`.

## Task 12: Verify native tabs, regression boundaries and report exact evidence

**Files:** Modify `scripts/opencode-bridge/real-smoke.py`,
`scripts/opencode-bridge/tests/test_real_smoke.py`,
`scripts/opencode-bridge/README.md`, `README.md`;
create `docs/superpowers/reports/2026-10-28-opencode-v2-tab-attention.md`.

**Interfaces:** Add native smoke scenario `tab-navigation` for exact 2.1.4/2.2.0
binaries. Its disposable TUI-only driver opens seeded A/B/C native tabs and
checks the native focus/router APIs and resulting real routes, including a seeded
child. It does not claim complete Host-to-native request routing: without a native
pending request, the production Host must reject an attention focus. The driver
does not manufacture pending permission/form evidence, answer approvals, send
arbitrary terminal keys or access accounts. An isolated synthetic bridge peer
separately exercises full Host request/receipt routing and is explicitly labelled
simulated. End-to-end Host-to-native navigation for actual provider permission/form
requests is verified in the user-operated acceptance below.

- [ ] **1. Write failing import-safe Python tests** asserting new scenario classification, exact-version gating before process creation, native route observations, separately labelled synthetic control receipts, no inherited account keys, no permission-answer calls and owned cleanup on timeout. Native tab API calls must run in the real TUI driver, not a fake `setup` invocation.

  In `test_tab_navigation_rejects_wrong_version_before_startup`, provide a fake
  version executable and record only owned process-start attempts:
  ```python
  self.assertNotEqual(result.returncode, 0)
  self.assertEqual(started_host_processes, [])
  self.assertEqual(started_seed_processes, [])
  self.assertEqual(permission_reply_calls, [])
  ```
- [ ] **2. Run** `python3 -B -m unittest discover -s scripts/opencode-bridge/tests -v`; observe the missing scenario/check assertions.
- [ ] **3. Implement** the isolated native tab/route check and document the separate full-request scenarios. Retain the baseline's corrected `/api/info` health probe and existing first-turn checks. Tooling must report native-only, synthetic and account-backed evidence separately.
- [ ] **4. Run** the required automated gates from the candidate root:

  ```sh
  swift test
  swift build
  swift build --product MuxHavenMac
  node --test scripts/opencode-bridge/bridge.test.mjs
  python3 -B -m unittest discover -s scripts/opencode-bridge/tests -v
  bash scripts/app/test-build-app.sh
  git diff --check
  ```

  Inspect every exit/output. Packaging rebuilds `build/MuxHaven.app`: first inspect
  which App/Host executables are running. Respect refusal; do not stop a personal
  Host or bypass the guard. Use only an owned idle candidate under existing
  authorization. Record a blocked check as blocked, not passing.
- [ ] **5. Run** available exact native binaries using the existing flags:

  ```sh
  python3 -B scripts/opencode-bridge/real-smoke.py --host "$MUXHAVEN_TEST_HOST" --opencode "$MUXHAVEN_TEST_OPENCODE_214" --expect-version 2.1.4 --scenario tab-navigation
  python3 -B scripts/opencode-bridge/real-smoke.py --host "$MUXHAVEN_TEST_HOST" --opencode "$MUXHAVEN_TEST_OPENCODE_220" --expect-version 2.2.0 --scenario tab-navigation
  ```

  Set these task-specific variables only to verified already-available binaries.
  Missing versions remain missing evidence; do not install/upgrade to make the
  check run. Repeat selected-session/first-turn regression smoke for any version
  whose production bridge behavior changed.
- [ ] **6. Record user-operated acceptance:** A visible/B permission/C form pending;
  one sidebar row; click/Command-J/notification reaches B; handling B retains C;
  re-click reaches C; viewing/typing never resolves a request; exact child target;
  closing a tab during focus; control in another client; GUI detach/reopen; IME,
  resize, scrollback and native notifications. Read the private capture runbook
  before any probe and stop at login/trust/configuration/permission gates. Do not
  automate provider permission decisions. Give each case a pass/fail/blocked/notRun
  result and keep private payloads/paths out of the committed report.
- [ ] **7. Update** README implementation claims only to match verified behavior;
  link the design/report, distinguish existing old bridges from new launches and
  document explicit Host update requirements. Review the full branch against the
  spec, run the execution method's final review, and resolve actionable findings
  before claiming completion. Do not merge, install or release as part of this plan.
- [ ] **8. Commit** Task 12 files as `test(opencode): validate multi-tab attention navigation`.

## Coverage and handoff

| Spec requirement | Owning tasks |
| --- | --- |
| One row, oldest pending, no automatic switching | 1, 2, 9, 11 |
| Native root/child scope; Home, disabled and shared tabs | 2, 5, 6, 12 |
| Hydration races, durable gaps, limits and monitoring loss | 2, 4, 5 |
| Read state, second requests, visibility, target notifications | 9, 10, 11 |
| Private socket, lifecycle, frame deadlines and cleanup | 1, 3, 4, 7 |
| Native route confirmation, cancellation and control grants | 6, 7, 8, 11 |
| Old Host/bridge, selected results and recovery persistence | 2, 4, 8, 12 |
| Full tests, native evidence and physical acceptance limits | 12 |

Recommended execution: **Native**, because the twelve tasks share launch,
attention and control interfaces closely; one implementer can keep those
interfaces consistent, followed by the required fresh whole-branch review.
Subagent-driven execution remains available for independent per-task review.
The user must review this plan and select an execution method before product
implementation starts.
