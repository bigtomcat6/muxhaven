# OpenCode 2.2.0 Native Window Tabs Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Show the official OpenCode 2.2.0 TUI's native conversation tabs in MuxHaven's top chrome, retain one sidebar entry, and route explicit Needs you actions to verified pending conversations.

**Architecture:** OpenCode remains the authority for tabs, routes and conversation state inside one Host-owned PTY. Extend the launch-scoped bridge with independent tab/attention projections and bounded typed commands; Host validates evidence and attachment authorization. A presentation lease permits plugin-only strip hiding after every attached client is ready, and restores the native strip when external presentation is unavailable.

**Tech Stack:** SwiftPM tools 6.2, Swift 6, Foundation, Swift Testing, SwiftUI/AppKit, macOS 26+ on Apple Silicon, embedded dependency-free JavaScript, Node's built-in test runner and private Unix sockets.

**Spec:** [Approved native-tabs design](../specs/2026-10-28-opencode-native-tabs-design.md). Read both files. The [earlier attention-only plan](2026-10-28-opencode-v2-tab-attention.md) is historical; its tasks and dual-runtime matrix are superseded by this plan.

**Status:** Planning only. The user approved the revised design and simulated preview; no task below is implemented or verified by writing this document. Execution method remains unselected.

## Global Constraints

- Target the already-installed, unmodified official **OpenCode 2.2.0**. No second installed version, upstream patch/fork, automatic upgrade or dual-version native acceptance matrix. Preserve existing unrelated v1/legacy and older-Host behavior.
- Keep one Host-owned PTY/canonical screen and one sidebar entry per terminal. Tabs never create PTYs, control task lifetime, or substitute HarnessSessionID for TerminalSessionID.
- OpenCode owns tab membership/order, selected route, titles, drafts, scroll anchors, history and task execution. Never infer completion from native busy/unread/idle flags or missing entries.
- Keep Foundation-only Core, UI-free Host/Ingress, existing queues/actors and Swift 6 Sendable checking. No new dependency, raw-PTY UI input, general remote dispatcher or global harness configuration change.
- Native tabs stay enabled. Hide only one structurally verified **horizontal 2.2.0** renderer node by visibility; never crop rows, unmount the controller or force a user's layout configuration. Unknown runtime/layout retains native presentation.
- Titles: at most **256 UTF-8 bytes**, valid grapheme boundary, sanitized for display. No transcript/tool arguments or persisted/logged diagnostic titles; localized untitled fallback.
- Combined projections: **128 unique sessions**, **128 requests**, **512 buffered deltas**, **45,000-byte report**, **65,536-byte ingress envelope**. Incomplete/overflow is never a truncated complete list.
- Reuse the **100 ms route poll**, **five-second heartbeat**, **45-second upstream freshness**, **15-second bridge/presentation lease**. No per-frame tree scan, new polling worker or automatic command replay.
- Private control: fixed socket **`b`**, protocol **revision 1**, **4-byte big-endian length + JSON**, **4,096-byte JSON maximum**, **32 peers**, **250 ms admission/started-frame deadlines**, **15-second authenticated idle lease**.
- Keep Host wire version **1**, selected-only v2 bridge report revision **2** and existing launch capability. Negotiate optional **`openCodeTabAttentionRevision = 1`** / **`openCodeNativeTabsRevision = 1`**; negotiated bridge report revision **3** carries both new projections.
- Mutating tab commands require the synchronized controlling attachment. At most one pending command per terminal, **two-second end-to-end deadline**, increasing command sequence, cancellation on departure/detach/control/launch loss. Readiness itself never acquires input control.
- Viewing, typing, native tab selection/reordering and notification read acknowledgement never resolve requests. Background requests never steal focus; resolving one does not advance automatically.
- Preserve existing Command-T/Command-W ownership, Take Control, window dragging, sidebar toggle and session actions. Group/Dock counts remain terminal-based.
- English identifiers/comments/docs; UI uses `Strings` and both `en.lproj` / `zh-Hans.lproj`. Preserve active user terminals and unrelated work. No install, personal Host replacement, merge or release under this plan.

## Review Focus

1. An older client attaches while the TUI strip is hidden: restore before delivering its first canonical screen; inability to confirm restoration fails that attachment without ending the PTY (Tasks 7–9).
2. Reorder/close/reopen or a native keyboard action races a queued click: stable IDs and generations prevent selecting/reopening a different root or confirming a late command (Tasks 2, 5, 6, 13).
3. Home has no real conversation, or another plugin replaces the route/renderer subtree: never invent a session ID, hide a lookalike node or send a first prompt (Tasks 4, 5, 8, 10).
4. Emoji/combining/bidirectional/control characters and many long titles reach byte/width limits: preserve grapheme-safe bounded display and selected-tab access without source/report overflow (Tasks 1, 4, 10).
5. Permission/form IDs collide across roots, or a reply arrives during hydration: retain the correct oldest live request and selected-root outcome/recovery state (Tasks 2, 4, 11, 12).

---

## Baseline, ownership and file map

The design branch's product source predates the reviewed v2 implementation.
Paths/signatures below were checked read-only against local commit `258312a`,
containing `bf336ff` (v2 integration), `d9604ec` (first-turn repair) and `258312a`
(2.2.0 support). At execution inspect current refs/worktrees, select the current
reviewed integration base containing these fixes and use a focused `hao/cwt/`
branch/worktree. Bring the current design/plan onto it; never implement against
the old product base, alter another chat's checkout, reset user work or copy its
unrelated untracked documents. Record the actual execution base in the report.

The following aliases expand to exact repository-relative directories. Tasks use
`Alias/file` only as shorthand for that full path; no package is nested.

| Alias | Directory / responsibility |
| --- | --- |
| Core | `Packages/MuxHavenCore/Sources/MuxHavenCore` — values and wire contracts |
| CoreTests | `Packages/MuxHavenCore/Tests/MuxHavenCoreTests` |
| Host | `Packages/MuxHavenHost/Sources/MuxHavenHost` — validated state, commands, leases and PTY lifecycle |
| HostTests | `Packages/MuxHavenHost/Tests/MuxHavenHostTests` |
| Ingress | `Packages/MuxHavenIngress/Sources/MuxHavenIngress` — launch-only configuration and the single embedded plugin source |
| IngressTests | `Packages/MuxHavenIngress/Tests/MuxHavenIngressTests` |
| Mac | `Apps/MuxHavenMac` — native chrome, model intents, attachment readiness |
| MacTests | `Tests/MuxHavenMacTests` |

