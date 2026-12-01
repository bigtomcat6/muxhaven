# Responsiveness Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans for native execution, or superpowers:subagent-driven-development if the user selects delegation. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Remove periodic main-thread branch I/O and validate terminal responsiveness with matched, reproducible workloads.

**Architecture:** Keep Host processing and renderer ownership unchanged. Add a bounded background HEAD reader and opt-in structural timing telemetry. Change presentation cadence only after measured benefit and terminal correctness tests.

**Tech Stack:** Swift 6, Foundation/Dispatch, os signposts, Swift Testing, Python standard library for deterministic synthetic output.

**Spec:** [Workspace design §§2,4,8](../specs/2026-10-27-workspace-improvements-design.md); [master](2026-10-27-workspace-improvements.md).

**Execution status (2026-10-30):** P3 evaluated: retain 120. P4 controlled native-fixture matrix complete (180 windows and three foreground returns); coherent displayed-frame/physical gates remain OPEN. See the [runtime evidence](../reports/2026-10-30-workspace-responsiveness-runtime.md). The task text below retains the approved requirements.

## Global Constraints

- SwiftPM tools 6.2, Swift 6 language mode, macOS 26+, Apple Silicon.
- Core stays Foundation-only; Host stays free of SwiftUI/AppKit.
- No new third-party dependencies. Use system Git through explicit argv, not shell command interpolation.
- Preserve existing sessions, global harness/shell configuration, notify chains, ingress permissions, generation checks and bounded streams.
- Source identifiers, comments and committed documentation are English. User-facing copy uses Strings and both en/zh-Hans localizations.
- Never pause PTY parsing, drop arbitrary VT deltas, disable input/focus correctness or bypass running-bundle guards to improve a metric.

## Review Focus

- Historical installed-app measurements cannot establish a current-build regression: P1/P4.
- Same-repository linked worktrees can have different HEADs: P2.
- Hidden-window suspension and old async results cannot break health checks or overwrite a new session: P2.
- Lower encode cadence must preserve MAIN/ALT, scrollback, overflow resync, resize and first output: P3.
- Synthetic render callbacks are latency proxies, not physical keyboard/compositor acceptance: P1/P4.

## Task P1: repeatable baseline and structural tracing

**Files:** Create `scripts/performance/README.md`, `scripts/performance/terminal-workload.py`, `scripts/performance/tests/test_workload.py`, `Apps/MuxHavenMac/Terminal/TerminalPerformanceTrace.swift`, `Packages/MuxHavenHost/Sources/MuxHavenHost/Presentation/PresentationPerformanceTrace.swift`; instrument existing `TerminalAttachmentView.swift`, `TerminalConnection.swift`, `HostedTerminal.swift`, `PresentationEncoder.swift`; add `Packages/MuxHavenHost/Tests/MuxHavenHostTests/PerformanceTraceTests.swift` and `Tests/MuxHavenMacTests/TerminalPerformanceTraceTests.swift`.

**Interfaces:** Internal trace marks carry sample UUID, monotonic time, byte/row count and phase (`inputSent`, `presentationApplied`, `displayCompleted`, `encode`, `fullResync`). Enable only through `MUXHAVEN_PERFORMANCE_TRACE=1`; disabled mode does not allocate a record per frame. Never record terminal bytes, titles, commands, paths or provider text. Synthetic workload CLI: `python3 scripts/performance/terminal-workload.py --lines-per-second 1000 --seconds 60 --columns 160`.

- [ ] Write output determinism/bounds tests and trace privacy/disabled-path tests. Host `PerformanceTraceTests` exercises PresentationPerformanceTrace; Mac `TerminalPerformanceTraceTests` exercises TerminalPerformanceTrace at its client boundary. Do not import the Mac target into Host tests. Assert the workload emits exactly the configured number of synthetic records, no subprocess/provider is launched, and both production tracers store zero records when disabled and never emit synthetic secret terminal content.
- [ ] Observe RED with `python3 -B -m unittest discover -s scripts/performance/tests -v` and `swift test --filter 'PerformanceTraceTests|TerminalPerformanceTraceTests'`.
- [ ] Implement deterministic output and opt-in timing around actual production boundaries. Pair the last expected synthetic screen marker with a real renderer display callback; label it a client-render proxy, not a physical scan-out measurement. If the renderer exposes no trustworthy completion callback, report application-to-feed timing separately and leave visible-latency acceptance open.
- [ ] Observe GREEN; run a baseline in an owned disposable Host/app, recording both executing build identities, grid, fonts, workload, session count and power/display conditions. Do not capture active user terminals or replace their Host.
- [ ] Commit `test(perf): add reproducible terminal responsiveness measurements`.

## Task P2: deduplicate HEAD reads off MainActor

**Files:** Create `Packages/MuxHavenHost/Sources/MuxHavenHost/Grouping/BranchReadService.swift`, `Packages/MuxHavenHost/Tests/MuxHavenHostTests/BranchReadServiceTests.swift`, `Tests/MuxHavenMacTests/BranchRefreshTests.swift`; modify `Apps/MuxHavenMac/AppModel.swift`, create `AppModel+BranchRefresh.swift`, and modify `SessionPresentationStore.swift`/`ContentView.swift` in the Mac app.

