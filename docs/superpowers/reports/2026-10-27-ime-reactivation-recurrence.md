# IME failure after the activation workaround

Date: 2026-10-27.
Status: **recurrence confirmed by the user; root cause unresolved; no follow-up repair implemented**.

## Confirmed observations

- PR #40 was squash-merged as `0537137` at the user's explicit request before
  real-keyboard acceptance.
- The installed GUI is version `0.1.5`, build `28`. Its `release-source.json`
  identifies `0537137beb78deac2d74f7e6cc698dacebe2c3df`; the running executable
  is the installed GUI, rather than the earlier diagnostic candidate.
- The user reported direct English insertion in the selected OpenCode session
  after that installation. The visible input area contains the reported `ni`
  sample. This contradicts any claim that the activation workaround has resolved
  the intermittent failure. The earlier report intentionally left acceptance
  pending.
- The original GUI and background Host processes were retained during the live
  trace. No prompt or shell command was submitted by this investigation, and no
  Host/session shutdown was requested.

## Investigation boundaries

The Sogou event stream is filtered to activation, deactivation, marked-text and
insertion event names before output. Input payloads are discarded. Events from
other applications can appear in this stream; their presence alone cannot
establish successful composition in the failing terminal.

A background-only context snapshot found no key/main window or current input
context. A subsequent query confirmed that application windows still existed.
The inactive snapshot is not evidence of a broken foreground input context.

A bounded debugger trace observes AppKit input-context activation/deactivation
and key interpretation, recording only receiver identities and caller names.
It does not wrap or replace methods, invoke activation, change the input source,
or record event contents. Debugger stops can affect timing, so recovery during
observation must not be treated as proof of a repair. Real-keyboard correlation
with the failing session is still required.

## Next evidence needed

Determine whether the existing workaround runs on the failing transition,
whether the context that receives activation belongs to the terminal receiving
keys, and whether Sogou receives a corresponding server activation. Only then
select and test a follow-up behavioral change. Calling an activation method in a
unit spy is not evidence that the real IME service activated.

These initial observations do not establish the root cause or physical
acceptance. Diagnostic-change verification is recorded separately below.

## Recovery under observation

The user subsequently reported successful physical Chinese composition in the
same process, then again after a session round trip. The callback trace observed
system activation through AppKit's responder synchronization and the repair's
subsequent deactivate/activate pair. Several newly attached terminal contexts
also received that sequence. These are successful samples, not a failing
transition captured by the trace. Debugger pauses and metadata evaluation are
additional interventions; the recovery cannot be attributed to a new repair.
All debugger breakpoints were disabled and the debugger detached afterward.

## Opt-in diagnostics

The follow-up branch adds DEBUG-only unified logging, enabled only with
`MUXHAVEN_IME_LIFECYCLE_TRACE=1`. It records focus/window/visibility events,
refresh requests, skipped or aborted refreshes, and composition/interpretation
callback boundaries. Values are opaque object identities, generation numbers
and lifecycle Booleans. No key contents, terminal text, titles, paths or input
payloads are logged. Logging does not call either input-context lookup API.

Activation eligibility and input handling are unchanged; the diagnostic
overrides forward the original arguments. This is observability work, not a
second behavioral fix.

## Verification of the diagnostic change

- The existing 18 lifecycle tests passed.
- The full `swift test` run exited 1. Mac passed 113 tests / 15 suites,
  Ingress passed 21 / 3, and Core passed 118 / 19. Host ran 485 / 51 and
  reported 38 issues. Its styled-history stress test completed after 264.513
  seconds; the Host run completed after 323.591 seconds, rather than hanging.
- `swift build` exited 0, followed by `swift build --product MuxHavenMac`
  exiting 0. `git diff --check` passed.
- An additional run of `preeditThatStartsBeforeRefreshIsPreserved()` with
  diagnostics enabled passed. Captured unified logs contain the expected
  activation sequence, marked-state transition and preedit guard rejection.
  This verifies log emission in the test process, not the candidate's real IME.
- A distinct connect-only `MuxHaven IME Trace.app` was staged and passed
  ad-hoc signature verification. Its receipt matches the instrumented source.
  It contains no Host executable or LaunchAgent. The installed app is unchanged.