Focused additions: Core `OpenCodeNativeTabs.swift`, `OpenCodeAttention.swift`,
`OpenCodeBridgeControl.swift`; Host `Harness/OpenCodeTabState.swift`,
`Harness/OpenCodeTabCommandCoordinator.swift`, `Harness/OpenCodeTabPresentation.swift`,
`StatusIngress/OpenCodeBridgeControlServer.swift`; Mac
`AppModel+OpenCodeTabs.swift`, `Views/OpenCodeNativeTabStrip.swift`.
Keep version-specific JS helpers inside `Ingress/OpenCodeBridgeScript.swift` so
production packaging and Node fixtures continue consuming the same source.

Each task changing Swift runs its focused red/green check, then **`swift test`
and `swift build`** from the root. Embedded bridge changes also run the complete
**`node --test scripts/opencode-bridge/bridge.test.mjs`** suite. Mac changes add
**`swift build --product MuxHavenMac`** and the affected native interaction.
These common gates are required execution work, not planning evidence.

## Task 1: Define independent tab, attention and typed control values

**Files:** Create Core `OpenCodeNativeTabs.swift`, `OpenCodeAttention.swift`,
`OpenCodeBridgeControl.swift`; modify Core `OpenCodeBridgeSnapshot.swift`,
`TerminalSession.swift`; create CoreTests `OpenCodeNativeTabsTests.swift`,
`OpenCodeAttentionTests.swift`, `OpenCodeBridgeControlTests.swift`.

**Interfaces:** Public values are Codable/Equatable/Sendable; identities are Hashable.

- `OpenCodeNativeTab(sessionID: HarnessSessionID, title: String, active: Bool, busy: Bool, attention: Bool, unread: OpenCodeTabUnread?)`; unread is `.activity` / `.error`.
- `OpenCodeNativeRoute`: `.home`, `.session(HarnessSessionID)`, `.other`; other routes cannot authorize hiding.
- `OpenCodeNativeTabsSnapshot(layoutGeneration: UInt64, enabled: Bool, route: OpenCodeNativeRoute, tabs: [OpenCodeNativeTab], canCreate: Bool, canReopen: Bool, complete: Bool)`; optional `OpenCodeBridgeSnapshot.nativeTabs`.
- `OpenCodeNativeTabsState(bridgeID: UUID, reportSequence: UInt64, snapshot: OpenCodeNativeTabsSnapshot, controlsAvailable: Bool, presentation: OpenCodeTabPresentationMode)`; mode `.native`, `.preparing`, `.external`; optional `TerminalSession.openCodeNativeTabs` is live only.
- `OpenCodeAttentionKey(bridgeID: UUID, kind: OpenCodeRequestKind, requestID: String, sessionID: HarnessSessionID)`; kind `.permission` / `.form`.
- `OpenCodeAttentionTarget(key: OpenCodeAttentionKey, rootSessionID: HarnessSessionID, firstObservedAt: Date, admissionOrder: UInt64)` and `OpenCodeAttentionState(bridgeID: UUID, scopeGeneration: UInt64, complete: Bool, navigationAvailable: Bool, targets: [OpenCodeAttentionTarget])`, computed `oldest`.
- `OpenCodeBridgeSnapshot.TabAttention(scopeGeneration: UInt64, rootSessionIDs: [String], sessions: [Session], requests: [TabRequest], complete: Bool)`; TabRequest contains `id`, typed `kind`, `sessionID`, `rootSessionID`; optional `tabAttention`. Optional `TerminalSession.openCodeAttention`.
- `OpenCodeAttentionNavigation(bridgeID: UUID, scopeGeneration: UInt64, key: OpenCodeAttentionKey)`.
- `OpenCodeTabOperation`: `.select(HarnessSessionID)`, `.focusAttention(OpenCodeAttentionNavigation)`, `.new`, `.close(HarnessSessionID)`, `.move(sessionID: HarnessSessionID, before: HarnessSessionID?)`, `.reopen`. Nil `before` means end; indices never cross the boundary as identity.
- `OpenCodeTabCommand(id: UUID, bridgeID: UUID, layoutGeneration: UInt64, sequence: UInt64, operation: OpenCodeTabOperation)` and `OpenCodeTabReceipt(commandID: UUID, bridgeID: UUID, sequence: UInt64, disposition: OpenCodeTabDisposition, observedReportSequence: UInt64?)`; disposition `.confirmed`, `.staleTarget`, `.unavailable`, `.cancelled`.
- `OpenCodeTabError: Error, Codable`: `.unsupported`, `.unavailable`, `.staleTarget`, `.readOnly`, `.cancelled`, `.unconfirmed`.
- `OpenCodeTabPresentationRequest(bridgeID: UUID, layoutGeneration: UInt64, presentationSequence: UInt64, mode: OpenCodeTabPresentationMode, expiresAtMilliseconds: Int64?)` and `OpenCodeTabPresentationReceipt(bridgeID: UUID, layoutGeneration: UInt64, presentationSequence: UInt64, restored: Bool, hidden: Bool)`. External mode requires the earliest client-lease expiry as Unix milliseconds; native restoration needs no expiry. `.preparing` is Host state, never a renderer mutation.
- `OpenCodeBridgeControlMessage`: `hello(terminalID: TerminalSessionID, bridgeID: UUID, providerVersion: String, ownerPID: Int32)`, `welcome(bridgeID: UUID, reportRevision: Int, openCodeTabAttentionRevision: Int?, openCodeNativeTabsRevision: Int?)`, `command(OpenCodeTabCommand)`, `cancel(commandID: UUID, sequence: UInt64)`, `receipt(OpenCodeTabReceipt)`, `presentation(OpenCodeTabPresentationRequest)`, `presentationReceipt(OpenCodeTabPresentationReceipt)`. JSON `{revision:1,type:<tag>,body:<named-fields>}` uses plain string IDs. `OpenCodeBridgeControlWire.encode(_:) throws -> Data` produces framed bytes; `decode(_ payload: Data) throws -> OpenCodeBridgeControlMessage` consumes JSON payload only.
- `OpenCodeTabTitle.sanitize(_ value: String) -> String`: remove C0/DEL/C1 and bidi embedding/override/isolate controls; truncate by Character to 256 UTF-8 bytes. Preserve combining characters/ZWJ; empty remains empty for localized UI fallback.