**Interfaces:** `public actor BranchReadService { public func read(gitDirectories: [URL]) async -> [URL: HeadState] }`, using one owned serial I/O queue and the existing bounded RepositoryResolver.readHead implementation. `SessionPresentationStore.applyHeads(_ heads: [URL: HeadState], generation: UInt64)` updates only still-matching registered entries. Before dispatch, retain the generation's canonical requested-key set and terminal-entry/gitDirectory identities in the store. In a completed current batch, an absent requested key means unavailable and clears that still-matching entry's head to nil; unrequested or replaced entries are untouched. Discard cancelled/obsolete results entirely, not as an empty completed map, and release the batch snapshot on completion/invalidation. AppModel owns one cancellable refresh task; it is separate from existing Host health/availability work.

- [ ] Add `sharedWorktreeReadsOnce`, `linkedWorktreesKeepDifferentHeads`, `hiddenWindowDoesNotRead`, `foregroundRefreshesOnce`, `lateResultCannotUpdateReplacedEntry`, and `healthChecksContinueWhenHidden`. Inject the file-read boundary in tests; assert `readCount(sharedGitDirectory) == 1`, each linked gitDirectory is read independently, and hidden reads remain zero across simulated cadence ticks. Add `failedRequestedHeadClearsPreviousValue`: after a successful read, delete/corrupt/make HEAD unreadable and assert the completed batch clears its head to nil, while unrequested/replaced entries retain their values. A cancelled/obsolete batch must clear nothing.
- [ ] Observe RED: `swift test --filter 'BranchReadServiceTests|BranchRefreshTests'`.
- [ ] Implement deduplication on canonical per-worktree gitDirectory, async result fan-out and one-in-flight/generation ownership. Preserve the existing visible two-second cadence; pause only branch refresh when invisible and refresh immediately on return. Keep initial group assignment and unread/manual ordering semantics unchanged. Removed/missing repositories yield unavailable branch display, never stale reassignment.
- [ ] Observe GREEN with the same filter plus `RepositoryResolverTests|SessionGroupingTests|ProjectOrderTests|SessionOrderTests`. Inspect thread/signpost evidence to confirm periodic file reads occur off MainActor.
- [ ] Commit `perf(mac): deduplicate branch refresh off the main actor`.

## Task P3: choose presentation changes from evidence

**Files:** Evaluate existing `PresentationCadence.swift`, `PresentationEncoder.swift`, `HostedTerminal.swift`, `TerminalAttachmentView.swift`, `AppModel.swift`; extend existing `PresentationSchedulingTests.swift`, `PresentationEncoderTests.swift`, `EncodeCostTests.swift`, `BudgetTests.swift`, and `TerminalInputContextTests.swift` only for the chosen demonstrated path. Do not rewrite all these components by default.

**Interfaces:** Preserve `PresentationCadence.deadline(at:)`/`beganEncoding(at:)`, attach-first-full-resync and existing PresentationUpdate semantics. Prototype 120/60/30 budgets in separate local revisions without a new persisted user setting. The current 120 baseline remains production behavior unless the design's evidence gate passes.

- [ ] Compare matched 120/60/30 runs. Require ≥15% lower median combined GUI+Host CPU, ≤10% p95 input-latency regression and all absolute budgets before selecting a cadence change. If none qualifies, record “retain 120”; that is a valid evaluated outcome, not an invented optimization.
- [ ] For a qualifying candidate or another measured cost, first add an observable regression. Assert first output after idle is not timer-debounced, a late wake does not produce catch-up bursts, independent MAIN/ALT replica snapshots converge, dirty styled scrollback survives overflow and the final-drain behavior stays bounded. If the problem is catalogue/layout work, add the corresponding update-count/identity regression instead of a cadence test.
- [ ] Observe RED with the affected filter, normally `swift test --filter 'PresentationSchedulingTests|PresentationEncoderTests|EncodeCostTests|BudgetTests'`. No code change is needed if measurements select retaining existing behavior.
- [ ] Implement only the selected path; observe GREEN and repeat the matched workload. Do not replace SwiftTerm, relax buffer limits, remove animation accessibility handling or change terminal ownership.
- [ ] Commit a qualifying fix as `perf(terminal): reduce measured presentation overhead`, or include the retain-120 decision in P4 without a product-code commit.

## Task P4: acceptance and final evidence

**Files:** Create `docs/superpowers/reports/2026-10-27-workspace-02-responsiveness-acceptance.md` after execution; update README only with supported claims and keep historical investigations intact.

- [ ] Run full `swift test`, `swift build`, `swift build --product MuxHavenMac` and workload-tool tests; update/verify the native source inventory for new Swift files.
- [ ] Benchmark 1, 8 and 32 controlled PTYs, with one busy output stream, grids 80×24 and 160×50, visible versus hidden window, and a 2,000-line scrollback reattach. Warm up for 30 seconds, measure 60 seconds, repeat each compared condition five times. Test three returns after five minutes in the background; keep source, Host, workload and display conditions matched.
- [ ] Record p50/p95, CPU medians/ranges, footprint, process count, encoding/resync counts and branch-read counts. Targets are ≤50 ms input/render, ≤150 ms session switch, ≤250 ms foreground return. Clearly distinguish actual display observations from render proxies and retain a missing measurement as open.
- [ ] Exercise physical Sogou/Apple Pinyin, focus changes, scrolling, resizing and attach/detach; unit timing cannot substitute for them. If a foreground stall recurs, record it and continue diagnosis instead of declaring the symptom fixed from a lower CPU reading.
- [ ] Review the scoped diff and commit `docs(perf): record matched responsiveness acceptance`.
