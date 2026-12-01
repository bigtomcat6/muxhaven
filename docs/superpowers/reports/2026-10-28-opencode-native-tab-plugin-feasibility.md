# Official OpenCode native-tab plugin feasibility

Date: 2026-10-28 (Australia/Sydney).

Status: a disposable plugin demonstrated horizontal tab-strip hiding and native
tab operations with unmodified installed OpenCode **2.1.4** and **2.2.0**. This is
bounded feasibility evidence, not a shipped MuxHaven feature or complete native
tab parity. The prototype remains throwaway and outside the repository.

## User constraint and result

The requested direction is one MuxHaven sidebar entry and a native MuxHaven tab
strip in the window's upper chrome, mirroring conversations inside the same
OpenCode TUI. Compatibility with official binaries, without patching OpenCode,
is preferred.

The earlier statement that full hiding necessarily required an OpenCode patch was
too strong. Although no dedicated hide-only tab setting was found, the plugin's
renderer access supports a narrower solution: keep native tabs enabled, hide only
their rendered strip, and continue using native tab operations.

## Evidence and method

The official plugin context exposes the renderer and the native tab list, focus,
move and close operations:

- [OpenCode 2.2.0 plugin contract](https://github.com/anomalyco/opencode/blob/v2.2.0/packages/plugin/src/tui/context.ts).
- [Plugin implementation](https://github.com/anomalyco/opencode/blob/v2.2.0/packages/tui/src/plugin/api.tsx).
- [Native tab rendering](https://github.com/anomalyco/opencode/blob/v2.2.0/packages/tui/src/component/session-tabs.tsx).
- [OpenTUI 0.7.0 visibility implementation](https://github.com/anomalyco/opentui/blob/v0.7.0/packages/core/src/Renderable.ts).

The probe used the already-installed, exact-version native binaries. Each final
run had a separate 0700 temporary directory with fresh HOME/XDG/TMPDIR/project
paths and no inherited provider/account keys. A launch-only CLI configuration
loaded the temporary plugin and enabled horizontal native tabs. It used native
`--standalone` lifecycle; no MuxHaven App or Host was launched or updated.

The plugin created three empty synthetic conversations through the native SDK,
opened their native tabs, and obtained structural renderer geometry. It identified
one top-row, full-width horizontal tab-strip node under a bounded traversal,
changed that node's `visible` property to false, and checked the computed layout.
It did not change OpenCode source, the executable, tab enablement, user-global
configuration, or the session-tab store implementation. No model prompt, tool,
permission response, trust decision or login was submitted.

The script then exercised native focus, reordering, close, the native next-tab
command, reopening the closed tab, Home/return navigation and strip restoration.
It retained only structural geometry and check results for this report; private
session identities and raw PTY output remain outside Git.

## Final isolated results

| Check | 2.1.4 | 2.2.0 |
| --- | --- | --- |
| Exact version check in disposable HOME | Pass | Pass |
| Native tab enablement preserved | Pass | Pass |
| Three native tabs and titles enumerated | Pass | Pass |
| Active/busy/attention fields retain their native boolean shapes | Pass | Pass |
| Strip computed height changes from 1 to 0 | Pass | Pass |
| Session pane moves from row 1 to row 0 and grows from 39 to 40 rows | Pass | Pass |
| Native tab list survives hiding | Pass | Pass |
| Focus changes selected route and active flag while hidden | Pass | Pass |
| Reorder changes native tab order while hidden | Pass | Pass |
| Close removes only the requested tab while hidden | Pass | Pass |
| Native next-tab command works while hidden | Pass | Pass |
| Native reopen-closed-tab command works while hidden | Pass | Pass |
| Home and return preserve the hidden strip and native list | Pass | Pass |
| Restore visible strip and its one-row layout | Pass | Pass |
| Native TUI exits with code 0 | Pass | Pass |
| Executable SHA-256 unchanged before/after | Pass | Pass |

These final checks used a 120-column, 40-row PTY. Busy/attention *field shape*
does not establish real execution, permission/form delivery or completion semantics.
Native command dispatch does not establish physical keyboard-shortcut behavior.

## Preliminary failures retained

- A version command in the default environment failed at the sandbox boundary
  opening the normal log file. It did not establish a version. Final runs verified
  the binaries under disposable HOME/XDG instead.
- The initial isolated version gate expected a bare number; the installed CLI
  reported the prefixed `opencode v<version>` form. The corrected gate accepts only
  those exact forms for the requested version.
- A sandboxed standalone attempt exited before readiness and produced no plugin
  result. Final loopback-only disposable runs required the normal sandbox
  escalation; this failure is not counted as a passed native check.
- A preliminary geometry assertion read `height`, which deliberately falls back
  to styled dimensions when computed height is zero. The final check uses
  `getComputedLayout()` and independently verifies the session-pane expansion.
- A preliminary runner stopped draining its PTY too early during exit and needed
  forced cleanup of its owned test TUI. The corrected final runner drains through
  shutdown; both final runs exited normally without a terminate/kill fallback.

## Compatibility boundary and recommended integration

Synchronization can use the official native tab APIs. Hiding depends on the
rendered OpenCode component structure, even though renderer traversal and node
visibility are public OpenTUI operations. The native tab strip currently has an
automatically generated node ID, not a dedicated stable plugin anchor. A fixed ID,
an arbitrary first-row match or a broad renderer mutation is not a sufficient
production contract.

Use an exact-version, narrowly validated layout adapter. Hide only after the
MuxHaven client confirms it can display and control the same tab list; uncertain
matching, missing capabilities or lost external-tab presentation must restore or
retain the native strip. Keep native tab state as the authority and confirm
commands against actual route/list updates. Do not disable native tabs, crop
terminal rows or create a PTY for each tab.

Still unverified: vertical tabs; resize/layout changes and component recreation;
plugin reload/failure and presentation-lease fallback; input drafts, scroll-anchor
restoration, physical shortcuts and Chinese IME; real busy/unread/permission/form
states; and a native MuxHaven toolbar with end-to-end Host control. Those require
targeted implementation and acceptance before claiming equivalent native behavior.

The existing attention-only design/plan remains an approved earlier scope. A
native toolbar, display titles, general tab controls and guarded renderer hiding
expand that scope and require an updated design/plan before product implementation.