- [ ] **1. Write failing tests** for legacy missing optionals, round trips, unknown revision/tag/direction rejection and exact 4,096/4,097-byte payload boundaries. Assert two keys with the same request ID but different session IDs have `Set.count == 2`; a Home snapshot has no fake session ID; sanitized `"\u{1B}标题"` contains no ESC and a repeated multi-scalar emoji title has `utf8.count <= 256` with no partial Character.
- [ ] **2. Run** `swift test --filter 'OpenCodeNativeTabsTests|OpenCodeAttentionTests|OpenCodeBridgeControlTests'`; observe missing-contract failures.
- [ ] **3. Implement** the declared values and encoders, existing ID validation, title sanitizer and nil-default decoding. Keep sockets, process state and UI copy out of Core.
- [ ] **4. Run** focused and common gates; require zero failures.
- [ ] **5. Commit** only Task 1 files as `feat(core): define native OpenCode tab contracts`.

## Task 2: Validate live projections without rebinding execution status

**Files:** Create Host `Harness/OpenCodeTabState.swift`; modify Host
`Harness/OpenCodeBridgeState.swift`, `Status/TerminalStatusRouter.swift`,
`Terminal/HostedTerminal.swift`, `Persistence/PersistentTerminalHost.swift`;
create HostTests `OpenCodeNativeTabStateTests.swift`; extend HostTests
`OpenCodeBridgeTests.swift`, `PersistentTerminalHostTests.swift`.

**Interfaces:** Queue-owned `OpenCodeTabState.init(bridgeID: UUID)`;
`mutating apply(_ report: OpenCodeBridgeSnapshot, at: Date) throws`,
`mutating monitoringGap()`, `mutating setControlAvailable(_ available: Bool)`,
`nativeTabs: OpenCodeNativeTabsState?`, `attention: OpenCodeAttentionState?`.
The existing router publishes both independently from selected activity/results.

- [ ] **1. Write failing tests** with selected A / B permission / C form / B child. Assert selected activity remains bound to A, oldest attention belongs to B, and reordering C/B/A leaves that oldest identity unchanged. Add `closedRootRetiresScopeWithoutReply`, `reopenReconcilesUnresolvedAge`, `lateReplyCannotClearAnotherOwner`, `gapRetainsPendingButDisablesNavigation`, `incompleteTabsCannotAuthorizeHiding`, `historyCannotRestoreLiveTabs`. A -> B -> A, decreasing sequences/generations, duplicate roots, cycles and cross-launch evidence must leave the current valid state intact.
- [ ] **2. Run** `swift test --filter 'OpenCodeNativeTabStateTests|OpenCodeBridgeTests|PersistentTerminalHostTests'`; observe the missing independent projections.
- [ ] **3. Implement** revision-3 decode/validation only after negotiated ownership. Enforce combined session/request/delta/byte bounds and title validation; validate selected route and native active root without treating a child ID as its own tab. Advance layout generation for membership/order/route/enablement/command-availability changes; title/activity-only changes advance report sequence, not command identity.
- [ ] **4. Implement** stable first-observed/admission ordering, a bounded unresolved-age ledger within the same 128-request budget, explicit gap/launch disposal and live catalogue publication through `HostedTerminal.statusChanged()`. Exclude projections/titles/commands from stored records and recovery descriptors; do not change selected-root outcomes or replay cursors.
- [ ] **5. Run** focused and common gates; selected-first-turn/recovery regression assertions remain unchanged.
- [ ] **6. Commit** as `feat(host): validate independent OpenCode tab projections`.

## Task 3: Own the bounded private control connection

**Files:** Create Host `StatusIngress/OpenCodeBridgeControlServer.swift`; modify
Host `HostRuntime.swift`, `LocalTerminalHost.swift`, `Terminal/HostedTerminal.swift`,
`ShellIntegration/ZshIntegration.swift`; Ingress `OpenCodeBridgeLaunch.swift`,
`OpenCodeBridgeScript.swift`; Core `StatusIngressMessage.swift`;
create HostTests `OpenCodeBridgeControlServerTests.swift`; extend
HostTests `HostRuntimeTests.swift`, `OpenCodeV2LaunchTests.swift`,
IngressTests `OpenCodeBridgeLaunchTests.swift`, `scripts/opencode-bridge/bridge.test.mjs`.

**Interfaces:** `OpenCodeBridgeControlServer.init(socketURL: URL, onMessage: @escaping @Sendable (UUID, OpenCodeBridgeControlMessage) -> Void, onClose: @escaping @Sendable (UUID) -> Void)`;
`start() throws`, `stop()`, `send(_:to:) throws`, `close(_ peer: UUID)`,
`renewLease(_ peer: UUID)`. Runtime child `b`; environment key
`MuxHavenEnvironment.openCodeControlSocket = "MUXHAVEN_OPENCODE_CONTROL_SOCKET"`.
JS `startControl(onMessage)` returns `{ available(), send(message), dispose() }`.

- [ ] **1. Write failing Swift transport tests** for 0700 directory/0600 socket, owner peer checks, identity-pinned cleanup, replaced entry, 32/33 peers, fragmented header/body, 4,097-byte body refusal, and 250 ms handshake/started-frame expiry without blocking a valid peer. Advance the injected clock to prove 15-second authenticated idle expiry. Managed and zsh launch environments must pass the same private endpoint; v1 has no dependency on it.
- [ ] **2. Run** `swift test --filter 'OpenCodeBridgeControlServerTests|HostRuntimeTests|OpenCodeV2LaunchTests|OpenCodeBridgeLaunchTests'`; observe missing lifecycle behavior.
- [ ] **3. Implement** nonblocking Darwin framing using existing `IngressDirectory`/filesystem/socket validation helpers. Do not copy `HostSocketConnection`'s unbounded started-frame wait. Listener failure leaves existing status operational and explicitly marks new control unavailable; stop connections before directory cleanup.
- [ ] **4. Write failing Node tests** `v2 control wrong launch rejected`, `v2 control old Host keeps revision 2`, `v2 control disconnect preserves selected status`, `v2 control dispose restores and closes peer`. Assert no `nativeTabs`/`tabAttention` block before matching welcome, and exactly one lifetime connection. Run `node --test --test-name-pattern='v2 control' scripts/opencode-bridge/bridge.test.mjs` red.
- [ ] **5. Implement** bounded JS framing and known tags/directions, authenticated hello/welcome with existing owner-PID/launch checks, and lifetime cleanup. Negotiate revision 3 only for exact 2.2.0; other existing adapters retain their original status protocol. Reconnect only on the existing five-second heartbeat; do not add a worker or replay a command. Negotiation failure never fabricates a complete list.
- [ ] **6. Run** common gates and a production-source extraction assertion `Buffer.byteLength(source) < 65536`; preserve launch configuration/plugin chains.
- [ ] **7. Commit** as `feat(ingress): connect bounded OpenCode tab control`.

