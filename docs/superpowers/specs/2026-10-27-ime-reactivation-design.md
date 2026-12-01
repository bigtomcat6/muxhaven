# Terminal input-context reactivation

**2026-10-28 correction:** the direct activation/deactivation workaround below is
superseded by the [IME contract repair](../reports/2026-10-28-ime-contract-repair.md).
AppKit now owns activation; guarded coordinate invalidation and preedit cleanup
remain. The original rationale and acceptance history below are retained.

## Intent and evidence

Restore IME activation after terminal session and application focus transitions.
The supplied server trace shows deactivation without subsequent activation when
returning to a failing terminal. Earlier physical-input and client metadata also
established missing composition with both Sogou and Apple Pinyin. Chinese paste
works. Treat the new trace as supplied evidence, without repeating the investigation.

## Approach

Keep the repair in `FocusTrackingTerminalView`, based on committed `8f3e7a9`.
Preserve its marked-text background layout override and the pinned SwiftTerm.
Coalesce successful first-responder, key-window and app-activation events into one
main-queue refresh. Recheck key-window and first-responder identity when it runs;
skip detached views and active preedit. Cancel obsolete work on focus loss/move.
SwiftTerm's non-open responder overrides already update `hasFocus` only on
success; use that existing override as the success hook rather than forking it.
Guard synchronous reentrancy. Cycle the view's input context off/on, then
invalidate its character coordinates.

On successful resignation or departure from the current window while first
responder, discard the conversion session and clear local preedit. Deactivate
only this view's current context. Do not cancel composition merely on application
deactivation. Observe only the attached window and release all observer tokens.

Apple documents `activate`/`deactivate` as system-invoked subclass hooks, rather
than normal client calls. The requested forced cycle is therefore a narrowly
guarded compatibility workaround, not a claim of a generally recommended AppKit
pattern. Its real behavior must be checked with IME server logs and physical input.
References: [activate](https://developer.apple.com/documentation/appkit/nstextinputcontext/activate()),
[deactivate](https://developer.apple.com/documentation/appkit/nstextinputcontext/deactivate()).

## Alternatives and constraints

- Chosen: the requested defensive cycle in the existing view; smallest scope and
  directly exercises the missing server activation boundary.
- AppKit-only focus round trips avoid direct activation hooks, but can steal focus
  or disturb composition and have not been shown to restore the failing server.
- A SwiftTerm fork or hidden native editor would expand ownership and maintenance
  without evidence that either is necessary.

Use a narrow internal context-access injection seam and an external-context spy
to test the real view's lifecycle, scheduling, guards and cleanup. Unit tests do
not establish real IME usability. The Host retains all PTYs; no Host restart or
session termination is permitted. Leave other checkout edits untouched.

## Acceptance

Run the full Swift suite, default build and Mac product build. Preserve named
baseline failures separately. Package a GUI candidate that only connects to the
existing Host. Require physical Sogou and Apple Pinyin checks across session/app
switches, composition, commit/cancel and a native-field round trip. Report
implementation, automated checks and physical acceptance separately. Open a PR
for squash merge; do not merge while physical acceptance is pending.
