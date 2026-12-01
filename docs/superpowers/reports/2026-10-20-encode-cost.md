# R7 — Release presentation encode cost (measurement only)

- **Date:** 2026-10-20.
- **Source baseline:** `b1db1278dd04c2a6f44311bbd92619fe51ce8cc4`, `feat/ui-shell`, plus the test-only benchmark committed with this report. Production encoder, terminal queue, resource limits and dependencies are unchanged.
- **Authority:** approved Phase 0–1 plan Task 10b R7; phased-delivery spec §§4–5; executor handoff §11 D10.
- **Outcome:** measurement complete, **incremental review target missed; owner decision pending**. This is not G1-R human acceptance, a latency guarantee, or an optimization.

## Reproduce

From the checkout root, without other builds/tests competing for the measurement:

```sh
swift test -c release --filter EncodeCostTests
```

The focused test is `Packages/MuxHavenHost/Tests/MuxHavenHostTests/EncodeCostTests.swift`, `medianOfFiveEncodingCalls`. SwiftPM builds the test and its dependencies in **release** configuration. Read the `configuration=release` lines, not build duration, total test duration, or debug-suite timing. No timing threshold is a test assertion: the test measures existing behavior and is expected to pass. No production RED→GREEN is claimed; fixture sanity and convergence checks passed initially, with no helper defect requiring a RED/fix cycle.

Environment: Apple M5 Max, arm64; macOS 26.4.1 (25E253); Apple Swift 6.2.4 (`swiftlang-6.2.4.1.4`, clang `1700.6.4.2`), driver 1.127.15; SwiftTerm pinned at `37cc25eeb8f3a06a86b2f13179d3c570d61cf478`. The focused final run passed **1 test / 1 suite**, exit 0 (2.976 s including untimed fixture/sanity/replay work; incremental release build 7.01 s).

## Workloads and timing boundary