## Task 4: Observe native tabs and attributed requests in one plugin lifetime

**Files:** Modify Ingress `OpenCodeBridgeScript.swift` and
`scripts/opencode-bridge/bridge.test.mjs`.

**Interfaces:** Within the existing v2 setup, `readNativeTabs()` returns Task 1's
native snapshot; `syncTabScope()` maintains independent bounded request families.
Use verified 2.2.0 `ui.tabs.enabled/list`, `ui.router.current`, `keymap.commands`
and existing durable SDK subscription. Continue selected execution hydration.

- [ ] **1. Write failing tests** prefixed `v2 native tabs`: title/order/active/busy/attention/unread projection; native keyboard selection; Home with other tabs open; empty last-tab Home; disabled/missing APIs; plugin route; two TUI launches sharing native storage. A selected/B waiting must report `selectedSessionID === 'ses-a'`, `tabAttention.requests[0].sessionID === 'ses-b'` and `outcome === undefined`.
- [ ] **2. Add failing race/limit tests**: subscribe-before-hydration, reply during snapshot, request-ID collisions, removed/reopened root, missing/cyclic parents, stale durable cursor and transport gap; 128/129 unique sessions, 128/129 requests, 512/513 deltas and total report overflow. A repeated emoji title is at most 256 bytes; a report that cannot fit stays incomplete. Run `node --test --test-name-pattern='v2 native tabs' scripts/opencode-bridge/bridge.test.mjs` red.
- [ ] **3. Implement** native list normalization, stable structural generation and title sanitization matching Core fixtures. Poll only small native structural values at the existing 100 ms cadence; publish changes/five-second heartbeat. Derive `canCreate`/`canReopen` from reachable exact command IDs; unknown command availability is false.
- [ ] **4. Implement** family hydration/delta merging over open roots plus the actual selected family, including while Home is visible. Reconcile permissions/forms through verified session ancestry; do not perform full-family reads every poll, create another SDK subscription, or feed background execution results into the selected reducer. Preserve unresolved request age across close/reopen only while the bounded ledger retains it.
- [ ] **5. Run** complete bridge and common Swift gates; first-turn buffering and durable-event/outcome regressions must remain green.
- [ ] **6. Commit** as `feat(opencode): project native tabs and pending attention`.

## Task 5: Execute typed native operations and confirm actual observations

**Files:** Modify Ingress `OpenCodeBridgeScript.swift` and
`scripts/opencode-bridge/bridge.test.mjs`.

**Interfaces:** JS `handleTabCommand(command)` / `cancelTabCommand(id, sequence)`
consume Task 1 commands; emit receipts only after actual route/list publication.
The current command stores its precondition and intended postcondition, never an
unbounded history. Native API reference is the spec's pinned 2.2.0 contract.

- [ ] **1. Write failing tests** prefixed `v2 tab command`: direct select A remains A despite B pending; `ui.tabs.focus` returning true without a route update produces zero confirmed receipts; removed root is never implicitly reopened; native child attention focuses root then exact child; stale generation/duplicate/old sequence cannot mutate another tab. Test late native action after cancel and one newer explicit command replacing an older waiter.
- [ ] **2. Add failing operation tests**: `new` dispatches only reachable `session.new` with no session.create/prompt; close-last reaches actual Home; close-background preserves current route; move uses root/before identities and confirms the entire resulting order; reopen dispatches only reachable `session.tab.reopen` and confirms route/membership. A background request or heartbeat calls no focus API. Run `node --test --test-name-pattern='v2 tab command' scripts/opencode-bridge/bridge.test.mjs` red.
- [ ] **3. Implement** exact bridge/layout/member checks immediately before operations. Use `ui.tabs.focus(id)`, `close(id)`, `move(id, index)`; resolve the index from the validated stable anchor after removing the source. Native focus can open absent tabs, so reject absent roots first. For verified child attention, focus the still-open root then `ui.router.navigate({type:'session',sessionID:owner})`; tabs-disabled attention may navigate only within the selected verified family.
- [ ] **4. Implement** native new/reopen dispatch, observation-driven confirmation and cancellation. Duplicate current command repeats only its known disposition; old commands are rejected. Publish the actual resulting report before a confirmed receipt referencing its sequence. Preserve native drafts/scroll/history without reading/rebuilding them or synthesizing keyboard bytes.
- [ ] **5. Run** complete bridge and common Swift gates. Native API return alone never counts as confirmation; no automatic next request switch.
- [ ] **6. Commit** as `feat(opencode): confirm native tab operations`.

## Task 6: Coordinate Host authorization, deadlines and receipts

**Files:** Create Host `Harness/OpenCodeTabCommandCoordinator.swift`; modify
Host `LocalTerminalHost.swift`, `Status/TerminalStatusRouter.swift`,
`Terminal/HostedTerminal.swift`; create HostTests `OpenCodeTabCommandTests.swift`.

**Interfaces:** Terminal-queue-owned `OpenCodeTabCommandCoordinator` exposes
`begin(_ command: OpenCodeTabCommand, completion: @escaping @Sendable (Result<Void, OpenCodeTabError>) -> Void)`,
`receive(_ receipt: OpenCodeTabReceipt, from peer: UUID)`,
`reportUpdated(_ report: OpenCodeBridgeSnapshot)`, `cancel(_ id: UUID)`,
`invalidate()`. Its initializer receives the owning queue and closures for current
validated state/peer/send; clock/deadline injection is internal to tests.

- [ ] **1. Write failing tests** for one pending command, current matching receipt, wrong peer/launch/sequence/target, stale layout, second command cancellation, control revocation/detach and no receipt at exactly two seconds. Assert the two-second timeout is `.unconfirmed` with one dispatch, not success/retry. Receipt arriving before its status report must wait; a later report with a different route/order cannot confirm it.
- [ ] **2. Run** `swift test --filter OpenCodeTabCommandTests`; observe missing command coordination.
- [ ] **3. Implement** revalidation before send and observation postconditions after receipt plus an accepted report at or beyond `observedReportSequence`. Direct select does not choose pending attention; attention may recompute an already-resolved target once before dispatch, never substitute after dispatch. Expected root-then-child intermediate routes belong to that command; unrelated departure cancels it. Revoke on Host generation, launch or control loss; never undo a native action after timeout.
- [ ] **4. Implement** checked-continuation/cancellation wrappers on the existing terminal queue. `withTaskCancellationHandler` enqueues cancellation; check cancellation before admission. Socket callbacks never synchronously wait on that queue. No client may choose its bridge peer or command sequence.
- [ ] **5. Run** focused and common gates with controlled clocks, not sleep races.
- [ ] **6. Commit** as `feat(host): coordinate authorized OpenCode tab commands`.

