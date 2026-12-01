# Terminal IME reactivation repair

Date: 2026-10-27. Initial base: `8f3e7a9`; delivery base: `0f9eb22`.
Status: **implemented; automated lifecycle checks pass; physical IME acceptance pending**.

## Implemented

The supplied Sogou server trace showed deactivation without activation on return
to a failing terminal. Earlier investigation established direct insertion without
preedit, correct foreground client/source, and failure with both Sogou and Apple
Pinyin. This repair targets that activation boundary without repeating the
investigation or changing terminal/Host transport.

`FocusTrackingTerminalView` now coalesces accepted responder acquisition,
key-window and application-activation events onto the next main-queue turn.
It rechecks window/responder identity, attachment, visibility and marked state.
A generation cancels obsolete requests, and a reentrancy guard prevents nested
notification cycles. The context is deactivated then activated, followed by a
character-coordinate invalidation. Eligibility is checked again after
`deactivate`, because an IME callback may change focus or start composition.

Successful resignation and departure from the current window cancel pending
work, discard the conversion session and clear local preedit. Only the view's
current context is deactivated. Key-window loss alone preserves composition.
Observer tokens are removed when moving windows and at destruction.

Pinned SwiftTerm makes its responder overrides non-open. Its accepted transitions
already write the open `hasFocus` property, so the existing override is the hook.
Raw responder ownership is tracked separately: SwiftTerm's getter folds in
key-window status and cannot detect a later background resignation reliably.
The marked-text background behavior from `8f3e7a9` is retained. SwiftTerm, Host,
Core and PTY ownership are unchanged.

