# OpenCode native tabs: Host repair and native-window verification

Date: 2026-10-29 (Australia/Sydney). Branch: `feat/opencode-native-tabs`.
Integration base: `d3a2ac9`; this report covers the subsequent working-tree
corrections. The [initial report](2026-10-28-opencode-native-tabs.md) retains its
historical failures. See the [approved design](../specs/2026-10-28-opencode-native-tabs-design.md)
and [continuation plan](../plans/2026-10-29-host-tests-native-window.md).

## Window behavior

The current OpenCode TUI's native tabs appear in MuxHaven's top toolbar. One
sidebar entry, one terminal identity and one Host PTY remain. When that strip is
present, the standard title/subtitle toolbar item is removed. Semantic window
names remain available, and other pages retain their normal title item.

Actual interactions in a private macOS candidate window, using unmodified
official OpenCode **2.2.0**, confirmed:

| Interaction | Observed result |
| --- | --- |
| Select A/B and close B | Native selected route follows the toolbar; closing B retains the TUI. |
| Reopen and move | Native reopen restores B; menu movement and pointer drag produce the confirmed Host order. |
| Narrow window and overflow | Hidden tabs remain reachable through overflow; selecting one updates the native route. |
| New/Home | Opens native Home with the same terminal; existing tabs remain in the top toolbar. |
| Close every root, then reopen | Empty Home stays in external presentation; plus/reopen remain reachable and the PTY stays running. |
| GUI quit and reconnect | Normal quit keeps the owned Host running; reattachment preserves the terminal identity and tab order. |
| Title area | The tab page has no visual title/subtitle item; MuxHaven Home restores its usual title. |
| Sidebar and window drag | Final packaged GUI collapses/expands the sidebar and moves from the blank toolbar area; subsequent tab selection still works. |

Pointer drag was checked against the eventual Host order, rather than an
immediate accessibility snapshot. Native command dispatch separately checked
reverse synchronization; it does not establish physical shortcut acceptance.

## Repairs driven by native observation

The official Home layout has a three-row footer. Its final-tab transition also
retains an invisible, zero-size conditional node. Exact-source bridge regressions
cover these observed layouts and reject mismatched footer geometry, axis or
route, and visible, occupied or nonempty conditional nodes. Unknown layouts still
retain or restore native presentation. No upstream binary or global setting is
modified. Pinned upstream references: [app layout](https://github.com/anomalyco/opencode/blob/v2.2.0/packages/tui/src/app.tsx)
and [Home](https://github.com/anomalyco/opencode/blob/v2.2.0/packages/tui/src/routes/home.tsx).

The passive AppKit toolbar visibility probe now returns no hit-test target so
pointer events reach the tab controls. The empty strip fills its allocated width;
its observation view previously collapsed to 52 points and could never satisfy
the unchanged readiness threshold. Failing AppKit regressions preceded both
corrections; the actual window then confirmed dragging and empty-Home readiness.

## Host and test repairs

- Blocking login-shell discovery runs on an owned dedicated thread, with locked
  cancellation and completion after child cleanup. A detached Swift task had
  occupied a cooperative worker needed by cancellation and monitor deadlines.
- Natural child exit rejects queued/new input but leaves the active write to its
  actual transport callback. Exit could previously fail an already-consumed
  newline before its successful write completion reached the terminal queue.
  Explicit teardown still settles every outstanding completion. Regressions
  cover success, failure, duplicate completion and teardown.
- Heavy screen fixtures use a bounded utility executor; fixture construction
  yields outside encoding measurement intervals. Budget-child polling suspends
  instead of blocking a cooperative worker, including cancellation cleanup.
  Memory limits, measurement intervals and production deadlines are unchanged.
- Saturated-ingress cleanup accepts Darwin's `ENOTCONN` when the server has
  already closed an oversized peer. EOF, rejection, recovery and bounded-stop
  assertions remain.
- The styled stalled-consumer fixture owns its child until explicit cleanup. Its
  old fixed sleep expired during a 130-second stress run, finishing the stream
  before consumption. The repaired focused case retains one 6,750,436-byte full
  snapshot and converges.
- Panel fixtures atomically publish their environment report after writing it.
  The previous existence-only readiness check could read a partial file and
  crash the entire test helper at `env[4]`. Required shape checks now report a
  failure rather than indexing an incomplete report.

Earlier full runs also recorded deadline jitter, PTY-read-EOF startup failures,
and a panel-input failure. Their logs remain recorded; a focused pass does not
establish a complete-suite pass. Final checks are recorded below.

## Verification

| Check | Result |
| --- | --- |
| `swift test` | Pass: Mac **155**, Ingress **33**, Host **570**, Core **132**. Host duration **153.532 s**. |
| Strict cooperative progress | Both dedicated regressions pass with `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1`. |
| `swift build` / Mac product build | Both pass. |
| Embedded bridge | Node **106/106**, Python tooling **19/19**, all pass. |

The ordinary full run conditionally skips the two strict-only progress checks
(run separately above) and the private native-OpenCode retention fixture. No
full-retention claim follows from this result. The budget fixture's isolated
child also passes; its extra one-test run is not added to the main totals.

`bash scripts/app/test-build-app.sh` passes: standard assembly, relocation,
ad-hoc signatures, both localized resources, hook isolation and running-bundle
safeguards. This does not establish Developer ID signing or notarization.

The final packaged Host passes the complete disposable official-2.2.0 structural
scenario: focus/move/close/reopen/Home, reverse command reflection, resize,
computed hiding, legacy restoration, consumed canonical frames and one terminal
after last-close. Cleanup confirms all owned terminals/processes ended and the
official binary is unchanged. The final packaged GUI also passes the sidebar,
window-drag and subsequent tab-selection checks above and exits normally; its
separate owned driver confirms cleanup.

Build identity: **0.1.0 (1)**, source **d3a2ac9**, dirty=true, status/launch
revision **3**. The receipt identifies the integration base plus these verified
working-tree changes; no later clean-source build is claimed. Packaged Host
SHA-256: `6be9a03b9701020524346b61dcbf7fae576b19eb0a3e2c050b43874c182f88df`.

An independent read-only review of the production repair diff returned no
actionable findings. That review did not run tests or establish runtime acceptance.

## Isolation and remaining acceptance

The candidate used a unique bundle identifier, fresh HOME/XDG/project directories,
a private namespace and its own Host. The GUI copy omitted its embedded Host and
LaunchAgent, preventing an unavailable connection from registering a service.
All candidate windows were normally quit and owned Host/TUI children cleaned up.
The installed personal Host retained its generation and all **12** original
terminal identities and creation times. It was never replaced or used as a fixture.

The official runtime hash was unchanged:
`0614b30fd17c27258b16cd6ea9ab03e1160fa9897e4cefd2d9a5d86f71a0af11`.
No 2.1.4 installation or probe was required. No model prompt, trust/login answer,
permission/form response or global configuration edit was submitted during this
native-window exercise. Private captures, identifiers and raw logs remain outside
Git; bounded check logs are in the ignored continuation evidence directory.

Physical-keyboard shortcuts, Chinese IME, draft/scroll-anchor behavior under real
typing, real-provider permission/form navigation and native notification clicks
remain **notRun**. Synthetic attention/routing regressions do not replace those
cases. Crash/reboot qualification, installation, background-Host update, remote
CI, merge, push and release are outside this continuation's acceptance.