## Task 7: Negotiate service/client operations and attachment support

**Files:** Modify Host `TerminalHost.swift`, `LocalTerminalHost.swift`,
`Persistence/PersistentTerminalHost.swift`, `Service/HostWire.swift`,
`Service/HostRPCServer.swift`, `Service/RemoteTerminalHost.swift`,
`Client/TerminalConnection.swift`; Core `RuntimeBuildIdentity.swift`;
extend HostTests `HostRPCTests.swift`, `TerminalConnectionTests.swift`,
CoreTests `StatusCompatibilityTests.swift`.

**Interfaces:** Add the following TerminalHost methods with safe default behavior:

- `attach(_ terminalID: TerminalSessionID, openCodeNativeTabsRevision: Int?) async throws -> TerminalAttachment`; default uses existing attach and advertises no support.
- `performOpenCodeTabOperation(_ terminalID: TerminalSessionID, attachmentID: UUID, bridgeID: UUID, layoutGeneration: UInt64, operation: OpenCodeTabOperation) async throws`; default throws `.unsupported` via typed `TerminalHostError.openCodeTabs(OpenCodeTabError)`.
- `setOpenCodeTabsPresentation(_ terminalID: TerminalSessionID, attachmentID: UUID, bridgeID: UUID, layoutGeneration: UInt64, reportSequence: UInt64, ready: Bool) async throws`; default throws unsupported. Readiness does not need input control.
- Host hello/runtime info expose the two optional revision-1 capabilities. New wire operations `attachWithOpenCodeTabs`, `openCodeTabOperation`, `openCodeTabsPresentation` carry only the corresponding arguments; generation stays in the existing envelope. Map virtual attachment IDs to real IDs inside RemoteTerminalHost.
- `TerminalConnection` adds defaulted `openCodeNativeTabsRevision: Int? = nil` and `onAttachment: @MainActor @Sendable (UUID?) -> Void`. Report the returned `TerminalAttachment.id` after synchronization (virtual for RemoteTerminalHost), and nil before unavailable/detach; translation to service IDs stays in RemoteTerminalHost. Preserve existing ordered input/resize/focus delivery.

- [ ] **1. Write failing RPC/connection tests**: absent capabilities cause zero new operation frames to an old Host; list/attach/input/resize still work; old attach advertises nil, negotiated attach advertises 1 before screen subscription. Assert stale/wrong-client attachment and a revoked control grant return `.readOnly`/`.cancelled` without dispatch, and readiness never invokes Take Control. Host restart invalidates saved attachment/bridge identities.
- [ ] **2. Run** `swift test --filter 'HostRPCTests|TerminalConnectionTests|StatusCompatibilityTests'`; observe missing optional negotiation/translation.
- [ ] **3. Implement** local/persistent/service forwarding, capability checks before encoding unknown enum tags, correct virtual-to-real attachment translation and callback cleanup. Until Task 9 is connected, use native presentation only; never hide merely because attach advertises support.
- [ ] **4. Implement** server-side client/attachment ownership and controlling-grant checks immediately before command admission. Track each asynchronous command task by attachment so revoke/remove cancels Task 6's waiter. Keep presentation operations separately authorized by ownership of that actual attachment; no control grant acquisition or new error case on legacy operations.
- [ ] **5. Run** focused and common gates; retain reconnect, explicit Take Control and terminal retention checks. New optional catalogue fields must decode on old clients; no new presentation-update enum is sent to them.
- [ ] **6. Commit** as `feat(host): negotiate OpenCode tab client capabilities`.

## Task 8: Hide and restore only the verified native renderer strip

**Files:** Modify Ingress `OpenCodeBridgeScript.swift` and
`scripts/opencode-bridge/bridge.test.mjs`.

**Interfaces:** In the exact-2.2.0 adapter, `createNativeStripController(api)`
returns `{ apply(request), revalidate(), restore(), dispose() }`.
`apply` consumes Task 1's presentation request and emits its matching receipt.
Store only the exact owned node, its prior visibility, layout/lease identities
and bounded computed-layout evidence; do not add a reusable renderer framework.

- [ ] **1. Write failing tests** prefixed `v2 native strip`: one verified horizontal strip hides only after external authorization; tabs remain enabled; computed strip height becomes 0 and content gains the freed row. Unknown runtime, vertical layout, two lookalikes, destroyed node, replacement node, subtree budget exhaustion and layout mismatch leave native presentation. Assert a generated `box-N` change still works without ID matching, and conversation text is never examined.
- [ ] **2. Add failing lifecycle tests** for mount, resize, Home/return, plugin dispose/reload, lease expiry at 15 seconds, stale presentation sequence/generation, SDK/control loss and failed cleanup. Delayed/expired external requests cannot extend the absolute client lease; a missing deadline or one beyond now + 15 seconds is rejected. Previous owned visibility is restored only on that same live node. Run `node --test --test-name-pattern='v2 native strip' scripts/opencode-bridge/bridge.test.mjs` red.
- [ ] **3. Implement** the pinned horizontal structural detector with a **512-node / depth-32 traversal budget**; exhaustion fails closed to native presentation. Verify ancestor/sibling relationships and actual orientation/layout from the feasibility report and pinned native component. Use `visible = false`, `requestRender()` and next-layout computed geometry; do not rely on the `height` getter's zero fallback or infer success from assignment.
- [ ] **4. Implement** idempotent hide/restore receipts, exact owned-node cleanup, sequence/lease validation and revalidation on structural mount/route/resize events. Use the existing poll only to notice a changed structural signature/lease deadline; no full-tree scan per tick/output frame. A missing Home strip is safe only under a verified native Home layout, not as evidence that an arbitrary node was hidden.
- [ ] **5. Implement** immediate best-effort restoration on known transport/monitoring loss and mandatory expiry checks in the existing bounded lifecycle. Failed restoration reports `restored = false` explicitly. Native/controller/plugin errors cannot claim hidden/restored or successful tab commands.
- [ ] **6. Run** complete bridge and common Swift gates; generated source remains under 65,536 UTF-8 bytes. Keep all fixtures synthetic renderer boundaries, not a second implementation of the detector.
- [ ] **7. Commit** as `feat(opencode): guard native strip hiding with restoration`.

