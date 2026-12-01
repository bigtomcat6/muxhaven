# OpenCode Active Monitoring Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Monitor long-lived OpenCode conversations independently of historical child count and distinguish incomplete state from disconnected transport.

**Architecture:** Keep one upstream subscription per existing bridge. Reconcile a bounded graph of selected/native roots, running sessions, pending request owners and necessary ancestors using exact identities and location-scoped snapshots. Preserve wire compatibility while carrying upstream connectivity separately from state completeness.

**Tech Stack:** Swift 6.2, Swift Testing, embedded dependency-free JavaScript, Node test runner, existing OpenCode public SDK.

**Spec:** `docs/superpowers/specs/2026-11-02-opencode-active-monitoring-design.md`

## Global Constraints

- Preserve existing terminals, PTYs, native conversations, and background Host processes.
- Do not restart the running personal Host or modify its runtime scripts/configuration.
- Retain 128 live-session/request, 512 delta, 45,000-byte report and 65,536-byte envelope budgets; historical children must not consume those budgets.
- Retain the existing 100 ms route poll, five-second heartbeat and 15-second Host bridge lease.
- Missing or cyclic ancestry cannot establish idle. Only explicit observed root conclusions establish results.
- Update English and Simplified Chinese resources through `Strings`; keep source identifiers/comments English.
- Use disposable fixtures; do not read provider transcripts, send prompts to live accounts, or rebuild an executing app bundle.

## Review Focus

- An inactive historical child can still own a pending form or permission: retain its attention.
- A child can become active during reconciliation: replay its ordered delta before declaring a complete snapshot.
- Hundreds of distinct children can turn over during one root invocation: avoid cumulative identity exhaustion or replayed root results.
- Incomplete snapshots can continue arriving beyond 15 seconds: renew transport liveness without renewing state authority.
- A native tab can remain unselected while its child requests input: preserve attribution and unconfirmed attention across gaps.

---

### Task 1: Reconcile live OpenCode scope without historical traversal

**Files:**
- Modify: `Packages/MuxHavenIngress/Sources/MuxHavenIngress/OpenCodeBridgeScript.swift`
- Test: `scripts/opencode-bridge/bridge.test.mjs`

**Interfaces:**
- Consume existing `api.client.session.active`, `session.get`, `permission.request.list`, and new use of existing `api.client.form.list` public SDK.
- Produce bridge `sessions`, `requests`, `activeSessionIDs`, native-tab `sessions`/`requests` with existing graph and byte contracts.
- Use a local `readLiveScope(roots, signal)` boundary to share fresh ancestry, active and location request reconciliation between selected status and tab attention; no separate per-child subscription.

- [x] Add regressions with 200 and 1,000 historical children, one active child, one inactive permission owner and one inactive form owner. Assert complete status/attention, correct request owners and no historical traversal.
- [x] Add regressions for idle reactivation, child retirement, nested/foreign/missing/cyclic ancestry, independent request replies racing hydration and A-B-A cancellation.
- [x] Add regression for more than 128 successive child identities and actual live overflow followed by shrinkage. Assert root replay/outcome deduplication survives.
- [x] Run `node --test --test-name-pattern='live scope|historical|turnover|reactivat|scope overflow' scripts/opencode-bridge/bridge.test.mjs`; expect the new assertions to fail before implementation.
- [x] Implement fresh bounded active/request candidate discovery and exact ancestry validation. Stop recursive historical `session.list`/cached-family expansion in v2 status and tab attention. Coalesce reconciliation at the existing heartbeat or relevant events, never each route poll.
- [x] Retire idle observation entries and child cursors only across a verified current boundary. Retain root replay fences; do not synthesize results when identities leave the active map.
- [x] Run the complete Node bridge suite, update fixtures to expose the real location-scoped form API, inspect every failure, and commit `fix(opencode): monitor live scope instead of historical children`.

### Task 2: Keep transport liveness separate from snapshot authority

