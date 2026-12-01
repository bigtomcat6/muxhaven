# Workspace responsiveness — partial acceptance

Status: **PARTIAL / OPEN for visible-frame and physical acceptance.** P3 has now completed a matched 180-window 120/60/30 comparison and selects retain 120; P4 controlled native-fixture runtime matrix and three foreground returns completed. See the [2026-10-30 runtime report](2026-10-30-workspace-responsiveness-runtime.md) for frozen identities, numeric results, failures and remaining gates. This does not close attributable visible latency, physical acceptance, the historical foreground-stall investigation or any phase-1 provider gate.

Historical sections below retain the original P1/P2 validation snapshot and its failures; the dated runtime report supersedes only its previously unexecuted P3/P4 disposition.

Original scope: documentation disposition after actual P1/P2 execution, under the approved [plan](../plans/2026-10-27-workspace-02-responsiveness.md#task-p3-choose-presentation-changes-from-evidence) and [design §4](../specs/2026-10-27-workspace-improvements-design.md#4-phase-2-measured-responsiveness). No new design, runtime harness, tuning or product-code change is selected here.

## Historical P1/P2 source identity and evidence provenance

- Branch: `feat/workspace-responsiveness`.
- P1: `3783d0a0f9ce70487fa578838a8774290ea7530f`, tree `f8583d6f7414e03ad280e24503863bbd0879822b`.
- P2/current: `68ea080d9d69485f1712868d687aa2ec27d7fcb8`, tree `d264631dd820f5431ec0f83879025f2ec0fb9717` (before this documentation).
- Independent validation ran at P1 HEAD plus the uncommitted eight-file P2 delta, not an executing `68ea080` binary. That reviewed delta has SHA-256 `402aa709b61c6aa309cf1443fa8709d311597f48cee271503cbe6b3e63e9051a`; its recorded eight-file aggregate was `f4eeef3b5c708c62fb4f0bc45311cf0ab5ff3208b562d7b6a26f23c35a0a36de`, unchanged during validation. Current source is byte-equivalent to that candidate: the complete delta reverse-checks against current files, and P2 changes exactly eight files (539 insertions, 22 deletions).
- Guarded packaging/workspace parsing below are inherited implementer checks on the same immutable candidate, **not independently rerun**. The package artifact came from `3783d0a` plus dirty P2 source; it does not establish an executing App/Host identity pair for `68ea080`.
- This documentation pass newly checked only source facts/equivalence, relative links, whitespace (including the new report) and unchanged source/test/resource hashes. It did not rerun tests/builds or launch/probe a runtime. Prior evidence is retained in the task-local P1/P2 reports, independent validation record and logs; private scratch is not a public evidence link.

## Historical P1/P2 implementation boundaries

P1 adds the [deterministic bounded workload and trace documentation](../../../scripts/performance/README.md). Exact opt-in is `MUXHAVEN_PERFORMANCE_TRACE=1` in each owning process; enabling the GUI does not enable an existing Host. Disabled tracing creates no per-frame records, UUID or signposter. Enabled stores retain at most 4,096 marks per tracer; marks contain only per-tracer UUID, monotonic time, typed phase, byte count and row count, never terminal content, titles, commands, paths or provider text. UUIDs are not per-input or shared cross-process correlation identities. Host encode/resync marks are completion events, not measured durations.

Client tracing covers successful input send and presentation feed only. The pinned renderer's existing global frame callback supplies no view/content/generation/marker attribution; the implementation never installs, replaces or clears it. No measured input-to-feed, input-to-echo, render or scan-out latency is claimed. AppKit attachment tests use a synthetic Host, not a paired live PTY benchmark.

P2 owns one serial utility Dispatch read queue through `BranchReadService`. Canonical **per-worktree gitDirectory**, not shared commonDirectory, is the deduplication key. Periodic filesystem work runs off MainActor and the cooperative executor. UI state stays MainActor-owned. One task owns the batch until actual I/O drains, even after cancellation; generations and terminal-entry incarnations reject obsolete/replaced results. A completed missing requested key clears only its still-matching entry; unrequested entries and cancelled/obsolete batches are untouched.

Visible refresh retains the two-second cadence; hiding invalidates/cancels branch work, and returning refreshes immediately when the previous owner drains. Host health/catalogue work stays independent. Quit drains owned lifecycle work. Production tests cover off-main read counters, shared/symlink deduplication, real isolated linked worktrees with distinct HEADs, failed-key clearing, stale A → B → A entries, pre-cancellation, hidden zero reads, foreground coalescing, one-in-flight hide/show and continued hidden health checks. Initial registration/group assignment remains synchronous and semantically unchanged.

Host PTY/canonical-screen ownership, client presentation-only attachment, parsing, MAIN/ALT/resync/buffer limits, input/focus/IME paths, dependencies and wire contracts are unchanged. Trace privacy and disabled paths are tested at their owning production boundaries.

## Automated evidence (inherited; no reruns in this documentation pass)

All commands ran from repository root on macOS arm64. Independent checks ran once each in the normal inherited environment, without concurrency/environment overrides or retry-until-green.

| Exact command | Evidence and result |
| --- | --- |
| `swift test` | Independent: exit 0, 839 tests / 105 suites, zero failures, one isolated native-fixture skip. |
| `swift test --no-parallel` | Independent: exit 0, same 839 / 105 and skip. |
| `swift build` | Independent: exit 0. |
| `swift build --product MuxHavenMac` | Independent: exit 0. |
| `python3 -B -m unittest discover -s scripts/performance/tests -v` | Independent: exit 0, 5 tests OK. |
| `python3 -B -m unittest discover -s scripts/release/tests -v` | Independent: exit 0, 109 tests OK, including exact native source inventory. |
| `git diff --check` | Independent: exit 0; documentation pass separately checks its own diff. |
| `swift test --filter 'BranchReadServiceTests\|BranchRefreshTests\|RepositoryResolverTests\|SessionGroupingTests\|ProjectOrderTests\|SessionOrderTests'` | Implementer: exit 0, 38 tests / 6 suites. |
| `MUXHAVEN_PERFORMANCE_TRACE=1 swift test --filter 'PerformanceTraceTests\|TerminalPerformanceTraceTests\|TerminalPerformanceAttachmentTests\|PresentationEncoderTests\|TerminalConnectionTests\|TerminalInputContextTests\|TerminalAttachmentLayoutTests'` | Implementer: exit 0, 68 tests / 7 suites. |
| `xcodebuild -list -workspace MuxHavenRelease.xcworkspace` | Implementer: exit 0, workspace/packages parse; not a native Xcode compile/runtime test. |
| `bash scripts/app/test-build-app.sh` | Implementer: exit 0, guarded non-installed assembly, signatures/resources/relocation, en/zh Strings, helper isolation and refusal fixtures PASS. Not installation, release signing or live acceptance. |

Table filter pipes are regex alternation (Markdown-escaped), not literal shell backslashes. Each independent full run comprised Mac 151 tests / 21 suites, Ingress 31 / 6, Host 534 / 58 and Core 123 / 20. The nested budget-child summary is not an extra target. `nativeResumeAndConfigSurviveHostLoss` skipped because the isolated native OpenCode fixture was unprovisioned; no native/provider acceptance follows.

Incremental independent checks emitted no compiler warnings. Earlier compilation exposed existing fixture Sendable-capture diagnostics; cold packaging retained `OpenCodeVersionProbe.swift:49` deprecated spawn-chdir and `SessionOrderDrop.swift:68` / `SidebarProjectHeader.swift:72` weak-capture warnings. Expected argparse rejection/negative-path Host output is not a hidden test failure. P1's forced no-`os` `swiftc -swift-version 6 -typecheck` probe observed RED/GREEN on a conditional copy of the production tracer; **not a real Linux build/run**.

### Preserved full-suite RED and unknown attribution

The implementer's first full attempt hit a 120-second shell deadline: incomplete, no verdict. Its separately completed `swift test` exited 1 with six Host assertions across the same 839 / 105 count:

- `HarnessLocatorTests`: `cancellingSharedFlightFailsClosedWithoutNegativeCache`, `cancellationAndOversizedOutputAreBounded` and `realZshStartupCancellationReapsOwnedChild` lacked fixture readiness within the existing two-second deadline.
- `oversizedOutputStopsWithoutCancellation` and `realZshStartupOverflowReapsOwnedChild` exceeded existing two-second elapsed bounds (2.275110167 s and 2.315755125 s).
- `TerminalStatusRouterTests.establishedEOFThenRealReconnectedHeadersCannotClearRouterLoss` observed one request instead of two within its deadline.

One diagnostic `swift test --filter 'HarnessLocatorTests|TerminalStatusRouterTests'` passed 49 tests / 2 suites; it does not replace that full RED. Later independent default/serial passes satisfy this validation window, not proof of a flakiness fix or baseline non-causation. Original failures, historical reconnect flakiness and introduced-versus-baseline attribution remain unresolved; they are not classified as environmental or unrelated to P2.

## P3 disposition — evaluated; retain 120

`PresentationCadence` remains `.nanoseconds(8_333_334)`. The [complete matched comparison](2026-10-30-workspace-responsiveness-runtime.md#p3-comparison-and-decision) now establishes that 60/30 reduce CPU but fail the ≤10% relative echo p95 regression gate in every condition. Both also lack attributable visible-frame and lower-cadence foreground evidence. Retain 120 is an evaluated outcome, not an unexecuted default or a claimed optimization.

## P4 runtime complete within fixture; physical/visible acceptance OPEN

The [dated runtime report](2026-10-30-workspace-responsiveness-runtime.md) supplies 180 windows across all requested PTY/grid/visibility/cadence conditions, five repeats each, 2,000-line reattach, 21,600 echoes, CPU/footprint/process/encode/resync/HEAD metrics and three returns after five minutes background. All qualified receipts have joined cleanup. It separates the discarded historical cohort, explicit user cancellation and corrected frozen cohort.

Input-to-client-emulator and replacement-view timing are proxies. Coherent displayed-frame budgets, physical Sogou/Apple Pinyin, focus/scroll/resize/attach-detach, normal packaged-app acceptance and the foreground-stall investigation remain OPEN. The fixture's isolated owned entrypoints resolve the earlier lack of a safe paired benchmark seam without changing production Host/service ownership. They do not establish real-provider or standard installed-app acceptance.

No provider probe, trust decision, installation, user Host replacement, merge, push or publication occurred. Preserve [phase-1 status acceptance](2026-10-27-workspace-01-agent-status-acceptance.md) and the historical full-suite RED above.