## Task 9: Require actual presentation readiness and protect legacy attachments

**Files:** Create Host `Harness/OpenCodeTabPresentation.swift`; modify Host
`LocalTerminalHost.swift`, `Terminal/HostedTerminal.swift`,
`Service/HostRPCServer.swift`, `Persistence/PersistentTerminalHost.swift`;
create HostTests `OpenCodeTabPresentationTests.swift`; extend
HostTests `HostRPCTests.swift`, `PersistentTerminalHostTests.swift`.

**Interfaces:** Terminal-queue-owned `OpenCodeTabPresentation` has
`attach(_ attachmentID: UUID, revision: Int?)`,
`ready(_ attachmentID: UUID, bridgeID: UUID, layoutGeneration: UInt64, reportSequence: UInt64, at: Date)`,
`withdraw(_ attachmentID: UUID)`, `detach(_ attachmentID: UUID)`,
`observe(_ state: OpenCodeNativeTabsState, at: Date)`,
`receive(_ receipt: OpenCodeTabPresentationReceipt, from peer: UUID)`,
`expire(at: Date)`, `mode: OpenCodeTabPresentationMode` and
`canServeNativeAttachment(_ attachmentID: UUID) -> Bool`.
Initializer receives existing queue/current peer/send/mode-change closures and
an internal clock. Keep at most one pending presentation transition per terminal,
with its own increasing sequence, separate from mutating command sequencing.

- [ ] **1. Write failing coordinator tests**: complete list alone never hides; all attached revision-1 clients must acknowledge the actual generation; read-only ready clients need no grant. Missing/withdrawn/expired readiness, no clients, incomplete membership, native/other route or upstream loss requires restoration. A stale ready/receipt or a replayed report sequence cannot renew a lease.
- [ ] **2. Add failing RPC tests**: a legacy attachment arriving while hidden receives no first screen until restoration is confirmed; every supported client withdraws its strip. Failed/unconfirmed restoration after two seconds fails only that new attachment, retaining the PTY and existing clients. Return existing `TerminalHostError.notRunning` for the legacy attach operation; only negotiated clients receive `.openCodeTabs(.unavailable)`. Detach/crash/reconnect requires fresh synchronization, not a stored ready bit.
- [ ] **3. Run** `swift test --filter 'OpenCodeTabPresentationTests|HostRPCTests|PersistentTerminalHostTests'`; observe unsafe/missing readiness transitions.
- [ ] **4. Implement** native -> preparing -> external using accepted complete generations, attachment readiness and the plugin's computed-layout receipt. Layout/route/enablement/command-capability changes invalidate readiness; title/activity-only reports keep the same layout identity. Prepare/restore through asynchronous continuations without blocking the terminal queue.
- [ ] **5. Implement** readiness renewal from the **existing five-second bridge heartbeat**: publish its accepted `reportSequence` in live tab state; after rendering it the app acknowledges that sequence for its attachment. Only a newer accepted fresh sequence renews its 15-second lease. The Host may not renew a frozen GUI's readiness on its behalf. No GUI polling task/new timer is added; run expiry from existing lifecycle checks.
- [ ] **6. Implement** old-client admission ordering and cleanup. Before serving an incompatible attachment's first canonical frame, request native restoration and await confirmation; publish native mode so capable clients collapse their strip. On last supported client loss, restore immediately where notified or on 15-second expiry. Healthy reconnect must redo complete-list/readiness negotiation.
- [ ] **7. Run** focused and common gates. Assert neither presentation transitions nor failed attachment admission calls terminate/recover/restart or writes recovery metadata.
- [ ] **8. Commit** as `feat(host): lease external OpenCode tab presentation`.

## Task 10: Render the native top strip with stable overflow and attachment readiness

**Files:** Create Mac `Views/OpenCodeNativeTabStrip.swift`,
`AppModel+OpenCodeTabs.swift`; modify Mac `Views/MainWindowToolbar.swift`,
`ContentView.swift`, `Views/SessionPageView.swift`,
`Terminal/TerminalAttachmentView.swift`, `AppModel.swift`, `Strings.swift`,
`Resources/en.lproj/Localizable.strings`, `Resources/zh-Hans.lproj/Localizable.strings`;
create MacTests `OpenCodeNativeTabStripTests.swift`, `OpenCodeTabsPresentationTests.swift`;
extend MacTests `LocalizationTests.swift`, `WindowSubtitleTests.swift`.

**Interfaces:** `OpenCodeNativeTabStrip(model: AppModel, terminalID: TerminalSessionID, state: OpenCodeNativeTabsState): View` lives in a principal native toolbar item above the detail column, not inside the terminal page.
`OpenCodeTabStripLayout.partition(tabs: [OpenCodeNativeTab], selectedID: HarnessSessionID?, availableWidth: CGFloat) -> Partition` returns `visible` and `overflow` IDs in native order.
`AppModel.reportOpenCodeTabsAttachment(_ terminalID: TerminalSessionID, attachmentID: UUID?)` and
`AppModel.reportOpenCodeTabsRendered(_ terminalID: TerminalSessionID, bridgeID: UUID, layoutGeneration: UInt64, reportSequence: UInt64, ready: Bool)` own attachment-bound readiness tasks. User operation forwarding is completed in Task 13.

- [ ] **1. Write failing model/layout tests**: selected tab remains visible at 260-point available width; every other tab appears exactly once in strip or menu; reordered overflow keeps native order; sanitized full title reaches help/accessibility; empty title uses localized fallback; Home has no synthetic ID. Same TUI roots in another terminal never mix. No attach ID or unrendered/stale generation sends zero ready operations.
- [ ] **2. Add failing lifecycle tests**: actual synchronized attachment plus rendered complete snapshot sends ready for that exact ID/sequence; hidden/unmounted/unsupported view sends withdraw; a renewed accepted heartbeat sends one new acknowledgement; UI updates alone never send a tab command. Read-only capability is shown without requesting control; shell/Claude/Codex chrome and sidebar cardinality remain unchanged.
- [ ] **3. Run** `swift test --filter 'OpenCodeNativeTabStripTests|OpenCodeTabsPresentationTests|LocalizationTests|WindowSubtitleTests'` red.
- [ ] **4. Implement** compact native titlebar tabs with title/semantic flags, selected state, separate close controls, `+` and native overflow/reopen menu. Add keyboard-accessible actions and same-terminal stable-ID drag/drop; validate incoming drop identity against the current bridge/list. Measure real available toolbar space and preserve selected/new/menu access without shrinking readable system text or adding a second terminal strip. Preserve sidebar toggle, window drag area and existing session/global actions.
- [ ] **5. Implement** attachment callbacks through TerminalConnection and TerminalAttachmentView; acknowledge only after the native strip is mounted with the matching complete generation. Withdraw before route/view departure and cancel obsolete readiness tasks. Native/unsupported mode withdraws external chrome; preparing may mount the candidate strip for readiness, external follows confirmed hiding. Keep terminal attachment identity stable while tab state changes.
- [ ] **6. Run** common Swift/Mac gates and inspect a labelled demo: wide/narrow supported window sizes, long titles, overflow, drag, keyboard/VoiceOver controls, sidebar toggle, window dragging, focus return, native fallback. Demo evidence remains simulated; actual provider/IME acceptance is Task 14.
- [ ] **7. Commit** as `feat(mac): display native OpenCode tabs in window chrome`.

