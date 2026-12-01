# MuxHaven Repository Bootstrap Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Initialize a testable, dependency-light SwiftPM monorepo with an honest macOS UI shell, normalized session models and clear development documentation.

**Architecture:** A root Swift Package builds a portable Core, an actor-isolated Host registry, and a macOS-only SwiftUI executable shell. PTY processes, terminal emulation, harness adapters and networking are deliberately deferred until separate technical probes.

**Tech Stack:** Swift 6 language mode, Swift Package Manager, Swift Testing, SwiftUI (macOS 14+), GitHub Actions.

**Spec:** `docs/superpowers/specs/2026-10-15-muxhaven-foundation-design.md`

## Global Constraints

- Minimum macOS runtime: 14.0. Swift tools: 6.0+. Swift language mode: 6.
- No third-party runtime dependencies in the bootstrap.
- Core remains SwiftUI/AppKit-free; Host remains SwiftUI-free.
- Keep terminal tab IDs distinct from harness session IDs.
- No real PTY, network listener, remote client or OpenCode API claim in this bootstrap.
- Preserve existing Apache-2.0 LICENSE.

## Review Focus

1. **New tab with no work:** must remain `idle` until an execution event; covered by `AgentStatusTrackerTests.newSessionIsIdle`.
2. **Shared harness session in two tabs:** distinct `TerminalSessionID`s must remain independent; covered by `SessionIdentityTests.distinctTerminalIdentity` and `SessionRegistryTests.twoTerminalsOneAgent`.
3. **Connection loss during work:** must not be presented as completed; covered by `AgentStatusTrackerTests.connectionLossAndRecovery`.
4. **Unknown previous state after reconnect:** require an authoritative status snapshot; covered by `AgentStatusTrackerTests.connectionLossAndRecovery`.
5. **Cross-device/platform dependency leak:** Core/Host compilation must succeed on Linux and Mac UI compile must be checked on macOS; covered by `swift build`, `swift test`, and a manual macOS CI job.

---

### Task 1: SwiftPM structure and distinct session identities

**Files:**
- Create: `Package.swift`
- Create: `Packages/MuxHavenCore/Sources/MuxHavenCore/{SessionIdentifiers,HarnessKind,TerminalSession}.swift`
- Test: `Packages/MuxHavenCore/Tests/MuxHavenCoreTests/SessionIdentityTests.swift`

**Interfaces:**
- Produces: `TerminalSessionID`, `HarnessSessionID`, `HarnessKind`, `TerminalSession`.
- Consumes: Swift standard library/Foundation; no Host dependency.

- [x] **Step 1: Write tests first.** Check two terminal tabs may refer to one harness session, and metadata Codable round-trips.
- [x] **Step 2: Verify RED.** Initial `swift test` failed due to missing `TerminalSession` and `HarnessSessionID` definitions.
- [x] **Step 3: Implement minimal shared IDs and metadata.** `TerminalSessionID` wraps UUID; `HarnessSessionID` wraps String; `TerminalSession` has independent optional harness ID.
- [x] **Step 4: Verify GREEN.** `swift test` passes on Linux Swift 6.2.1.
- [x] **Step 5: Stage in a feature branch.** Included in the repository bootstrap PR, not merged directly into `main`.

### Task 2: Explicit Agent status transitions

**Files:**
- Create: `Packages/MuxHavenCore/Sources/MuxHavenCore/AgentStatus.swift`
- Test: `Packages/MuxHavenCore/Tests/MuxHavenCoreTests/AgentStatusTrackerTests.swift`

**Interfaces:**
- Consumes: `AgentStatus` stored by `TerminalSession`.
- Produces: `AgentEvent`, `AgentStatusTracker.apply(_:)`, read-only `status`.

- [x] **Step 1: Write tests first.** Idle vs completed, success, failure, retry, permission, cancellation, disconnection/resynchronization.
- [x] **Step 2: Verify RED.** Missing `AgentStatusTracker` and `AgentEvent` caused expected missing-symbol failures.
- [x] **Step 3: Implement reducer.** Keep transitions explicit, with no parsing of terminal text.
- [x] **Step 4: Verify GREEN.** Tests pass with Swift Testing.
- [x] **Step 5: Stage in bootstrap PR.**

### Task 3: In-memory host registry

**Files:**
- Create: `Packages/MuxHavenHost/Sources/MuxHavenHost/SessionRegistry.swift`
- Test: `Packages/MuxHavenHost/Tests/MuxHavenHostTests/SessionRegistryTests.swift`

**Interfaces:**
- Consumes: `TerminalSession`, `TerminalSessionID` from Core.
- Produces: `SessionRegistry.register(_:)`, `.session(for:)`, `.allSessions()`, `.remove(_:)`.

- [x] **Step 1: Write tests first.** Test two tab IDs sharing one harness ID and removing only the requested tab.
- [x] **Step 2: Verify RED.** `SessionRegistry` was absent.
- [x] **Step 3: Implement actor-backed dictionary keyed by terminal ID.** No PTY ownership yet.
- [x] **Step 4: Verify GREEN.** Two async registry tests pass.
- [x] **Step 5: Stage in bootstrap PR.**

### Task 4: macOS UI shell and repo workflows

**Files:**
- Create: `Apps/MuxHavenMac/MuxHavenMacApp.swift`
- Create: `Apps/MuxHavenMac/ContentView.swift`
- Create: `.github/workflows/swift-checks.yml`, `.gitignore`, `AGENTS.md`, `CONTRIBUTING.md`
- Modify: `README.md`
- Create: `docs/superpowers/specs/2026-10-15-muxhaven-foundation-design.md`

**Interfaces:**
- Consumes: Core and Host packages, though the empty UI does not yet expose them.
- Produces: SwiftPM executable target `MuxHavenMac` on macOS; a Linux-only stub for portable CI.

- [x] **Step 1: Define expected smoke checks.** `swift build` and `swift test`, with manual macOS compilation required later.
- [x] **Step 2: Create truthful SwiftUI empty state.** The UI must not offer fake terminal actions.
- [x] **Step 3: Add cheap Linux CI and optional manual macOS smoke test.** Keep private-repo macOS runner usage opt-in.
- [x] **Step 4: Verify Linux SwiftPM.** `swift build` and `swift test` succeeded locally on Swift 6.2.1; macOS-only checks remain unverified until macOS runner executes.
- [x] **Step 5: Stage documents and code in feature branch PR.**

## Post-bootstrap implementation boundary

The next approved design should be **host-owned PTY + renderer compatibility spike**, not remote networking. It must validate local interactive shell startup (including Oh My Zsh), terminal emulation for OpenCode TUI v1/v2, dimensions and repaint, PTY detach/cleanup, and the Mac-specific compile path. Only then implement runtime harness adapters and agent status UI.