Apple documents [activate](https://developer.apple.com/documentation/appkit/nstextinputcontext/activate())
and [deactivate](https://developer.apple.com/documentation/appkit/nstextinputcontext/deactivate())
as system-invoked subclass hooks, not ordinary client calls. This is the explicitly
requested, guarded compatibility workaround. Unit spies cannot establish that
manual activation is safe/effective for every macOS IME; server-log and hardware
acceptance remain a merge gate.

## Automated verification

- Initial RED: 14 lifecycle tests produced 13 assertion issues before behavior
  implementation. The context-lookup seam alone preceded that run.
- Initial GREEN: 14 lifecycle tests passed.
- Independent review identified background resignation and reentrant activation
  gaps. New regressions produced six assertion issues before correction.
- Review GREEN: 18 lifecycle tests passed, including initial attachment, native
  field round trips and four reentrant-deactivation variants. The spy replaces
  only external context effects; real view methods and notification wiring run.
- The branch was rebased onto current main `0f9eb22`. Main already contains the
  `8f3e7a9` overlay fix as squash commit `53a1166`; this removes the duplicate
  prerequisite from the PR. The repaired terminal-view source is byte-for-byte
  unchanged across the rebase. Other main changes were retained.

Full `swift test` outcomes (test count / suite count; every run exited 1):

| Source | Mac | Ingress | Core | Host |
| --- | --- | --- | --- | --- |
| Initial unchanged `8f3e7a9` | 94 / 14 passed | 21 / 3 passed | 118 / 19 passed | 479 / 49, 31 issues |
| First implementation | 108 / 15 passed | 21 / 3 passed | 118 / 19 passed | 479 / 49, 89 issues |
| After review corrections | 112 / 15 passed | 21 / 3 passed | 118 / 19 passed | 479 / 49, 22 issues |
| Current unchanged main `0f9eb22` | 95 / 14 passed | 21 / 3 passed | 118 / 19 passed | 485 / 51, 33 issues |
| Rebased repair | 113 / 15 passed | 21 / 3 passed | 118 / 19 passed | 485 / 51, 31 issues |

Final `swift build` and `swift build --product MuxHavenMac` on the rebased
source both exited 0. Existing marked-text layout regressions pass.
`git diff --check` passed. The complete suite is **not** claimed green.

The Host source and tests are unchanged by this branch. The first run's six
monitor-only failures did not recur in later complete runs; isolated unchanged
`OpenCodeMonitorTests` passed 22 tests. The rebased full run additionally failed
`startupOnZshUsesEachHarnessFunction(kind:)` at the fixture environment-file
suffix assertion. Its isolated rerun passed both cases on the repair, and the
same isolated test passed on unchanged current main. These observations record
variation; they do not prove the cause of every full-suite difference. No Host
repair is included.

### Every observed failing Host test

`failed` means the test was reported failing in that particular full run;
`—` means not reported failing, and older revisions may not contain newer tests.
All local complete-run failures are retained here, including candidate-only ones.

| Test | Initial base | First repair | Reviewed repair | Current main | Rebased repair |
| --- | --- | --- | --- | --- | --- |
| `cancellationBeforeLookupDoesNotSpawnChild()` | failed | failed | — | failed | failed |
| `concurrentStopCallersDrainCancelledRunBeforeSessionInvalidation()` | — | failed | — | — | — |
| `deadlineKillsOwnedShellAndAllowsImmediateRetry()` | — | — | — | failed | failed |
| `defaultModelLifecyclePublishesCompletedInsteadOfIdleOrWorking()` | failed | failed | failed | failed | failed |
| `establishedEOFOrErrorLosesImmediatelyAndReconnectRefusalGetsNoGrace(error:)` | — | failed | — | — | — |
| `establishedEOFThenRealReconnectedHeadersCannotClearRouterLoss()` | failed | failed | failed | failed | failed |
| `monitorLossAndOldGenerationCannotCompleteNewHarness()` | failed | failed | failed | failed | failed |
| `monitorWaitsForApplicationAndCancellationReleasesBlockedDelivery()` | failed | failed | failed | failed | failed |
| `otherInitialErrorsFailClosedWithoutGraceOrRearming(index:afterRefusal:)` | — | failed | — | — | — |
| `oversizedOutputStopsWithoutCancellation()` | failed | failed | — | failed | failed |
| `queuedOldGenerationCannotRebindAfterOpenCodeRestart()` | failed | failed | — | failed | failed |
| `readEOFDoesNotPreventSafeTERMOrOwnerRelease(releaseOwner:)` | failed | failed | failed | failed | — |
| `realIngressOverflowOnBlockedTerminalQueueExplicitlyLosesMonitoring()` | failed | failed | failed | failed | failed |
| `realZshStartupHangIsBoundedAndClassified()` | — | — | — | failed | failed |
| `realZshStartupOverflowReapsOwnedChild()` | failed | failed | — | failed | failed |
| `releasingRouterCancelsItsOwnedMonitor()` | failed | failed | failed | failed | failed |
| `startupDeadlineIsFifteenSecondsTotalEvenDuringBackoffOrHangingHeaders(hanging:)` | — | failed | — | — | — |
| `startupOnZshUsesEachHarnessFunction(kind:)` | — | — | — | — | failed |
| `startupRefusalThenHeldSubscriptionRoutesRealMonitorEvents(port:)` | failed | failed | failed | failed | failed |
| `stopCancelsPendingStartupTimerAndConnectionOrBackoff(hanging:)` | — | failed | — | — | — |
| `stoppedStartupGenerationCannotLoseNewOpenCodeAfterOldDeadline(port:)` | failed | failed | — | failed | — |
| `subscriptionJustBeforeDeadlineCancelsStartupTimer()` | — | failed | — | — | — |

## Physical keyboard and server-log verification

**Pending for the repaired GUI.** Earlier recovery observations do not count as
acceptance of this implementation. No synthetic-key result will be substituted.
A connect-only candidate from `3d8c069` is running locally and passed ad-hoc
signature verification. It omits the Host executable and LaunchAgent and cannot
register a replacement service if the existing socket cannot be opened. The old
diagnostic probes are not loaded into this candidate. Its source receipt reports
dirty because the earlier diagnostic scripts remain untracked; they are not
compiled or loaded. The installed app bundle was not replaced. The candidate was built before the
rebase; its terminal-view source is identical to the rebased repair. No
whole-GUI hardware acceptance of the newer main integrations is claimed.

The installed GUI exited through Keep running and quit. Before/after read-only
snapshots confirmed the same Host generation and all seven original terminal
IDs and creation times. The Host PID was unchanged. The running candidate's
executable path was verified, and its UI shows the retained sessions. No synthetic
text was entered. Hardware/server-log acceptance was requested and is pending.

Required hardware checks, using an external Terminal.app Sogou log stream:

- OpenCode -> Claude Code -> OpenCode, with server activation on each return.
- Another application -> MuxHaven, with server activation on return.
- Physical `ni` starts marked text and candidates; Space commits U+4F60.
- Repeat Chinese composition with Sogou and Apple Simplified Pinyin.
- Native-field -> terminal remains usable; composition commit/cancel is intact.
- GUI handoff uses Keep running and quit; verify Host generation and terminal
  IDs/creation times are retained. Never restart the Host or terminate sessions.

## Review and delivery state

A fresh reviewer inspected the branch. Both material findings were addressed
with failing regressions first. The reviewer deferred unrelated Host root-cause
work and a wholesale input architecture replacement; those remain outside this
view-only task. There were no deferred cosmetic findings.

[PR #40](https://github.com/bigtomcat6/muxhaven/pull/40) is open as a draft until
physical acceptance is recorded. Merge
method is squash only; no merge is authorized by this report. Local diagnostic
scripts from the earlier investigation and other checkout edits are excluded.
