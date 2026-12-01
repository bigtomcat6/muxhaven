# OpenCode Automations Implementation Plan

> **For agentic workers:** Use `superpowers:subagent-driven-development` or `superpowers:executing-plans` for the tasks below. For each task, write the Swift Testing case first, run the focused tests and observe the failure, then implement and rerun to green.

**Goal:** Give macOS a singleton window for viewing and managing automations on already-running MuxHaven-managed OpenCode services.

**Architecture:** Core defines the shared contract. Host owns version checks, exact-service routing and mutations; App owns presentation and uses existing draft/tab navigation. Fixtures are pinned to v2.4.3.

**Tech stack:** Swift, SwiftUI/AppKit, Swift Testing, Host RPC and Rust observe reply compatibility.

**Spec:** [OpenCode Automations for macOS](../specs/2026-12-01-opencode-automations-design.md).

## Global constraints

- Work within the authorized worktree. Do not touch user configs, installed binaries, active App/Host/terminals, or other worktrees.
- Listing never starts OpenCode or creates a lease or session. Gate the Host capability separately from the verified stable OpenCode 2.4 API family.
- Preserve bridge adoption, tab adoption, session binding and draft ownership. No new SSH observe operations or automation event stream.
- Use `Strings` with `en` and `zh-Hans`; test semantic state, not localized copy. Include every new App Swift file in release Sources.

## Review focus

- Identical IDs from two services or a retired generation cannot redirect a write (Host transport and facades).
- A disabled folder, empty result and failed query are distinct (Host transport and window content).
- Ambiguous create, failed delete and window closure must not produce a second POST, an unintended DELETE or rollback (replacement and window refresh).
- Paused, Done, unknown or form-ineligible originals cannot be edited; shell and MCP restrictions remain in force (Host transport, replacement and window content).
- Closing the window stops polling without cancelling an already-submitted mutation or changing the main route (window refresh and entry points).

## Core and Host track

1. **Core contract.**
   - [ ] Test that row identity includes the Host and service generations, and that lifecycle status, run outcomes and session identities remain distinct.
   - [ ] Define typed catalogue sections, row/input data, scoped availability, managed jump references and mutation outcomes in Core. This is the shared seam for the Host and UI tracks.

2. **Host transport and discovery** (`OpenCodeServiceRegistry.swift`, automation adapter).
   - [ ] Test v2.4.3 fixture envelopes, tagged values, milliseconds, shell-output prefix, `204` deletes, and exact location encoding. Pin bare list filters vs. `location[directory]`, per-folder disablement vs. empty list, permissions vs. disablement, and refusal of unsupported authoring.
   - [ ] Reuse authenticated, no-redirect request mechanics. Enumerate existing live generations; isolate per-service failures and gate old service versions without launching anything.

3. **Local Host operations.**
   - [ ] Test that local operations verify the service generation and omit ambiguous managed jumps.
   - [ ] Expose the capability and typed operations through `TerminalHost`, `LocalTerminalHost` and `HostRuntimeInfo`.

4. **Replacement** (Host workflow, after task 2).
   - [ ] With a fake transport, assert the only successful write sequence is POST followed by DELETE of the exact original, after an exact read verifies a known, form-eligible Active row and POST confirms a distinct ID. Stale/missing/ineligible original: no writes. Definitive rejection: no DELETE. Ambiguous create or invalid returned ID: no retry or DELETE.
   - [ ] Test that failed or unconfirmed DELETE reads both exact IDs without writing; it reports known/unknown states and leaves both schedules alone. Test that an explicit retry requires both rows verified on that generation and then deletes only the original, never POSTs.
   - [ ] Implement the sequence in the Host; no pre-pause, rollback or automatic recreate. Surface the new ID, history/state reset, and partial or uncertain results.

5. **Host RPC** (after the local operations and replacement contract).
   - [ ] Test old-Host refusal before sending, and verify the affected Swift and Rust reply shapes with fixtures.
   - [ ] Propagate the capability and operations through `HostWire`, `HostRPCServer` and `RemoteTerminalHost`.

6. **Host facades.**
   - [ ] Test exact routing despite repeated IDs, a retired generation or a changed preferred Host. A stale owner must not fall back.
   - [ ] Propagate through `PersistentTerminalHost`, `MultiplexedTerminalHost` and `BackgroundHostSwitch`.

## App track

Once task 1 fixes the contract, tasks 7–8 use fakes and can run alongside Host tasks 2–6; they do not edit the same files. Integrate navigation after both tracks are ready.

7. **Window refresh** (App model).
   - [ ] With fake visibility and clock, test open and post-action refresh, visible-only 30-second polling, coalescing and obsolete-reply rejection. Closing must stop polling, not abandon mutation outcome handling.
   - [ ] Give the singleton its own visibility and refresh lifecycle, independent of main-window key state.

8. **Window content and editor** (App views, integrate with task 7).
   - [ ] Test section retention and state grouping, Done collapsed, schedule/action/folder formatting, and detail fields including shell exit/output and no shell wake target. Test form eligibility, permission handling, and that actions are blocked until the user confirms standalone delete or replacement. Replacement confirmation states the new ID, reset history/state, destructive deletion and that both can run.
   - [ ] Render list, details, create/edit, pause/resume and confirmed delete. Use the saved-folder `/automation` draft path when upstream forbids native authoring. Present failure/uncertainty without hiding the original or reporting an unconfirmed outcome as success.

9. **Window entry points.**
   - [ ] Test that opening or closing Automations preserves main selection.
   - [ ] Wire `MuxHavenMacApp.swift`, `SidebarView.swift` and `MainWindowToolbar.swift` to one window.

10. **Navigation and release wiring.**
    - [ ] Test that the saved-directory action opens a new native composer containing unsent `/automation `, and only exact managed sessions offer jumps.
    - [ ] Wire AppModel to existing conversation creation, draft and jump paths. Include localized copy through `Strings` and both language resources alongside the App changes; register every new App Swift source in `release/MuxHaven.xcodeproj/project.pbxproj`.

## Verification

- A: Run `swift test`, `swift build` and `swift build --product MuxHavenMac`. If HostWire replies changed, run `cargo test --locked --workspace` from `rust/`. Check release Sources membership.
- B: Verify the pinned upstream contract in isolation in parallel with A.
- C: Run the affected window, draft and mutation interactions in the disposable Tart VM once the App builds. B and C are nonblocking verification tracks; neither is an approval gate.