## Task 11: Preserve aggregate attention without changing selected activity

**Files:** Modify Core `NeedsYou.swift`, `StatusLabel.swift`; Mac
`AppModel.swift`, `Views/SidebarView.swift`, `Views/MainWindowToolbar.swift`,
`Views/SessionStatusPopover.swift`, `Views/StatusIndicatorSpec.swift`,
`Strings.swift` and both localization files; extend CoreTests `NeedsYouTests.swift`,
`StatusPresentationTests.swift`, MacTests `StatusIndicatorSpecTests.swift`,
`LocalizationTests.swift`; create MacTests `OpenCodeAttentionPresentationTests.swift`.

**Interfaces:** `NeedsYou.since(activity: HarnessActivity?, read: ReadState, openCodeAttention: OpenCodeAttentionState? = nil) -> Date?`;
`StatusLabel.label(for session: TerminalSession) -> StatusLabel` supplements the
existing activity overload. Use this projection across row/toolbar/group/Dock/details.

- [ ] **1. Write failing tests**: A working/B permission/C form yields one waiting terminal, oldest request age and two request details; read/typing/select/reorder does not remove attention; replying to B retains C and selected outcome/recovery bindings. Incomplete state keeps last-known Needs you with degraded monitoring and disables request navigation. Two waiting roots count as one terminal in group/Dock summaries.
- [ ] **2. Run** `swift test --filter 'NeedsYouTests|StatusPresentationTests|OpenCodeAttentionPresentationTests|StatusIndicatorSpecTests|LocalizationTests'` red.
- [ ] **3. Implement** session-aware pending precedence and normal selected-activity fallback without rewriting HarnessActivity. Keep exactly one sidebar entry, localized degraded/unavailable/unconfirmed details and existing status symbols. Native busy/unread flags affect the tab display only, never a successful turn result.
- [ ] **4. Run** common Swift/Mac gates; inspect a labelled demo where both pending requests outlive terminal read acknowledgement and tab changes.
- [ ] **5. Commit** as `feat(mac): retain aggregate OpenCode request attention`.

## Task 12: Retain exact request targets through notifications

**Files:** Modify Core `NotificationPolicy.swift`; Mac
`AppModel+Attention.swift`, `Notifications/AttentionNotifier.swift`;
extend CoreTests `NotificationPolicyTests.swift`;
create MacTests `OpenCodeAttentionNotificationTests.swift`.

**Interfaces:** Optional `AttentionTransition.openCodeTarget: OpenCodeAttentionNavigation?` defaults nil;
terminal-aware `AttentionTransition.between(_ previous: TerminalSession?, _ current: TerminalSession) -> [AttentionTransition]`.
Notifier `open: ([AttentionTransition]) -> Void` keeps legacy session-list payload
decoding. Payload contains structural target identity, never title/request content.

- [ ] **1. Write failing tests**: A visible in the key window does not suppress B's new pending request; the exact visible owner does suppress it. Duplicate B/reorder/replay creates no new transition, distinct C still does. Preserve mute/three-second coalescing. On click a live original target wins; if resolved, choose only that notified terminal's oldest request; if none, plain terminal open. Legacy payloads keep existing behavior.
- [ ] **2. Run** `swift test --filter 'NotificationPolicyTests|OpenCodeAttentionNotificationTests'` red.
- [ ] **3. Implement** per-request transitions/visibility/deduplication and structural payload round trips. Suppress the duplicate legacy waiting transition for the same new request; completion/failure notifications remain selected-root based. Combined notifications keep terminal-based ordering and counts.
- [ ] **4. Run** common Swift/Mac gates against the fake notification-center boundary; do not claim native banner delivery from these tests.
- [ ] **5. Commit** as `feat(notifications): preserve OpenCode request destinations`.

## Task 13: Separate direct tab intent from oldest-pending activation

**Files:** Modify Mac `AppModel+OpenCodeTabs.swift`, `AppModel+Attention.swift`,
`AppModel+SessionControl.swift`, `AppModel.swift`, `Views/SidebarView.swift`,
`Views/OpenCodeNativeTabStrip.swift`; create MacTests
`OpenCodeTabNavigationTests.swift`; extend MacTests `SessionControlTests.swift`.

**Interfaces:** `AppModel.performOpenCodeTabOperation(_ terminalID: TerminalSessionID, operation: OpenCodeTabOperation)` owns one cancellable explicit intent;
`AppModel.openAttention(_ terminalID: TerminalSessionID, preferred: OpenCodeAttentionNavigation? = nil)` selects the fresh oldest/preferred target after terminal activation.
`reportControl(_:controlling:)` resumes a waiting intent only for its real
synchronized attachment; use Task 10's attachment identity and Task 7's Host API.