- Handoff initially awaited coordination with the user: the UI tool twice refused an
  action because the user had changed the app. Neither attempted quit ran.
  A read-only pre-handoff snapshot records eight terminal lifetimes; comparison
  after the eventual handoff was still required at that point. The completed
  handoff is recorded below.

## Diagnostic GUI handoff

The user subsequently authorized the handoff. A fresh snapshot immediately
before quitting contained five terminal lifetimes, rather than the eight in the
earlier snapshot. No session-ending action was performed by this investigation
between those snapshots. The current five were used as the preservation set.

The installed GUI exited through **Keep running and quit**. The diagnostic GUI
was opened by its explicit bundle path, and the original failing OpenCode
session was selected. Process inspection confirmed the diagnostic executable
and the unchanged original Host process. Before/after snapshots have identical
Host generation, terminal IDs and creation times for all five lifetimes.

The diagnostic GUI emitted real `focus.gained`, `refresh.requested`,
`context.willDeactivate` and `context.didActivate` records with matching terminal
responder identity, key/visible state and no preedit. This verifies opt-in
logging in the candidate. No debugger is attached.

The user then reported normal Chinese input with a physical-keyboard sample in
the original OpenCode session. The candidate trace records interpretation and
marked-text callbacks on that same view, including marked state false -> true
-> false, with matching first-responder identity throughout. This establishes
one successful composition sample under lightweight logging. It does not
establish long-duration reliability, Apple Pinyin acceptance, or the cause of
the prior failure. Capture of the next failing transition remains pending;
opening the diagnostic GUI is not a repair.

Host source and tests are unchanged. Earlier complete runs already failed in
these suites, but that does not establish the cause of each variation. The
newly observed `cancellingSharedFlightFailsClosedWithoutNegativeCache()` failure
passed its isolated rerun. Every failing test from this complete run is listed
below; the full suite is not green:

- `cancellationBeforeLookupDoesNotSpawnChild()`
- `cancellingSharedFlightFailsClosedWithoutNegativeCache()`
- `deadlineKillsOwnedShellAndAllowsImmediateRetry()`
- `defaultModelLifecyclePublishesCompletedInsteadOfIdleOrWorking()`
- `establishedEOFOrErrorLosesImmediatelyAndReconnectRefusalGetsNoGrace(error:)`
- `establishedEOFThenRealReconnectedHeadersCannotClearRouterLoss()`
- `monitorLossAndOldGenerationCannotCompleteNewHarness()`
- `monitorWaitsForApplicationAndCancellationReleasesBlockedDelivery()`
- `oversizedOutputStopsWithoutCancellation()`
- `queuedOldGenerationCannotRebindAfterOpenCodeRestart()`
- `readEOFDoesNotPreventSafeTERMOrOwnerRelease(releaseOwner:)`
- `realIngressOverflowOnBlockedTerminalQueueExplicitlyLosesMonitoring()`
- `realZshStartupHangIsBoundedAndClassified()`
- `realZshStartupOverflowReapsOwnedChild()`
- `releasingRouterCancelsItsOwnedMonitor()`
- `startupRefusalThenHeldSubscriptionRoutesRealMonitorEvents(port:)`
- `stoppedStartupGenerationCannotLoseNewOpenCodeAfterOldDeadline(port:)`

## Diagnostics delivery scope

The user subsequently reported no further problems and explicitly requested a
PR and squash merge for this diagnostic change. This authorizes retaining the
opt-in DEBUG instrumentation as a separate deliverable. It does not establish
the unresolved cause of the earlier recurrence or add another recovery policy.
The older untracked runtime-injection scripts are excluded from this PR.

The branch was advanced to main `f261989`; its only change from the original
verification base `0537137` is `AGENTS.md`. The Swift source used by the complete
verification above is unchanged, so those complete-run results are retained
without repeating the same Host stress workload for a documentation-only base
update.

Before delivery, all 18 lifecycle tests passed with tracing enabled. Both
`swift build` and `swift build --product MuxHavenMac` exited 0 again on this
branch. The historical full-suite Host failures remain disclosed above; the
focused run is not a claim that the full suite is green.
