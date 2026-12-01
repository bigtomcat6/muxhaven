# Agent Status Reliability Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [x]`) syntax for tracking.

**Goal:** Deliver both batches of status reliability and observability as one verified change.

**Architecture:** Extend existing Codable state and hello metadata, then introduce
a launch-scoped OpenCode TUI bridge normalized and validated by the Host. Preserve
SSE fallback, PTY ownership, historical results and safe service-update behavior.

**Tech Stack:** Swift 6 / SwiftPM 6.2; macOS 26; dependency-free JavaScript; node:test.

**Spec:** docs/superpowers/specs/2026-10-27-agent-status-reliability-design.md

## Global Constraints

- Swift 6 language mode, SwiftPM tools 6.2, macOS 26.0 minimum.
- Keep Core Foundation-only and Host free of SwiftUI/AppKit.
- No new third-party dependencies or global user configuration writes.
- Never derive success from silence, a missing busy entry, a disconnected stream,
  screen text or a process exit.
- Preserve existing terminals and retain compatibility with optional legacy fields.
- Source identifiers, comments and committed documentation are English.

## Review Focus

- A new invocation must reject a late report from the preceding invocation.
- A late startup snapshot cannot resurrect a replied or aborted request.
- Route A -> B -> A must not admit queued work from the first A generation.
- Missing bridge/Host build information must be visibly unknown, not current.
- Unsupported or incomplete SDK snapshots cannot create success or false idle.

### Task 1: Independent result history and structural status evidence

**Files:** Core TerminalStatusTracker.swift, HarnessSignal.swift; new status types;
Core TerminalStatusTrackerTests.swift and status compatibility tests.

**Interfaces:** Produce optional `TerminalStatus.lastTurnResult` and `evidence`.
Existing agent/monitoring/boundSession fields remain source compatible.

- [x] Write tests for outcome retention after new work, session isolation, old
  Codable input, snapshot idle without outcome and repeated busy timing.
- [x] Run `swift test --no-parallel --filter 'TerminalStatusTrackerTests|StatusCompatibilityTests'`; inspect RED.
- [x] Implement the smallest shared types and reducer changes.
- [x] Run the focused tests; expect all passing. Commit the task.

### Task 2: Host provenance, compatibility and diagnostics

**Files:** new Core runtime identity; HostWire.swift, TerminalHost.swift,
RemoteTerminalHost.swift, LocalTerminalHost.swift, PersistentTerminalHost.swift;
scripts/build-app.sh; Host service tests.

**Interfaces:** Optional build identity in HostHello, `TerminalHost.runtimeInfo()`
with default nil; capture immutable current process identity at startup.

- [x] Write legacy hello, immutable bundle identity and old-status-revision tests.
- [x] Run focused tests and observe missing behavior before implementation.
- [x] Implement provenance reading, hello forwarding and development receipt creation.
- [x] Run service/provenance and build-app packaging checks. Commit the task.

### Task 3: Versioned OpenCode bridge and Host state arbitration

**Files:** new Core bridge envelope; new Host bridge state; TerminalStatusRouter.swift,
OpenCodeTurnState.swift, OpenCodeMonitor.swift and Host bridge tests.

**Interfaces:** A revision-1 normalized snapshot carries launch ID, sequence,
selection generation, selected/root sessions, activity and pending request identities.
The router validates and atomically applies bridge authority; SSE remains fallback.

- [x] Write tests for root/child requests, duplicates, foreign/old launch IDs,
  unknown snapshots, idle without success, lease loss and fresh recovery.
- [x] Run focused tests and inspect RED.
- [x] Implement bounded validation and authority, preserving last results and
  recording structural evidence for accepted/ignored observations.
- [x] Run bridge/router/Core regressions; expect all passing. Commit the task.

### Task 4: TUI plugin, private launch overlay and ingress

**Files:** Ingress bridge resource and launch preparation; Package.swift;
HarnessLaunchArguments.swift, HarnessAdapter.swift, ZshIntegration.swift,
HostedTerminal.swift, Apps/MuxHavenHook/main.swift; JS and Swift launch tests.

**Interfaces:** Generate private launch receipt/plugin/TUI overlay; set
OPENCODE_TUI_CONFIG only for the command; forward versioned reports using the
existing private Unix socket and hook. SDK v1/v2 entrypoints share normalized state.

- [x] Write executable JS tests for route selection, subtree requests, A/B/A,
  hydration races, tool cancellation, reconnect, retry and cleanup.
- [x] Write Swift launch tests preserving explicit JSONC settings/plugins and
  refusing invalid overlays without writing global config.
- [x] Run both test groups and inspect RED.
- [x] Implement the plugin, safe overlay and launch/ingress integration.
- [x] Run JS tests plus launch, hook, shell and bridge tests. Commit the task.

### Task 5: UI, integration and acceptance

**Files:** AppModel.swift, SettingsView.swift, SessionStatusPopover.swift,
Strings.swift and localization resources; tests; native project inventory;
README and acceptance report.

**Interfaces:** Settings shows App/Host provenance and compatibility; status
details show current activity, result history and structural evidence.

- [x] Write model/compatibility tests for missing/old Host data and new diagnostics.
- [x] Run RED, implement localized UI, then run focused checks.
- [x] Verify real OpenCode plugin loading and selected-session reporting in a
  disposable runtime, without operating on existing user sessions.
- [x] Run `node --test scripts/opencode-bridge/*.test.mjs`, `swift test --no-parallel`,
  `swift build`, `swift build --product MuxHavenMac`, native inventory and relevant
  release/packaging checks. Record exact results and limits. Commit the task.
- [x] Perform a fresh-context whole-branch review and fix material findings with
  regression evidence before final delivery.
