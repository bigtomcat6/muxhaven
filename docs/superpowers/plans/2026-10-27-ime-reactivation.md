# Terminal IME Reactivation Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Restore terminal input-context activation after focus transitions without disrupting preedit or Host sessions.

**Architecture:** Add bounded lifecycle handling to the existing terminal view. Inject only context lookup for deterministic lifecycle tests; keep real view methods and notification wiring under test.

**Tech Stack:** Swift 6, SwiftPM 6.2, AppKit, Swift Testing, pinned SwiftTerm.

**Spec:** `docs/superpowers/specs/2026-10-27-ime-reactivation-design.md`

## Global Constraints

- Preserve `8f3e7a9` marked-text layout and the SwiftTerm pin.
- Keep PTY lifetime in the Host; never terminate sessions for GUI acceptance.
- English code, comments and documentation; isolated repair branch.
- Distinguish implementation, automation and physical-input acceptance.
- No merge until acceptance; merge through squash only.

## Review Focus

- Duplicate/reentrant lifecycle notifications must produce one bounded cycle.
- Obsolete queued work must not activate an unfocused or detached terminal.
- Composition beginning before the queued refresh must remain intact.
- Departure must discard local preedit without deactivating another client's context.
- Existing native fields, first-entry focus and preedit layout must remain usable.

### Task 1: Guarded input-context lifecycle and verification

**Files:**
- Modify: `Apps/MuxHavenMac/Terminal/TerminalAttachmentView.swift`
- Create: `Tests/MuxHavenMacTests/TerminalInputContextTests.swift`
- Create: `docs/superpowers/reports/2026-10-27-ime-reactivation-fix.md`

**Interfaces:**
- Consumes: existing first-responder/window methods, AppKit notifications and `NSTextInputClient` composition state.
- Produces: deferred coalesced context refresh and balanced departure cleanup within `FocusTrackingTerminalView`.

- [x] Write lifecycle tests first. Add only the context-lookup seam needed to compile them; no lifecycle behavior yet.
- [x] Run `swift test --filter TerminalInputContextTests`; inspect assertion failures for missing activation/discard behavior.
- [x] Implement refresh after successful `becomeFirstResponder`, window-key and application-active events. Expect `[deactivate, activate, invalidate]` once after the queue drains.
- [x] Guard composition, wrong responder/window, detached views, stale queued requests and synchronous notification reentrancy.
- [x] Implement successful resignation/window-departure cleanup. Expect `[discard, deactivate]` for current composing context; clear local marked text; never deactivate a foreign context.
- [x] Run focused lifecycle and existing layout tests, then `swift test`, `swift build` and `swift build --product MuxHavenMac`. Name every failure; compare against an unchanged-base run if necessary.
- [x] Review the branch independently and address material findings with failing regression tests first.
- [x] Stage a connect-only GUI candidate; verify Host generation and terminal lifetimes across Keep running GUI handoff.
- [x] Ask for physical-keyboard/server-log acceptance across Sogou, Apple Pinyin, session/app switches and native-field round trips.
- [x] Write the English evidence report; commit only repair files/docs, push and create/attach a PR with squash-only merge and explicit pending acceptance where applicable.
