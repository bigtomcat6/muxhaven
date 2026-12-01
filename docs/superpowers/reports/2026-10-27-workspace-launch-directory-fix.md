# Empty workspace launch directory fix — 2026-10-27

## Problem and change

Opening **New session here** on an empty workspace ignored its claimed repositories. The panel selected the requested workspace but inherited an unrelated current/last launch directory. Quant already claimed the QuantDataSystem repository; the empty-workspace path never consulted that claim.

`AppModel.launchDirectory(in:)` now chooses the group's newest session first, then an empty workspace's first verified claimed repository worktree in saved order. Existing current-session, last-launch and home fallbacks remain. Claims identify Git common directories: only a `.git` claim that resolves back to the same common directory supplies a main worktree. Missing, mismatched and bare-repository claims are skipped. The recent-workspace menu uses the same resolution.

`newestDirectory(in:)` retains its session-only semantics for the workspace deletion dialog. No Host, PTY, wire protocol, persisted schema or installed application was changed.

## Automated validation

- Red: `swift test --filter WorkspaceLaunchDirectoryTests` failed with three directory expectation issues across two tests, covering Home, another session page and ordered claims.
- Green: the same command passed all five tests (seven parameterized cases). Coverage also includes newest-session precedence, an unassociated workspace, invalid claims, and empty-workspace detection used by deletion.
- `swift build`: passed.
- `swift build --product MuxHavenMac`: passed.
- `git diff --check`: passed.
- Full `swift test`: Mac 118 tests, Core 118 tests and Ingress 21 tests passed. The Host target reported 30 issues in its 485-test run. This target does not depend on the changed Mac target.
- The pre-fix full baseline already failed in Host timing/lifecycle tests and crashed its Host Swift Testing helper (signal 5, index out of range). The baseline and post-fix failing test names are recorded below; failures vary between runs.
- A supplementary `swift test --no-parallel` run passed the Mac and Ingress targets, then stalled at `terminalExitEndsBackgroundOrSuspendedHarness(suspended:)`. It was cancelled after more than two minutes without output. Only that test run and its owned disposable children were signalled; this is incomplete serial verification, not a pass.

Existing compiler warnings about deprecated spawn APIs and weak captures remain outside this change.

## Native interaction (simulated)

A temporary ad-hoc debug app ran with `MUXHAVEN_DEMO=1` and synthetic preferences: an empty Quant workspace claimed a synthetic Quant repository while the last launch pointed to Other. **Quant → New session here** opened the actual native panel with the Quant project directory and Quant workspace selected. Switching Shell to OpenCode preserved both values. No session was launched. The temporary app was closed and the previous demo preferences restored byte-for-byte.

This establishes native form prefill for simulated sessions. It does not establish real-provider, physical keyboard, terminal lifecycle or distribution acceptance. The installed app and active user terminals were preserved; deployment of this fix remains separate.

## Full-suite Host failures

“—” means that run did not report that named test as failed; the pre-fix Host process crashed, so it is not a pass claim.

| Test | Pre-fix default run | Post-fix default run |
| --- | --- | --- |
| `realIngressOverflowOnBlockedTerminalQueueExplicitlyLosesMonitoring()` | Failed | Failed |
| `defaultModelLifecyclePublishesCompletedInsteadOfIdleOrWorking()` | Failed | Failed |
| `cancellationBeforeLookupDoesNotSpawnChild()` | Failed | Failed |
| `realZshStartupHangIsBoundedAndClassified()` | Failed | — |
| `startupRefusalThenHeldSubscriptionRoutesRealMonitorEvents(port:) with 3 test cases` | Failed | Failed |
| `realZshStartupOverflowReapsOwnedChild()` | Failed | Failed |
| `releasingRouterCancelsItsOwnedMonitor()` | Failed | Failed |
| `oversizedOutputStopsWithoutCancellation()` | Failed | Failed |
| `queuedOldGenerationCannotRebindAfterOpenCodeRestart()` | Failed | Failed |
| `establishedEOFThenRealReconnectedHeadersCannotClearRouterLoss()` | Failed | Failed |
| `monitorWaitsForApplicationAndCancellationReleasesBlockedDelivery()` | Failed | Failed |
| `monitorLossAndOldGenerationCannotCompleteNewHarness()` | Failed | Failed |
| `deadlineKillsOwnedShellAndAllowsImmediateRetry()` | Failed | — |
| `realZshStartupCancellationReapsOwnedChild()` | Failed | — |
| `updatesReachTheViewInOrder()` | Failed | — |
| `stopCancelsPendingStartupTimerAndConnectionOrBackoff(hanging:) with 2 test cases` | Failed | — |
| `concurrentStopCallersDrainCancelledRunBeforeSessionInvalidation()` | Failed | — |
| `stoppedStartupGenerationCannotLoseNewOpenCodeAfterOldDeadline(port:) with 2 test cases` | Failed | — |
| `startupOnZshRunsThroughIntegration(integration:) with 2 test cases` | Failed | — |
| `establishedEOFOrErrorLosesImmediatelyAndReconnectRefusalGetsNoGrace(error:) with 2 test cases` | Failed | — |
| `subscriptionJustBeforeDeadlineCancelsStartupTimer()` | Failed | — |
| `startupDeadlineIsFifteenSecondsTotalEvenDuringBackoffOrHangingHeaders(hanging:) with 2 test cases` | Failed | — |
| `otherInitialErrorsFailClosedWithoutGraceOrRearming(index:afterRefusal:) with 16 test cases` | Failed | — |
| `readEOFDoesNotPreventSafeTERMOrOwnerRelease(releaseOwner:) with 2 test cases` | Failed | Failed |
| `cancellationAndOversizedOutputAreBounded()` | — | Failed |
