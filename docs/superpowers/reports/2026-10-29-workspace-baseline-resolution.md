# Workspace baseline repair — cooperative test workers

Date: 2026-10-29. Status: **BASELINE GATE CLEARED — automated verification complete**.

## Problem and bounded correction

The user resumed the paused investigation and requested autonomous resolution of the baseline
blocker before quick-switch implementation. The retained predecessor is `8219dc55aae9f01090ae027797f758abbe6e1182`
on `feat/workspace-quick-switch`. Q1/Q2/Q3 remain unimplemented.

A fresh default `swift test` on unchanged predecessor source exited 1: 839 tests / 105 suites,
with 26 Host issues across locator startup/timing, router state/reconnect and PTY read EOF.
The historical six/one/nine-issue windows remain separate evidence and are not reclassified.

Synchronous subprocess waits and large screen/encoding fixtures occupied Swift cooperative
workers during full-population startup. The prior owned sample observed both kinds of work.
Removing just three screen-heavy suites allowed the remaining population to pass, while moving
only subprocess waits passed once but failed the next full validation with six locator/PTY issues.
That first candidate was insufficient and is not the retained repair. The blocking resolver was
already offloaded and needed no additional production queue change.

The retained repair adds a recursive Swift Testing scope to six suites: BudgetTests,
BudgetIsolationTests, HookPackagingTests, EncodeCostTests, PresentationEncoderTests and
CanonicalScreenTests. It uses `withTaskExecutorPreference` with a concurrent Dispatch utility
queue, running their Swift task jobs outside the default cooperative pool while preserving
test task locals through [Swift task executor preference](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0417-task-executor-preference.md).
The installed Dispatch interface supplies its native TaskExecutor conformance
within the package's macOS 26 minimum; no custom executor or job ownership code is needed.
The executor preference and its routing regressions are macOS-only. Other platforms retain
their previous test scheduling; no Linux runtime or cross-platform validation is claimed.

Every existing test body, deadline, output limit, owned-child signaling/reaping and assertion
is unchanged. BudgetSubprocess.swift is byte-identical to the predecessor. The queue is concurrent
and EncodeCost retains its original local `.serialized` trait; no global concurrency limit or
test exclusion is retained. New regression tests verify actual synchronous and parameterized
bodies, explicit executor selection, exact queue execution, Test.current attribution and routing
after suspension. A pass-through scope produced the intended missing-executor failures first.
Locator, router and PTY suites retain their existing execution and deadline assertions, including
the regression requiring unrelated cooperative work to progress during blocked locator lookups.

## Recorded windows

These are distinct windows, not retries that erase earlier failures. Nested budget-child 1/1
summaries are not extra parent coverage. Logs and exit files remain private and Git-ignored under
`.superpowers/sdd/2026-10-27-workspace-03-quick-switch/logs/`.

| Window | Recorded result | Evidence directory |
| --- | --- | --- |
| Restored-source default baseline | Exit 1; 839 tests / 105 suites; 26 Host issues; 256.904 s including 95.45 s build | `resume-baseline/` |
| Controlled Host population without the three screen-heavy suites | Exit 0; 494 / 55; diagnostic only, not acceptance | `resume-population-without-screen-heavy/` |
| First candidate's boundary regression with direct execution | Exit 1; intended `!occupiedTask` failure; 1 / 1 | `resume-regression-red/` |
| First affected-test build | Compile failure in the async stall fixture; corrected in that superseded candidate | `resume-focused-green/` |
| First candidate's affected tests after async correction | Exit 0; 58 / 7 | `resume-focused-green-2/` |
| First subprocess-only full candidate | Exit 0; 840 / 106; 158.837 s | `resume-full-candidate/` |
| Reversal to synchronous execution, only its new regression excluded | Exit 1; 839 / 105; 24 Host issues; 145.248 s | `resume-causal-reversal/` |
| First candidate restored after review | Exit 1; 840 / 106; six locator/PTY issues; 171.147 s. Insufficient; superseded | `resume-final-validation/` |
| Retained scope regression with pass-through implementation | Exit 1; 2 / 1; three intended missing-executor issues | `resume-heavy-scope-red/` |
| Retained executor scope regression | Exit 0; 2 / 1; synchronous and parameterized cases passed | `resume-heavy-scope-green/` |
| Complete scope candidate, default full suite | Exit 0; 841 / 106; 149.688 s | `resume-scoped-final-validation/` |
| Same candidate, `swift build` and `swift build --product MuxHavenMac` | Both exit 0 | `resume-scoped-final-validation/` |
| Final source after platform guards, repeated default full suite | Exit 0; 841 / 106; 171.486 s including rebuild | `resume-scoped-confirmation/` |
| Final `swift build` and `swift build --product MuxHavenMac` | Both exit 0 | `resume-scoped-confirmation/` |

The first candidate and its regression were preserved in ignored evidence and then removed.
The reversal's exclusion was diagnostic only. Final default runs include every original test
and the two retained scope regressions. No preceding RED is erased by later passes.
Both complete scope-validation windows contain Mac 151 / 21 suites, Ingress 31 / 6,
Host 536 / 59 and Core 123 / 20. Each retains the isolated native OpenCode fixture skip;
neither represents native/provider acceptance. The new regression was observed RED before GREEN,
and the final original tests retain their existing assertions and normal inherited concurrency.

## Review and remaining acceptance

Independent read-only review identified a test-attribution issue in the superseded callback-based
candidate. The retained task-executor scope preserves the original assertion context directly.
The reviewer approved the revised source with no actionable finding, while keeping final full-suite
and build verification as separate gates. No new Sendable escape or dependency was introduced.
The final complete default run and both standard builds passed after the source was restored
to the retained implementation. `git diff --check` and exact original-body checks also passed.

This is a test-support correction. Product source, resolver timeout semantics, presentation cadence
and the approved feature inputs remain unchanged. The predecessor handoff describes the earlier
paused state; this report and the current execution ledger record the subsequent user-authorized resume.
Original ignored evidence and the uncommitted predecessor handoff remain preserved.
The supported scheduling correction does not identify an OS scheduler defect or establish that
every historical RED window had an identical cause. A recorded pass is not a failure-rate estimate.

Phase-1 provider/notification/physical acceptance and phase-2 paired-runtime, latency/CPU,
cadence-comparison and physical acceptance remain open. The isolated native OpenCode fixture
remains unprovisioned. No provider session, installation, executing Host replacement or release
acceptance follows from automated baseline repair.
