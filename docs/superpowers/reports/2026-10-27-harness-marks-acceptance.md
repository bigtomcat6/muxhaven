# Harness Marks — Acceptance

- Date: 2026-10-27 (Australia/Sydney); implementation began 2026-10-26.
- Base: main at a0981b0b7e98418cf90c4654cb487fbcf93bc875.
- Branch: hao/cwt/harness-marks.
- Environment: macOS 26.7.1, arm64, Swift 6.4; XcodeGen 2.45.3.
- Scope: complete the previously deferred Task 13. [Design and exact artwork provenance](../specs/2026-10-26-harness-marks-design.md); [implementation plan](../plans/2026-10-26-harness-marks.md).

## Implemented

- Shared HarnessMark renders native Clawd, Codex and OpenCode geometry. Shell retains its terminal SF Symbol.
- All existing shared-view consumers receive the marks: sidebar, Home, launch tiles and status popover. Session drag previews now consume the same view.
- Secondary monochrome styling, OpenCode's lighter inset, accessibility names and existing ended-row opacity are preserved.
- Clawd edges align to device pixels. Horizontal floor snapping preserves both eyes and separated feet at the smallest 16-point/1× size.
- The regenerated native release project includes HarnessMarkShapes.swift. NOTICE records third-party ownership and points to provenance.
- No Host, Ingress, Core, helper app, dependency or status-detection changes.

## Verification

| Check | Result |
| --- | --- |
| Existing StatusIndicatorSpecTests baseline | 14 passed |
| Original real-render regression | Failed as expected in all four size/appearance combinations: the three agents produced one identical image |
| Reviewer-requested 16-point/1× topology regression | Failed against nearest-edge rounding; passed after horizontal floor snapping |
| HarnessMarkTests | 5 passed, including distinct/nonblank actual ImageRenderer output at 16/20 points, 1×/2×, light/dark |
| Final Mac test target | 70 tests in 13 suites passed |
| Release policy/source-inventory suite | 109 passed |
| swift build | Passed |
| swift build --product MuxHavenMac | Passed |
| bash scripts/build-app.sh | Passed; local development app assembled |
| codesign --verify --deep --strict | Passed for the app and bundled helpers; ad-hoc development signature |
| git diff --check | Passed |
| Bare swift test | Failed in the unchanged Host target; final run: 462 Host tests, 27 issues in 11 test definitions. Other targets passed: Mac 70, Ingress 18, Hook 1, Core 113 |
| CI-equivalent xcrun swift test --arch arm64 --no-parallel | Passed: all 664 tests (Mac 70, Ingress 18, Hook 1, Host 462, Core 113); Host completed in 291.835 s |

The first bare run, before the Clawd follow-up, also failed in Host (27 issues in nine test definitions); Mac then had 69 passing tests. This report does not claim a clean bare-test run. The Host test target has no dependency on MuxHavenMac, and its sources, dependencies and tests are byte-for-byte unchanged from the base. No separate whole-base baseline run is claimed.

## Default scheduling failure names

First bare run:

- releasingRouterCancelsItsOwnedMonitor()
- realIngressOverflowOnBlockedTerminalQueueExplicitlyLosesMonitoring()
- defaultModelLifecyclePublishesCompletedInsteadOfIdleOrWorking()
- startupRefusalThenHeldSubscriptionRoutesRealMonitorEvents(port:)
- establishedEOFThenRealReconnectedHeadersCannotClearRouterLoss()
- monitorWaitsForApplicationAndCancellationReleasesBlockedDelivery()
- monitorLossAndOldGenerationCannotCompleteNewHarness()
- stoppedStartupGenerationCannotLoseNewOpenCodeAfterOldDeadline(port:)
- readEOFDoesNotPreventSafeTERMOrOwnerRelease(releaseOwner:)
- run with 462 tests in 46 suites

Final bare run:

- startupRefusalThenHeldSubscriptionRoutesRealMonitorEvents(port:)
- releasingRouterCancelsItsOwnedMonitor()
- defaultModelLifecyclePublishesCompletedInsteadOfIdleOrWorking()
- oversizedOutputStopsWithoutCancellation()
- cancellationBeforeLookupDoesNotSpawnChild()
- realZshStartupOverflowReapsOwnedChild()
- cancellingSharedFlightFailsClosedWithoutNegativeCache()
- establishedEOFThenRealReconnectedHeadersCannotClearRouterLoss()
- cancellationAndOversizedOutputAreBounded()
- queuedOldGenerationCannotRebindAfterOpenCodeRestart()
- monitorLossAndOldGenerationCannotCompleteNewHarness()
- run with 462 tests in 46 suites

The repository's ci_post_clone.sh already uses --no-parallel to keep timing-sensitive process fixtures from competing with unrelated suites while preserving concurrency inside each test. The additional serial run follows that existing CI policy; it does not modify or skip tests. Every target passed on the first serial run. This is consistent with scheduling contention being relevant to the bare-run failures; it is not a separate investigation or repair of Host behavior.

## Visual inspection and review

Actual shared views were rendered offscreen in light/dark at 1× and 2×, displaying 16/20-point marks plus a 40-point detail column. All three agent marks are distinct and legible; OpenCode keeps its counter and lighter inset. The 1× Clawd render keeps both eyes and four separated feet.

A fresh independent code review found the original 16-point/1× Clawd feature collapse. It was reproduced by a failing test, fixed, and reviewed again. No important findings remained.

## Artifacts and limits

- Local development app: build/MuxHaven.app.
- Preview sheets: build/muxhaven-harness-marks-preview-1x.png and build/muxhaven-harness-marks-preview-2x.png.
- No installation, signed release, notarization, upload or merge was performed.
- No interactive VoiceOver/Increase Contrast or real-provider session exercise was performed. These are shared-renderer and build results, not end-to-end provider acceptance.
