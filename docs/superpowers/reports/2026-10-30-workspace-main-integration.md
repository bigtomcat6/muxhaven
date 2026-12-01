# Workspace improvements integration with current main

Date: 2026-10-30 (Australia/Sydney).
Status: **Integrated candidate accepted by the complete serial/automated gate.** Provider, physical input and coherent-frame acceptance remain OPEN.

## Source and delivery scope

The reviewed workspace feature tip is `a73d9024ed0191b5e3b6401fb8fb44f4cdf59ec9`.
Integration combines it with remote main `000e026970d5e46d16e045e54cc08c81081c4df3`
(PR #55), including the intervening OpenCode shared services/native tabs, IME,
theme and framed-sidebar changes. The delivery branch is
`hao/cwt/workspace-improvements-integration`; the original feature branch and its
ignored performance evidence remain preserved. The user authorized PR creation
and squash merge, with no release or installation.

The PR includes the cumulative approved workspace improvements: structural Claude
file-permission summaries, per-worktree background HEAD refresh and opt-in traces,
loaded-session Quick switch, bounded read-only Git review/editor handoff, and
worktree-aware session launch. Its [integrated acceptance index](2026-10-27-workspace-improvements-acceptance.md)
links the original phase-specific evidence and open gates.

## Conflict decisions

Twenty-five conflicted files were resolved explicitly after comparing both parent
implementations. Preferences keep theme, recent-session records and editor choice;
both localizations retain all entries without duplicate keys. Runtime info and
Hello preserve status revision 4, OpenCode launch revision 3 and tab/native/shared
revision 1, plus independent repository/worktree revision 1. Missing older-Host
fields remain unsupported and transport version 1 stays unchanged.

Repository read/mutation cancellation, bounded requests and the 90-second mutation
RPC deadline coexist with OpenCode pre-send cancellation. Main's channel delta
from the common base was only the cancellation argument and its pre-send guard;
these were carried into the existing repository-aware implementation. Service
shutdown retains repository/locator joins and OpenCode control/broker cleanup.
Main's dedicated-thread harness lookup supersedes the predecessor Dispatch
variant. Main's bounded CPU-fixture executor remains on its heavy CPU suites;
existing workspace I/O-fixture offload remains separate.

Native attachment admission and IME handling follow main, with default-off
input/feed tracing preserved, including full-resync tracing at the new admission
boundary. Session-folder editing and theme settings coexist. The native Xcode
source inventory was regenerated.

The existing sidebar regression observed RED: keyboard/programmatic selection
lost recent records and could select a removed terminal. The integrated binding
now checks loaded membership and records the selection while keeping pointer
selection separate from its explicit attention-navigation tap. The complete
56-test focused integration window passed after this correction. The revision-3
legacy fixture was updated to expect older status support under the existing
revision-4 contract, with no implicit repository/worktree capability.

## Independent integration review

One fresh `gpt-6-astra/high` read-only review of the immutable candidate found
**0 Critical, 2 Important and 0 Minor** findings. Both Important findings observed
RED and were corrected in one TDD pass:

- A non-key Quick switch commit had already submitted `focusAttention`; dismissal
  called `open` again and cancelled/reissued that operation. Dismissal now only
  acknowledges the validated selected session as read. The held-operation
  regression verifies the same intent, one operation and zero cancellation;
  existing sheet/key-transition read tests continue to pass.
- Quick switch subtitles read only the selected activity, ignoring aggregate
  OpenCode pending requests. Displayed status now uses the session-aware label.
  Complete and incomplete aggregate-request regressions cover working/completed
  selected activity and truthful waiting/unconfirmed text. Working membership
  still requires observed activity, independently of pending requests.

The combined Quick switch/panel/OpenCode-navigation window passed **41 tests**
after the fixes. No re-review was dispatched; final full verification follows.

## Verification and preserved RED

The first default-parallel `swift test` reported Mac 250, Ingress 37, Host 725 and
Core 157 tests, with **19 Host issues**: 17 in `TerminalStatusRouterTests`
(`startupRefusalThenHeldSubscriptionRoutesRealMonitorEvents`,
`establishedEOFThenRealReconnectedHeadersCannotClearRouterLoss`,
`defaultModelLifecyclePublishesCompletedInsteadOfIdleOrWorking`,
`monitorLossAndOldGenerationCannotCompleteNewHarness`), one
`PTYReadEOFTerminationTests.readEOFDoesNotPreventSafeTERMOrOwnerRelease` fixture
`readEOFDeadline`, and one `RuntimeIdentityTests.statusRevisionFourOnlyGatesTheStatusImplementation`
capability-fixture mismatch. The complete log is preserved locally.

The first full serial window reported 1,171 tests and only that deterministic
capability-fixture error. Main now requires an independent shared-service
capability for managed OpenCode; the older-status fixture was missing it. The
fixture now explicitly supplies it, while a new reverse assertion proves current
status support alone still cannot authorize a missing shared service. Its four
focused tests pass. No production gate was weakened. The other 18 default-run
issues have no confirmed causal attribution and are not relabelled environmental,
unrelated or fixed; their non-reproduction in the serial window is narrower evidence.

Main's [own integration report](2026-10-29-native-tabs-main-integration.md)
records 29 default-parallel issues and an explicit complete
`swift test --no-parallel` acceptance policy, including separate strict-worker
checks. This integration follows that policy, without excluding product tests,
relaxing assertions/deadlines/budgets or claiming default-parallel reliability.
Both strict-worker regressions passed with
`LIBDISPATCH_COOPERATIVE_POOL_STRICT=1` (**2 tests**). The normal suite continues
to skip those conditional checks plus the existing private native OpenCode
retention fixture; the latter remains unprovisioned.

A later complete-serial attempt was interrupted after an owned test-helper hang.
A three-second stack sample located `BudgetIsolationTests.separatePIDAndFailurePropagateWhileHeavyTestIsActive`
in `BudgetSubprocess.run` at a redundant `Process.waitUntilExit()`, after the
bounded loop had already observed termination; process-tree inspection found no
remaining child. Only that verified test helper received SIGTERM. The interrupted
window has no full-suite verdict, and its log, sample and stop receipt remain
preserved.

The test utility now reads the published termination status after its existing
bounded exit/output-drain loop, without entering a second unbounded run-loop wait.
Production code, the memory budget, ownership checks, output bound and deadlines
are unchanged. The actual budget/isolation/failure/overflow/deadline regressions
then passed **5 tests / 2 suites**. This is evidence about that test-helper wait,
not a cause or fix claim for the separate default-parallel monitor/EOF failures.

Final immutable-candidate checks all passed:

| Command | Result |
| --- | --- |
| `swift test --no-parallel` | **1,171 reported tests / 152 suites**: Mac 252/36, Ingress 37/7, Host 725/82, Core 157/27; zero issues. |
| Strict-worker filter with `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1` | **2 tests / 2 suites** pass, on the final helper. |
| `swift build` and `swift build --product MuxHavenMac` | Both pass. |
| `node --test scripts/opencode-bridge/bridge.test.mjs` | **112** pass. |
| `python3 -B -m unittest discover -s scripts/performance/tests -v` | **23** pass. |
| `python3 -B -m unittest discover -s scripts/opencode-bridge/tests -v` | **30** pass. |
| `python3 -B -m unittest discover -s scripts/release/tests -v` | **115** pass, including current native source inventory. |
| `bash scripts/app/test-build-app.sh` | Guarded local assembly, relocation, ad-hoc signatures/resources, en/zh resolvers, helper isolation and refusal checks pass. |
| Source immutability, documentation links, privacy and whitespace checks | Pass. |

The two strict-worker checks and the unprovisioned private native OpenCode fixture
are skipped by the normal full run; the strict pair passed separately. Nested
budget children are not counted again. Source/packaging warnings include inherited
deprecated spawn-chdir, capture-ownership and unused drop-result diagnostics; no
warning suppression or unrelated warning cleanup was introduced.

All 333 candidate Swift-source hashes were preserved and freshly verified before
commit. These checks ran on the merged, uncommitted candidate based at a73d902;
local assembled provenance therefore records a dirty candidate, not an executing
final-main build identity. A commit does not change those verified source bytes.
This is local validation, not remote CI, signing/notarization or installed-App
acceptance. The earlier failed and interrupted windows remain evidence.

## Evidence limits and declined judgments

- The two parents' unrelated implementations retain their earlier reviews; this
  review covered integration seams, not a fresh audit of every parent change.
- The frozen performance matrix/arithmetic remains previously reviewed evidence.
  Its source is 38ac42a; it does not measure this newly integrated production tree.
  Retain 120 stays the production decision, and the merged tree has no new
  measured responsiveness or delivered-throughput claim.
- Physical keyboards/IMEs, real-provider requests, notification interaction,
  audible VoiceOver and standard installed App/Host behavior remain with their
  owning acceptance gates.
- Signing, notarization, installation and release are outside this PR/squash task.
- Default-parallel failure causes remain unproven. Full serial success, when
  recorded, must not be represented as parallel reliability or a causal fix.

The original untracked handoff remains untouched. Raw receipts, original driver
snapshots, native binaries and matching shared release objects remain ignored
local evidence; Git delivery carries sanitized numeric exports and reports only.

Deferred minors: **none**.

Candidate Swift-source-set SHA-256: `47881bc3896832fa3c60bc079794892b20ef8ad58256da4797adcac09cb76361`.
