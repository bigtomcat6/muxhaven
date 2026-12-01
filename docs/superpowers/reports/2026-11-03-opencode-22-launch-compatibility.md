# OpenCode 2.2.x launch compatibility repair

## Failure and resulting behavior

Updating the OpenCode executable from 2.2.0 to 2.2.5 caused new launches to fail
with `unsupportedRuntime`. The runtime classifier and several downstream
boundaries only admitted the exact 2.1.4 and 2.2.0 releases.

The compatibility policy now admits stable numeric `2.2.x` releases through the
existing v2 transport. It retains 2.1.4 and v1 behavior and rejects prerelease,
build-suffixed and 2.3.x versions. This is a patch-series admission policy, not a
claim that every future release has completed native acceptance.

The same policy covers runtime classification, shared-service acquire wire
validation, zsh launch receipts, bridge negotiation, native tabs, and shared-service
cleanup ownership. The bridge hello reports the actual installed version.
Reports must still match the exact version and identity of their launch; accepting
the patch series does not allow one launch's evidence to stand in for another.

Host launch revision 4 advertises the broader policy. A revision 3 Host can still
serve 2.2.0; other 2.2 patches require the updated Host. Existing transports retain
their historical wire enum value. No live Host or terminal is replaced by building
the repair.

## Source and bounded runtime evidence

- The installed 2.2.5 executable passed the production hook's version-aware launch
  query in a disposable HOME. It produced a v2 profile, exact `2.2.5` receipt and
  CLI plugin overlay. Only `--version` ran; no TUI, service or model request ran.
- Official tag-tree comparison found unchanged TUI plugin contracts and host API
  implementation under `packages/plugin/src/tui` and `packages/tui/src/plugin`
  between [2.2.0 and 2.2.5](https://github.com/anomalyco/opencode/compare/v2.2.0...v2.2.5).
  Event transport interfaces were unchanged. This does not establish every provider
  behavior. See the [2.2.5 release](https://github.com/anomalyco/opencode/releases/tag/v2.2.5).
- New regression tests failed before repair for runtime admission, older-Host
  gating, native reports, background-tab ownership and shared-service wire acquire.
- Synthetic Host tests exercise direct and real-zsh integrated launches, with and
  without a saved configuration, for 2.1.4, 2.2.0, 2.2.5 and 2.2.99. Both launch
  paths retain one compatible shared-service registry.
- The dependency-free bridge suite passed all 127 tests, including 2.2.5's actual
  version in the control hello, native tabs, permission attention, completion,
  selection changes and replay rejection.

## Verification and rollout

After rebasing onto `e56fc31` (including the activity-monitoring and test-lifecycle
repairs), the final PR tree passed:

- `swift test`: 1,190 tests across all targets (Core 159, Ingress 38, Mac 262,
  Host 730, and the separate control-lease suite 1).
- `node --test scripts/opencode-bridge/bridge.test.mjs`: 127 tests.
- `swift build` and `swift build --product MuxHavenMac`.
- `git diff --check` and an independent review of the rebase conflict resolution.
  The current active-monitoring and replay-protection changes were retained.

The checks below document the earlier build on the original `bbad749` base;
they are retained as investigation evidence, rather than the final PR verdict.
The local App package predates the rebase and was not installed.

- `swift build`: passed.
- `swift build --product MuxHavenMac`: passed.
- `bash scripts/app/test-build-app.sh`: passed, including signatures, relocated
  resources, both language resolvers, helper isolation and running-bundle guards.
- `git diff --check`: passed.
- Earlier `swift test` on that original base: failed. Core (158), Ingress (38), Mac (253) and the separate
  control-lease suite (1) passed; Host ran 726 tests and reported 26 issues across
  nine timing/concurrency-sensitive test functions. The expanded OpenCode version,
  shared-service wire and direct/integrated startup regressions passed.

The failing functions in that full run were:

- `TerminalStatusRouterTests.releasingRouterCancelsItsOwnedMonitor`
- `TerminalStatusRouterTests.queuedOldGenerationCannotRebindAfterOpenCodeRestart`
- `TerminalStatusRouterTests.establishedEOFThenRealReconnectedHeadersCannotClearRouterLoss`
- `TerminalStatusRouterTests.defaultModelLifecyclePublishesCompletedInsteadOfIdleOrWorking`
- `TerminalStatusRouterTests.startupRefusalThenHeldSubscriptionRoutesRealMonitorEvents`
- `TerminalStatusRouterTests.stoppedStartupGenerationCannotLoseNewOpenCodeAfterOldDeadline`
- `TerminalStatusRouterTests.monitorLossAndOldGenerationCannotCompleteNewHarness`
- `OpenCodeServiceServerTests.brokerAdmissionIsBounded`
- `PTYReadEOFTerminationTests.readEOFDoesNotPreventSafeTERMOrOwnerRelease`

A focused rerun of all three failing suites passed: 34 tests in 3 suites,
including every function listed above. The full-suite failures remain recorded;
this is not a green full-suite result.

The first full Swift run reported one PTY EOF deadline failure in
`PTYReadEOFTerminationTests.readEOFDoesNotPreventSafeTERMOrOwnerRelease(false)`.
The complete PTY suite passed on its isolated rerun, alongside the expanded
OpenCode launch and service-wire regressions. No PTY implementation was changed.

The observed installed App was 0.1.14 and the running background Host was 0.1.13,
with three live terminals. They were preserved. Applying the repair to that
installation requires both an updated App and an explicit background-Host update;
the existing update flow ends active terminals and therefore needs the user's
decision. Local ad-hoc packaging does not establish a signed/notarized release.

Real 2.2.5 TUI/provider operation, physical keyboard behavior and full window
acceptance remain unverified. Historical 2.2.0 native-tab evidence remains scoped
to that version.