- [ ] **1. Write failing recording-Host tests**: top click A sends `.select(A)` despite B waiting; sidebar/re-click/Command-J sends `.focusAttention(B)` then C only after a second explicit activation. Reply alone, route/catalogue refresh, rendering/readiness/heartbeat sends no command. One physical row event delivered as selection plus tap produces one intent; keyboard activation of the already-selected row still works.
- [ ] **2. Add failing tests** for `+`, close, stable-anchor move, reopen and native shortcut reflection; close-last preserves sidebar and attachment. Read-only actions expose existing explicit Take Control without calling it automatically. Control grant after route departure, delayed attachment, close/reorder during pending intent, cancellation and a late receipt cannot act on the replacement tab/terminal. Run `swift test --filter 'OpenCodeTabNavigationTests|SessionControlTests'` red.
- [ ] **3. Implement** explicit intent -> terminal activation -> synchronized attachment -> grant check -> fresh bridge/layout/target -> Host operation. Keep direct select distinct from pending navigation; never start this chain from `route.didSet` or automatic reconciliation. No attach sleep/retry loop and no focus stealing on background events.
- [ ] **4. Implement** localized errors/cancellation and one-activation deduplication. Read-only intent waits only for explicit grant or cancellation; newer intent replaces its older waiter. After completion restore keyboard focus to the existing terminal renderer without discarding Chinese marked text; keep Command-T/Command-W mappings unchanged.
- [ ] **5. Run** common Swift/Mac gates and exercise isolated candidate row re-click, toolbar actions, Take Control and Command-J. Record actual executing App/Host identities; preserve personal active terminals.
- [ ] **6. Commit** as `feat(mac): route explicit OpenCode tab actions`.

## Task 14: Verify the official runtime and report acceptance precisely

**Files:** Modify `scripts/opencode-bridge/real-smoke.py`,
`scripts/opencode-bridge/tests/test_real_smoke.py`,
`scripts/opencode-bridge/README.md`, `README.md`;
create `docs/superpowers/reports/2026-10-28-opencode-native-tabs.md`.

**Interfaces:** Add exact-**2.2.0** native smoke scenario `native-window-tabs`.
Its disposable real-TUI driver opens empty synthetic native A/B/C conversations
and checks the production tab/strip adapter; a separately labelled synthetic
Host peer supplies request fixtures, never fabricated real-provider evidence.
No model prompt, provider permission/form reply, account access or arbitrary
terminal key injection is part of this driver.

- [ ] **1. Write failing import-safe Python tests**: wrong version refused before Host/TUI start; fresh 0700 HOME/XDG/TMPDIR/project with no inherited account keys; owned PTY drains through shutdown; bounded timeout cleanup; no trust/login/permission answers; no binary/global configuration mutation. Assert wrong version yields a nonzero result, zero started Host/seed processes and zero permission-reply calls. Run `python3 -B -m unittest discover -s scripts/opencode-bridge/tests -v` red.
- [ ] **2. Implement** the isolated scenario using the actual embedded source and pinned official APIs, retaining existing `/api/info` health and first-turn checks. Native focus/reorder/close/reopen/Home, computed hide/restore geometry and owned teardown are real-runtime evidence; synthetic permission/form/control tests remain explicitly labelled. Add no 2.1.4 install/probe requirement.
- [ ] **3. Run** the candidate's automated gates and inspect every output:

  ```sh
  swift test
  swift build
  swift build --product MuxHavenMac
  node --test scripts/opencode-bridge/bridge.test.mjs
  python3 -B -m unittest discover -s scripts/opencode-bridge/tests -v
  bash scripts/app/test-build-app.sh
  git diff --check
  ```

  Packaging rebuilds `build/MuxHaven.app`. Check executing App/Host paths first;
  respect any busy-bundle refusal and do not kill/replace a personal Host. A
  blocked check stays blocked. Use an owned idle candidate only under the current
  execution authorization; existing explicit Host update flow remains separate.
- [ ] **4. Run** the native scenario against verified already-available binaries:

  ```sh
  python3 -B scripts/opencode-bridge/real-smoke.py --host "$MUXHAVEN_TEST_HOST" --opencode "$MUXHAVEN_TEST_OPENCODE" --expect-version 2.2.0 --scenario native-window-tabs
  ```

  Set these task-specific variables to verified candidate Host/installed OpenCode
  executables. Verify official binary identity/hash before/after. Run the existing
  2.2.0 selected-session and first-turn smoke scenarios; no reinstallation or
  global settings change to make checks pass.
- [ ] **5. Record native candidate interaction acceptance:** one sidebar row;
  top direct selection versus oldest-pending activation; `+`/last
  close/native reopen; stable drag/overflow; native keyboard switching reflected
  in chrome; drafts and scroll anchors survive; Chinese IME marked input/focus,
  resize and native window drag/sidebar toggle; GUI quit/crash/reopen and plugin
  reload/shape changes; unsupported layout/runtime; old/new clients on one PTY;
  read-only Take Control and exact child navigation. Do not claim a unit test,
  browser preview or demonstration establishes these native interactions.
  The first-prompt case requires the separate user-operated provider procedure
  below; the isolated structural driver never submits a model prompt.
- [ ] **6. Record user-operated real-provider acceptance:** A visible, B permission,
  C form pending; exact B notification/row/Command-J navigation; replying B leaves
  C; explicit next click reaches C; viewing/typing never resolves either request;
  native notification mute/coalescing/click behavior. Read the private capture
  runbook before probing, use its trust/login/configuration stop rules and never
  automate permission decisions. Cases receive pass/fail/blocked/notRun; private
  payloads, titles, session IDs and machine-specific paths remain outside Git.
- [ ] **7. Update** README only to verified behavior, link the design/report and
  distinguish new launch-scoped bridges from already-running ones. Record exact
  execution base, App/Host build identities, automated checks, native structural
  evidence and remaining physical/provider acceptance separately. Perform the
  execution method's final branch review and resolve actionable findings before
  completion claims. No merge/install/release is included.
- [ ] **8. Commit** as `test(opencode): validate native window tab integration`.

## Coverage and handoff

| Approved design | Owning tasks |
| --- | --- |
| Official 2.2.0 boundary; one native authority/PTY/sidebar | 1–4, 7, 10, 14 |
| Titles, top chrome, selected-tab overflow, native flags | 1, 2, 4, 10 |
| Select/new/close/move/reopen, Home and first turn | 5–7, 10, 13, 14 |
| Ordered bounded reports, child scope, hydration and result isolation | 1, 2, 4, 11 |
| Private control lifecycle, authorization and confirmation | 3, 5–7, 13 |
| Exact structural hiding, computed geometry and restoration | 8, 9, 14 |
| Rendered-attachment leases, GUI loss and legacy-client admission | 7–10, 14 |
| Pending ordering, read state, notifications and explicit navigation | 2, 4, 11–14 |
| Full checks, real runtime/IME/provider evidence and release limits | 14 |

Recommended execution: **Native**. These fourteen tasks share bridge, attachment
and confirmation interfaces closely; one implementer can preserve those contracts
throughout, followed by the required fresh whole-branch review. Subagent-driven
execution is available for per-task independent implementation/review. The user
must review the plan and select the execution method before product work starts.