**Files:**
- Modify: `Packages/MuxHavenCore/Sources/MuxHavenCore/OpenCodeBridgeSnapshot.swift`
- Modify: `Packages/MuxHavenIngress/Sources/MuxHavenIngress/OpenCodeBridgeScript.swift`
- Modify: `Packages/MuxHavenHost/Sources/MuxHavenHost/Harness/OpenCodeBridgeState.swift`
- Modify: `Packages/MuxHavenHost/Sources/MuxHavenHost/Status/TerminalStatusRouter.swift`
- Test: `Packages/MuxHavenHost/Tests/MuxHavenHostTests/OpenCodeBridgeTests.swift`
- Test: `scripts/opencode-bridge/bridge.test.mjs`

**Interfaces:**
- Produce optional `OpenCodeBridgeSnapshot.upstreamConnected: Bool?`; absent means legacy/unknown.
- Reuse `.snapshotIncomplete` and `.monitoringGap` evidence reasons and existing `.lost` wire monitoring value.
- Update the Host report receipt lease only after the report passes attribution/schema/sequence validation, independently of `complete`.

- [x] Add Swift tests for connected/incomplete, disconnected/incomplete, contradictory connected state, disposed, legacy decoding, stale/cross-launch rejection, preserved results and complete resynchronization.
- [x] Add router tests showing accepted incomplete reports keep the transport alive beyond 15 seconds while silence expires it; stale reports never refresh it.
- [x] Add JavaScript tests proving real SSE loss/freshness differs from local heartbeat and ordinary reconciliation remains connected.
- [x] Run focused Node and `swift test --filter OpenCodeBridge`; expect new behavior assertions to fail.
- [x] Implement the optional field, validation, evidence mapping and separate liveness lease. Preserve older decoders and request/notification semantics.
- [x] Run the complete Node bridge suite and focused Swift bridge/router tests; commit `fix(status): separate snapshot gaps from transport loss`.

### Task 3: Present distinct health states and verify the full candidate

**Files:**
- Modify: `Packages/MuxHavenCore/Sources/MuxHavenCore/StatusLabel.swift`
- Modify: `Apps/MuxHavenMac/Views/StatusIndicatorSpec.swift`, `StatusSymbol.swift`, `SessionStatusPopover.swift` as needed by exhaustive presentation switches.
- Modify: `Apps/MuxHavenMac/Strings.swift` and both `Resources/*/Localizable.strings`.
- Test: `Packages/MuxHavenCore/Tests/MuxHavenCoreTests/StatusPresentationTests.swift`
- Test: `Tests/MuxHavenMacTests/StatusIndicatorSpecTests.swift`, `StatusSymbolTests.swift`
- Create: `docs/superpowers/reports/2026-11-02-opencode-active-monitoring-acceptance.md`

**Interfaces:**
- Produce local presentation case `StatusLabel.snapshotIncomplete`, without adding a new raw wire monitoring-state enum.
- Consume existing evidence reasons, preserving unconfirmed-attention precedence and older Host readability.
- Display `Snapshot incomplete / 快照不完整` and `Monitoring disconnected / 监控连接已断开`.

- [x] Add presentation tests distinguishing incomplete snapshots, transport loss, legacy evidence, pending unconfirmed attention and historical results. Run them and observe the missing behavior fail.
- [x] Implement semantic status presentation and bilingual strings; keep transport diagnostics out of ordinary product flows.
- [x] Run full Swift tests, `swift build`, `swift build --product MuxHavenMac`, complete Node bridge suite and `git diff --check`; record exact failures or counts. Full serial release suite: 1,187 passed; default debug limitations are recorded in the acceptance report.
- [x] Inspect supported native validation entry points and verify isolated macOS/OpenCode selection with 200 historical children using only disposable metadata. Attempt simulated GUI label observation; record it as inconclusive, with physical window/provider acceptance remaining open.
- [x] Record automated, synthetic/native, personal-runtime and remaining human acceptance separately; state that the existing Host was not restarted and the candidate is not installed.
- [x] Commit `fix(mac): distinguish incomplete snapshots from disconnected monitoring`.
- [x] Obtain one independent whole-branch code review, resolve important findings with red-green verification, and retain the focused branch for user review without merging, installing or restarting the personal Host.