Each workload has **five new canonical screens and five independent encoder states**. There is no excluded warm-up within the final five-sample run. Workload selection happens before the timer. `DispatchTime.now().uptimeNanoseconds` brackets only the call to `fullResync(from:)` or `update(from:)`, including its snapshot acquisition, history hashing, byte generation and encoder-cache changes. Screen creation, fixture generation/parsing, sanity snapshots, initial resync for (c), new-line feed, appending results, byte counting, printing and replica replay/validation are **outside** the timed interval. The two clock reads impose small uncorrected overhead. Outputs (and (c)'s initial resyncs) are retained through all five calls and consumed by checks; encoding results cannot be discarded as unused.

| Workload | Exact fixture / operation |
| --- | --- |
| (a) Worst-case full resync | Identical to Task 11 `BudgetTests`: 512 × 256, 2,256 populated lines, CRLF **between** lines, cycling 512 ASCII `A` with bold/italic/underline and foreground RGB(123,45,67)/background RGB(89,101,112), 256 wide `界`, and 512 combining `e\u{0301}`. Then `OSC 52;c;`, **4,194,240** `A` payload bytes (`maximumOscBytes - 64`), BEL. Exactly 2,000 history rows plus 256 visible rows. No Sixel. Time one `fullResync` on the completed fixture, not the near-4-MiB OSC parse. |
| (b) Typical colored shell full resync | 160 × 48, **2,048** short populated lines, CRLF between lines: synthetic green prompt with `git status --short`, red modified-file status, cyan build progress, green PASS line, cycling with an increasing `[index]`. Exactly **2,000 history rows plus 48 visible rows**, no accidental line wrapping. Not a transcript or maximum-style-per-cell fixture. Time one `fullResync`. |
| (c) Incremental after 100 lines | A fresh copy of (b), a fresh encoder primed by a full resync **outside** the timer, then **100 CRLF + new colored lines** (indices 2048–2147), also outside the timer. Time exactly one `update`; live top must advance by 100 and retained history stays at 2,000. No cache/state shared with (b) or another iteration. |

Sanity checks require correct row/column counts, expected text/color/wide/combining cells and typical history endpoints. Every output is nonempty; (a)/(b) contain the full-resync scrollback clear, (c) **must not** contain it. Each is replayed into an independent display emulator (primed for (c)); the existing convergence oracle checks cells/styles, history, cursor, colors and modes, including replica focus off and **zero emitted client bytes**. All five byte counts per workload must agree. These checks are untimed and do not assert the review thresholds.

## Final release samples

All values below are from the same final isolated run, in iteration order. Nanoseconds are the original clock values; milliseconds are conversions, not total wall time of the test process.

| Workload | Five encode durations (ns) | Median (ms) | Bytes, **each of five outputs** | Review target / outcome |
| --- | --- | ---: | ---: | --- |
| (a) Worst-case `fullResync` | 115581041, 113112334, 112127125, 112933125, 111043834 | **112.933125** | **5,536,757** | No numeric target specified |
| (b) Shell `fullResync` | 15176541, 15728083, 15431750, 15291916, 16023125 | **15.431750** | **133,666** | ≤ 50 ms: **met** |
| (c) Shell `update` | 13259042, 13054000, 13461792, 13087750, 13499833 | **13.259042** | **10,158** | ≤ 5 ms: **missed**, 2.6518084× target |

An earlier exploratory release run also passed (1 test / 1 suite, 3.341 s): medians (a) 117.275166 ms, (b) 23.245709 ms, (c) 18.090042 ms, with the same respective byte counts. Its workload branch was inside the timer; the final test moves that selection outside the timer. It is retained for transparency, not pooled into the final five samples. Both runs miss (c). No debug timing is substituted for release evidence.

## Interpretation and Needs a decision

**R7 performance candidate — not an acknowledged exception:** (c)'s **13.259042 ms** median misses the 5 ms review target by **8.259042 ms**. Even a 10,158-byte incremental frame incurs nontrivial encoding work. Code inspection shows `update` takes full snapshots and fingerprints retained history; this is a profiling lead, **not measured attribution**. (a)'s 112.933125 ms full resync is also relevant to input/output delay and repeated drag-resizes. Neither figure is a worst-case scheduling bound.

**Proposal for the design/Host owner:** authorize a separate focused profiling/optimization task for snapshot/history-fingerprint work on the existing serial queue, preserve convergence/no-client-reply/retention coverage, and rerun these exact release workloads against the same thresholds. If the owner instead accepts current latency for V0.x, record its input/output responsiveness impact and explicit risk acknowledgment. No queue restructuring, caching change, cap change or optimization is authorized or implemented by R7. Revisit on legitimate lag, resize stalls, truncation incidents or Phase 3 process ownership work.

The current two-second final output drain mitigates, but cannot eliminate, spec §5 risk (d): encoding on the same queue or an inherited PTY can still truncate in-flight final output. This benchmark measures encoding only, not end-to-end PTY latency, parser/setup cost, UI drawing/IME, peak memory, per-allocation admission, a whole Host, or the probability of drain truncation. A measurement above target is not a new Swift Testing known issue or proof of a human acceptance failure.

## Validation and review

| Fresh check | Actual result |
| --- | --- |
| Final `swift test -c release --filter EncodeCostTests` | Exit 0; **1 test / 1 suite**, zero issues; final samples above |
| Full `swift build` | Exit 0; 6.86 s |
| Full `swift test` | Exit 0; **164 tests / 19 suites**, **zero known issues / zero failures**, 125.815 s; debug benchmark lines explicitly labeled `debug-not-for-review` |
| Exact plan Task 8 Step 4 Linux command below | Exit 0; 59.60 s build; tests/products compiled and linked; **zero Linux runtime tests** |
| Author self-review / `git diff --check` | Test-only timing/fixture/retention/sanity boundaries and unchanged production call paths inspected; no findings. No independent review claimed. |

```sh
docker run --rm -v "$PWD":/src:ro swift:6.2 sh -c 'mkdir /work && tar -C /src --exclude=./.build --exclude=./.swiftpm -cf - . | tar -C /work -xf - && cd /work && swift build --build-tests -j 2'
```

The concurrent full-suite canonical budget delta was **62,226,600 bytes** (before 11,240,024 / after 73,466,624), not isolated attribution and not a replacement for historical isolated Task 11 evidence. No isolated budget rerun is claimed. The benchmark retains multiple presentation outputs deliberately and is not a memory-budget test.

Full local logs and the execution report are retained in the existing ignored task workspace: `round2-R7-release-measure.log` (exploratory), `round2-R7-release-final.log`, `round2-R7-build.log`, `round2-R7-test.log`, `round2-R7-linux-build.log`, `round2-R7-report.md`, and `round2-progress.md`. The portable reproduction is the committed test and this sanitized report; no machine-specific paths, credentials or transcripts are committed.

## Decisions taken under standing authority

- Keep a focused, test-only repeatable benchmark with a literal copy of the Task 11 worst-case fixture instead of refactoring the budget test or production code. Risk: future fixture drift; revisit if Task 11 changes and compare both fixtures. The synthetic shell workload defines what “typical” means for reproduction, not a universal workload claim.
- Keep review thresholds informational and explicitly escalate (c), rather than turning measurement into a flaky timing gate or silently optimizing. Risk: current serial-queue latency remains until owner action. No risk acknowledgment or human acceptance is supplied here.

---

## Round 3 — S3 profile-guided incremental optimization

**Authority:** Task 10c S3 / handoff §13 E2, subsequently approved for implementation. The round-2 measurements and decision record above are preserved verbatim. **Source baseline:** `3e62d47b0b155ca8b1a004c550718017a299ac52`, clean `feat/ui-shell`. Same machine, OS, Swift compiler and pinned SwiftTerm revision as R7. This section accompanies the single S3 commit; it is not S4 or human acceptance.

### Benchmark and correctness boundary

Reproduce with `swift test -c release --filter EncodeCostTests`, with no other builds/tests competing. Workloads (a), (b), (c), their sanity checks, output retention, and timing boundaries are unchanged. New **(d)** starts with a fresh (b) screen (160 × 48, 2,000 history rows), replaces the final live row with the colored `dev@fixture $ ` prompt using CR + EL2 (no scrolling), primes a fresh encoder outside the timer, then feeds one ASCII `x`. Sanity checks require unchanged live top, exactly 2,048 rows and final text `dev@fixture $ x`. Time exactly one `update(from:)`.

Every workload still uses **five independent canonical screens and encoder states**, retains all five outputs and priming frames until completion, and consumes each output with the unchanged full convergence/no-client-replies oracle. (c)/(d) must not contain ED3. Every output is nonempty and each workload's five byte counts must agree. Thresholds remain review criteria, not flaky test assertions. Full resync priming and sanity snapshots do not prime the new generation cache outside the encoder: all history stamp capture/validation remains inside `fullResync`/`update`.

### Profile before changing production

Temporary `DispatchTime.now().uptimeNanoseconds` stage clocks were inserted **inside `update`**, first on baseline production, then on the optimized implementation. Both runs used the release benchmark above, five fresh states per workload, and retained/replayed every output. Printing was after the final stage timestamp; it adds overhead to the outer encode clock, so instrumented outer measurements are **not** the final performance result. No profiling code remains in production. The complete ten stage records per run and reproduction boundaries are retained in the ignored task workspace (`round3-S3-profile-before.log`, `round3-S3-profile-after.log`, `round3-S3-profile-boundaries.md`).

Before, stage boundaries were: entry → render snapshot → full history content snapshot → all history fingerprints → history validation/live-row extraction → writer/cache replacement/finish. These are measured attributions, not a code-inspection guess:

| Baseline stage | (c) median of 5 (ms) | (d) median of 5 (ms) |
| --- | ---: | ---: |
| Render snapshot | 0.085959 | 0.011333 |
| Full content snapshot | 5.999083 | 5.897583 |
| History fingerprints | 7.326208 | 7.128416 |
| History validation / live rows | 0.029833 | 0.025750 |
| Writer / caches / finish | 0.625584 | 0.433833 |
| Measured inner total (median separately) | 14.003541 | 13.615875 |

Stage medians are independent and need not sum to the median total. Copying and hashing 2,000 unchanged history rows dominated both workloads. Render acquisition was not the material hotspot, so this change does **not** add dirty-range ownership, clear global render damage, or introduce a second render cache.

### Small bounded change

Only `PresentationEncoder.swift` and `CanonicalScreen.swift` change production behavior:

- Replace collision-prone per-cell history fingerprints with bounded per-attachment stamps: absolute row, retained public `BufferLine` identity, and captured public `generation`. Retention prevents allocator address reuse; captured generation detects mutation/recycling of the same object. No private SwiftTerm identity, epoch, packed-cell or buffer-storage API is accessed.
- Use public `viewportState().maximumTopRow` plus `buffer.totalLinesTrimmed` to find the live top without copying cells. Under the existing serial-executor invariant, this agrees with the public content snapshot's absolute live top. Read line identities/generations under the terminal lock via public `getScrollInvariantLine(row:)`.
- Validate every previously delivered history row still retained by the canonical buffer. Ignore only rows already trimmed out of canonical retention. Regression, excessive advancement, changed identity/generation, resize and explicit invalidation still cause full resync. An identical-content ED3/clear/refill now also conservatively resyncs.
- On normal updates, request only the newly crossed history plus the live grid using public `contentSnapshot(.history(maximumScrollbackRows: delta))`; (c) copies 148 rows instead of 2,048, (d) only 48. Capture replacement history stamps after scrolling; reuse existing stamps without reallocating them on a non-scrolling key echo.
- Keep the existing VT writer, buffer transition handling, cells/styles, input/cursor/palette handling, no-query/no-reply rules and synchronized-output guard. Each attachment owns its delivered history and visible caches; no attachment clears another's damage state.

There is **no new work in `feed`, parser, resize, callbacks, or a different queue**. No protocol, presentation alphabet, limits, dependency, Host/Client or UI changes. The canonical SwiftTerm remains the only parser; no raw forwarding or input whitelist. The final implementation still takes the existing full render snapshot and copies the live grid; the measured targets did not justify more cache machinery.

After, stage boundaries separate history validation, bounded content/live rows, writing, and cache/finish work:

| Optimized stage | (c) median of 5 (ms) | (d) median of 5 (ms) |
| --- | ---: | ---: |
| Render snapshot | 0.084375 | 0.011709 |
| Live-top / history identity-generation validation | 0.086500 | 0.089250 |
| Bounded content snapshot / live rows | 0.408709 | 0.136584 |
| Writer | 0.191916 | 0.034167 |
| Cache replacement / history stamp capture / finish | 0.114958 | 0.012833 |
| Measured inner total (median separately) | 0.885042 | 0.284750 |

### Actual uninstrumented before / final after

All samples below are in iteration order; each row is one isolated five-state run, not selected samples pooled across runs. The final after run is the last uninstrumented release run after removing stage clocks, not the fastest exploratory run.

| Workload | Before: five durations (ns) | Before median (ms) |
| --- | --- | ---: |
| (a) | 114960167, 114701000, 117787667, 116013666, 113455167 | 114.960167 |
| (b) | 16158625, 16111750, 16107625, 16296125, 16398792 | 16.158625 |
| (c) | 13469916, 13576542, 13615583, 13551292, 14010042 | 13.576542 |
| (d) | 14154583, 14146917, 14036167, 14070500, 14137667 | 14.137667 |

| Workload | Final after: five durations (ns) | After median (ms) | Bytes, each output before and after | Target / result |
| --- | --- | ---: | ---: | --- |
| (a) | 66624625, 62803875, 64333584, 63220500, 62440667 | **63.220500** | 5,536,757 | Not slower than round-2 112.933125 ms: **met** |
| (b) | 9216750, 8524333, 9367875, 8994125, 9499167 | **9.216750** | 133,666 | Not slower than round-2 15.431750 ms: **met** |
| (c) | 1038250, 966459, 928459, 937750, 918041 | **0.937750** | 10,158 | ≤ 5 ms: **met** |
| (d) | 293625, 281833, 283084, 293458, 293500 | **0.293458** | 62 | ≤ 0.5 ms: **met** |

Noise is visible: the first uninstrumented optimized run had medians 63.415667 / 8.595709 / 0.882292 / 0.280333 ms; both instrumented runs also varied (all samples retained in logs). The new before (a)/(b) is slightly slower than historical round 2, while final optimized (b)/(c)/(d) is slower than the first optimized run. No outliers or warmups were discarded. Final speedups against the fresh before medians are about 1.82× / 1.75× / 14.48× / 48.18×, not a scheduling or worst-case guarantee.

### Tests and validation

TDD: `identicalClearAndRefillInvalidatesHistoryIdentity` first failed against baseline production because the update was `[]` rather than an ED3 resync (identical cells hid reset from the old hashes), then passed with row identity/generation stamps. Added a second focused regression for independently paced attachments across byte-split UTF-8/control sequences, title/modes, synchronized output, alternate-screen round trip, scrolling, actual resize, RIS and explicit invalidation; that characterization already passed baseline and is not claimed as RED. No existing test body or convergence oracle was weakened or changed.

| Fresh check | Actual result |
| --- | --- |
| Before release benchmark | 1 test / 1 suite PASS, 3.355 s; raw before samples above |
| Instrumented before / after | Each 1 test / 1 suite PASS; full stage logs retained |
| Focused new tests, initial GREEN | 2/2 PASS, 0.443 s (later actual-resize coverage included in full suite) |
| Existing screen/encoder/Host lifecycle and integration tests plus regressions | 82 tests / 4 suites PASS, 90.040 s |
| Final release benchmark | 1 test / 1 suite PASS, 2.946 s; raw final after samples above |
| Full `swift build` | PASS, 0.60 s |
| `swift build --product MuxHavenMac` / `--product muxhaven-hook` | Both PASS, 0.11 s each (cached) |
| Full `swift test` | **227 tests / 25 suites PASS**, zero known issues / failures, 96.152 s |
| Isolated `swift test --filter 'BudgetTests/worstCaseFootprintWithinBudget'` | 1 test / 1 suite PASS, 1.832 s parent; fresh child delta **21,889,048 bytes**, limit 67,108,864 |
| Exact plan Task 8 Step 4 Docker command (above) | PASS, 70.16 s; tests and both products compiled/linked in `/work`, **zero Linux runtime tests** |
| Author self-review / `git diff --check` | PASS; no independent review claimed, no subagents used |

The unchanged stalled-consumer test retained one frame / one snapshot / 6,750,436 bytes. Full-suite debug encode measurements remain explicitly labeled `debug-not-for-review`. The existing ingress saturation flake recorded in S1/S2 **did not recur** in this S3 run (the unchanged test passed in 0.376 s); that does not resolve or waive its historical failures.

### Decisions taken under standing authority / risks / revisit

1. Use the pinned **public generation contract**, rather than a second parser, private internals, new dirty-range ownership, or full history rehashing. Retained identity avoids address reuse; generation detects in-place recycling. **Risk:** future upstream mutation-generation defects or changed semantics. **Revisit:** SwiftTerm pin changes, reset/resize/recycle anomalies, or convergence regressions. The inspected pinned `displayBuffer` aliases the active buffer, so viewport/content metadata and public active-buffer line lookup agree.
2. Retain at most **2,000 history line references per encoder**, plus existing visible/primary/render caches. No history cell-array cache was added. **Risk:** replaced/cleared historical lines can stay alive until that encoder next resyncs/updates or is released; several independently lagging attachments can retain different old generations. The canonical-only isolated budget does **not** quantify this attachment memory or peak full-resync allocation. **Revisit:** attachment memory pressure or a separately scoped attached-encoder memory budget; no whole-Host memory guarantee is inferred.
3. Stop after meeting targets without adding dirty snapshots or queue restructuring. **Risk:** full (a) still occupies the same serial queue for about 63 ms in this fixture; multiple attachments, parsing, the 16 ms scheduling interval, output drain, resize, transport and UI can still dominate actual responsiveness. **Revisit:** real input/output stalls, repeated drag-resize delays, or final-output truncation. No human latency/IME/drain acceptance is claimed.

**Parser/feed and end-to-end caveat:** no history work was moved to untimed `feed` or setup; feed/resize implementations are unchanged. Parser throughput was not separately timed, so no parser-speedup or exact end-to-end number is claimed. Strong line retention changes lifetime, not parser instructions, and may still affect allocator pressure in real workloads. This benchmark measures encoding only; the two-second drain is not a proof against truncation.

### Needs a decision

No S3 target remains blocked and no unsafe capability workaround was needed. Separately scope the recurrent **S1/S2 ingress saturation flake** if pursued; it remains outside S3 and is not waived by this passing run. Human G1-R acceptance and whole-round independent review remain pending, with S4 **not started** here. Full logs, source-boundary notes, commit SHA, self-review and the S3 ledger remain in `round3-S3-report.md` / `round3-progress.md` in the retained ignored task workspace.
