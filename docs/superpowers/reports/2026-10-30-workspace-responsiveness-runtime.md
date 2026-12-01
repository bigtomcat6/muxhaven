# Matched responsiveness runtime evidence

Date: 2026-10-30 (Australia/Sydney).

**P3 evaluated: retain 120. P4 automated/native-fixture matrix complete; visible-frame and physical acceptance OPEN.** All 180 corrected-cohort windows and three foreground returns completed with joined cleanup. Both lower cadences reduce measured App + Host CPU, but every matched condition exceeds the permitted 10% input-echo p95 regression. No production cadence or application behavior changes in this phase; no resolved foreground-stall claim.

Authority: [plan P3/P4](../plans/2026-10-27-workspace-02-responsiveness.md#task-p3-choose-presentation-changes-from-evidence), [design §§2,4,8](../specs/2026-10-27-workspace-improvements-design.md#4-phase-2-measured-responsiveness). The [earlier P1/P2 evidence](2026-10-27-workspace-02-responsiveness-acceptance.md) retains its original failures and attribution limits.

## Matched source and scope

- Benchmark source commit: `38ac42abd46f7e573d415c34d8dd96aa199fd319`; phase base: `82b0458c05715782f16a9301dbae43b0ef40a8b7`. Production Apps/Packages, package manifest and dependencies are unchanged from the phase base. Branch: `feat/workspace-performance-acceptance`.
- Frozen manifest SHA-256: `194dd87d5090be691209c7ae78cbdc1d4f09ca239b55b0b468754dce4f9620f0`. Revalidated all 157 production/driver source hashes, generated App/Host source hashes, shared object hashes and four native executable hashes after collection, before the post-collection review fixes below. Frozen driver bytes remain preserved separately; reviewed Python collector changes do not rewrite acquisition provenance. SwiftTerm remains clean at `37cc25eeb8f3a06a86b2f13179d3c570d61cf478`.
- Optimized Swift 6 arm64/macOS 26 fixture. All Host variants share build flags and Core/Ingress/SwiftTerm objects; only the Host cadence constant differs. One GUI executable serves all variants, with 50 byte-identical production GUI bodies. Benchmark-only entrypoints, cumulative counters, private endpoint/preferences, fallback font/profile and bounded synthetic input audit are recorded in the manifest. Executing identities record the frozen source revision and `sourceDirty: true` for these generated prototypes; this is not a stock packaged-app build claim.
- Owned native AppKit/SwiftUI window and separate real Host, actual synthetic PTYs and production presentation/attachment/input paths. No provider, user transcript, installed App/Host replacement, launchd/configuration edit or permission/trust decision. Source and binaries were not rebuilt during collection; Luna resumed only collection, without analysis or code changes.
- macOS 26.7.1, arm64, 16 GiB; synthetic child `/usr/bin/python3` 3.9.6. Display 1512×982 points, scale 2, nominal 120 Hz; fallback monospaced system font 11 pt, CoreText renderer (`metalRenderer=false`, `renderLoop=false`), Reduce Motion off. AC at every recorded power check, low power false, sampled thermal state nominal (0). One-minute load ranged 2.15–25.34: this shared-machine run does not establish causality or a production-wide speedup. Adjacent rotated cadences and five repeats reduce, but do not remove, load confounding.

## Acquisition and measurement

The complete cross product is 120/60/30 × 1/8/32 PTYs × 80×24/160×50 × visible/ordered-out × five repetitions: **180 windows, 36 cells, five per cell**. Every window warms 30 seconds, measures 60 seconds, has 120 child-confirmed echoes (21,600 total), then freshly detaches/reattaches and observes 2,000 scrollback rows. One busy child targets 1,000 styled rows/second; other PTYs are idle. This is the configured output target; delivered row throughput was not separately measured. Matrix measurements total 10,800 seconds, plus 5,400 seconds warmup, setup/cleanup and a separate baseline/foreground sequence. Formal windows began 2026-10-30 03:47:56–08:41:13 Sydney time (2026-10-29 16:47:56–21:41:13 UTC).

CPU is cumulative App/Host user + system time divided by each process's monotonic window, summed as percent of one logical core. It excludes producer Python, WindowServer and collector costs. Host samples lead App start by 5.9–21.4 ms and lag App end by 0.6–70.3 ms; actual App windows span 60.002–60.043 s and Host windows 60.014–60.104 s. The exported trials retain this skew.

The input metric starts at synthetic terminal-delegate dispatch and ends when the copied client emulator rows contain the unique child-confirmed echo, polled every 2 ms. It includes the production Coordinator → connection → RPC → PTY → child → Host presentation → client feed path, with workload/instrumentation overhead. It does not exercise physical key dispatch or prove a coherent displayed frame. Cell p50/p95 pool 600 observations using nearest rank; per-window p95 ranges and every numeric sample remain exported. No confidence intervals or population-tail certainty are claimed from five windows.

Visible multi-session switches measure busy → idle replacement-view identity adoption and the idle marker (600 samples total). Return to busy is untimed but contributes CPU. Hidden-window view replacement is deferred by SwiftUI; hidden and single-session switch timing is N/A. The visible switch cell p95 range is 105.5–140.1 ms, while seven individual windows exceed 150 ms (maximum 200.8 ms); these are retained feed/adoption proxies, not coherent-frame passes.

Sampled footprint is the sum of each process's sampled maximum, not a simultaneous or whole-system peak: 58.8–333.4 MiB across individual windows. Owned process counts are exactly PTYs + 2 (3/10/34). Actual HEAD-read counts are 0 hidden and 29–30 visible in every measured window, independently of PTY count; this observes current deduplication/pause behavior, without a pre-P2 CPU comparison. Encode/resync ranges are in the full matrix. Switching deliberately causes resyncs; counters are not encode durations or a standalone performance diagnosis.

## P3 comparison and decision

The gate requires ≥15% lower median combined CPU, ≤10% input p95 regression and all absolute/attributed visible budgets. CPU savings below compare each candidate's five-window median with its matched 120 median. Echo regression compares pooled cell p95s. No conditions, outliers or repeats were discarded.

| Cadence | CPU saving vs 120 across 12 conditions | Echo p95 regression vs 120 | Cell echo p95 range | CPU gate | Relative echo gate |
| --- | --- | --- | --- | --- | --- |
| 120 | Baseline | Baseline | 15.4–18.6 ms | N/A | N/A |
| 60 | 21.2%–38.7% | +45.7%–76.2% | 25.5–29.9 ms | 12/12 pass | 0/12 pass |
| 30 | 38.8%–58.5% | +142.3%–191.8% | 39.8–50.5 ms | 12/12 pass | 0/12 pass |

**Retain production 120 (`8_333_334` ns).** This is now a completed comparison outcome. Both candidates fail the relative echo gate in every condition; 30 also exceeds the absolute 50 ms feed proxy in the 1-PTY/160×50/visible pooled cell. Independently, attributable visible input/render, coherent switch and coherent foreground measurements are missing, and lower-cadence foreground trials were not acquired. No candidate qualifies and no product tuning or new persisted setting is justified. The existing first-output, late-wake, MAIN/ALT, overflow/scrollback and final-drain code remains unchanged; this run does not substitute for those correctness tests.

Individual-window echo p95 outliers above 50 ms are preserved: trial-75 at 120 (1 PTY/160×50/hidden), 75.69 ms; trials 46, 90 and 137 at 30, 53.40/51.99/52.71 ms. These do not become compliant because pooled cell p95s are lower. Their exact causes are unproven; higher coincident machine load is context, not causal attribution. A successful five-second echo deadline is not a 50 ms acceptance pass.

![CPU and echo proxy matrix](data/2026-10-30-responsiveness/matrix.png)

Full results: [36-cell table](data/2026-10-30-responsiveness/matrix.md), [cell CSV](data/2026-10-30-responsiveness/matrix.csv), [numeric trials/cells/comparisons/provenance JSON](data/2026-10-30-responsiveness/matrix.json), [vector chart](data/2026-10-30-responsiveness/matrix.svg), [24 matched candidate comparisons](data/2026-10-30-responsiveness/comparisons.csv). Exports contain synthetic numeric observations and hashes, without private runtime paths or raw diagnostic text.

## Foreground returns

A separate matched 120/32-PTY/160×50/visible baseline precedes three returns after **300 seconds ordered out each**. Return → new child-confirmed emulator echo is 140.159, 126.788 and 104.654 ms; nearest-rank sample p50 = 126.788 ms, sample p95 = maximum 140.159 ms. All are below the numerical 250 ms proxy target. Three observations are not a reliable population p95, a lower-rate comparison, a coherent-frame observation or proof that the historical foreground stall is fixed.

## Failures, exclusions and cleanup

The primary corrected `runtime-v2` cohort has 180 qualified matrix receipts, no input-acquisition failures or post-measurement exclusions, and one separate successful foreground receipt. Every receipt records joined cleanup; post-collection exact executable inventory found no owned fixture processes. The temporary runner-scoped `caffeinate` was joined. User terminals were not fixtures.

One additional corrected-cohort slot-77 attempt was cancelled at the user's explicit stop request during setup/warmup. It has joined cleanup and is preserved under `results/operator-cancelled/trial-77-user-stop.json`; resumption collected its slot once. It is neither a candidate performance failure nor a completed measurement, and is outside `matrix_attempt_count=180`, which counts qualified/acquisition-failure/post-measurement attempts. Its hash is in [collection provenance](data/2026-10-30-responsiveness/collection-provenance.json).

The **original `runtime` cohort is separate and never pooled**: 60 qualified windows, two input timeouts (original slots 57/60) and one measured-then-teardown exclusion (slot 24), 63 attempts total. Slot 57 originally accepted an extra unscheduled byte; its source and causation remain unproven. Slot 60 failed at 120 while hidden, so the failures cannot be attributed solely to 30 or physical foreground input. Original deadlines/data/manifests/binaries and frozen driver snapshots remain locally preserved. The original GUI 15-second post-measurement join exclusion does not prove a measurement failure or a product teardown fix.

A deterministic test proved the synthetic workload could hold its shared input tag lock while blocking on stdout. The corrected workload snapshots under the lock and writes outside it; the actual-script test observed RED → GREEN. Additional child receipt/application audit, bounded input-origin/error snapshots and a direct 35-second post-measurement owned-GUI join were frozen before restarting the complete matrix. This proves a workload defect was fixed, **not the exact cause of either original native timeout**. Corrected data does not erase those failures or establish a product foreground-stall root cause.

## Verification and reproducibility

Before the corrected freeze, on the unchanged production source at benchmark commit 38ac42a, commands actually ran and their complete logs/exit records remain in the ignored phase workspace:

| Command | Observed result |
| --- | --- |
| `swift test` | 990 tests / 122 suites, pass; one expected isolated native OpenCode fixture skip. |
| `swift build` | Pass. |
| `swift build --product MuxHavenMac` | Pass. |
| `python3 -B -m unittest discover -s scripts/performance/tests -v` | 21 pass before acquisition; rerun after collection: 21 pass. |
| `python3 -B -m unittest discover -s scripts/release/tests -v` | 109 pass, including native source inventory. |
| `bash scripts/app/test-build-app.sh` | Guarded non-installed assembly, resources/signatures/relocation/refusals pass. |
| Optimized native fixture build and three short smokes | Three Host variants + one GUI built; 6/14/14 echoes, exact grids, history 2,000, joined cleanup. |

The Swift/build/package rows are the executed pre-acquisition checks, not new post-collection reruns or remote CI. Post-collection review then corrected Python collector provenance/cleanup behavior. The frozen 38ac42a driver snapshots, production source, native binaries, manifest and raw receipts remain preserved. No measured workload, native code, arithmetic or threshold changed; re-exported numeric JSON is byte-identical. Final post-review checks are recorded below. Historical P1/P2 full-suite failures remain in their report and are not relabelled unrelated or fixed here.

From the selected checkout, after preserving its ignored runtime-v2 evidence:

```sh
python3 -B -m unittest discover -s scripts/performance/tests -v
python3 -B scripts/performance/summarize-runtime.py \
  --runtime .superpowers/sdd/2026-10-27-workspace-02-responsiveness/runtime-v2 \
  --output /private/tmp/muxhaven-performance-summary --plots
```

Matplotlib is optional for `--plots` and was absent from the bundled Python. Export used Python 3.12.10 with Matplotlib 3.11.2 installed only in a temporary directory; no project or global dependency change. Numeric exports need only the standard library. The summary validates complete slots/repeats, frozen receipt build identity, grids/visibility, accepted echo counts and cleanup. Separate post-collection checks also verified source/native hashes, 120 echoes/window, exact N+2 process counts, history rows and actual HEAD counts. Raw evidence remains local/ignored and is not portable through Git; public trial raw hashes allow local receipt verification.

## Remaining acceptance

| Gate | Status / next observation |
| --- | --- |
| P3 decision | Complete: retain 120; neither lower cadence passes measured relative latency. |
| P4 controlled runtime matrix, counters and cleanup | Complete within the owned native fixture and stated proxy boundaries. |
| Attributable input/render ≤50 ms, coherent switch ≤150 ms, coherent foreground ≤250 ms | OPEN: marker/view/content/generation-to-frame attribution is missing. Process-wide frame callbacks cannot establish it. |
| Physical Sogou and Apple Pinyin composition/Enter/cancel | OPEN: physical keyboard and IME observation required. |
| Physical focus, scrolling, resize and attach/detach in the normal app | OPEN: actual interaction required; automated fresh reattach/history is narrower. |
| Standard packaged-app return/foreground-stall reproduction and resolution | OPEN: these generated entrypoints and three proxy returns do not establish it. |
| Audible VoiceOver, real providers and notifications | OPEN in their owning phase reports; no evidence added here. |

No installation, running user Host update, merge, push, PR or release occurred. The selected feature worktree, original untracked handoff and ignored evidence remain intact.

## Review

One fresh `gpt-6-astra/high` read-only whole-phase review covered base `82b0458` through `1017f71`, the approved plan/spec/Review Focus and ledger. It found **0 Critical, 2 Important, 0 Minor**. The reviewer independently reproduced every aggregate field from all 180 receipts plus foreground and checked the frozen source/generated/native hashes.

Both Important findings were accepted and corrected in one executor TDD pass:

1. The exporter consumed `machine-initial.json`, but committed collection only wrote `machine.json`. Fresh collection now creates the initial snapshot exclusively and preserves it across resumption, while the latest invocation updates `machine.json`. A synthetic end-to-end collector → exporter regression observed RED (missing initial snapshot) → GREEN and checks resumed metadata cannot overwrite it. Missing provenance is not fabricated by the exporter.
2. Host launch preceded the protected ownership scope; metadata/event failure could leak it, and stop-file failure skipped cleanup. Non-process prerequisites now precede launch; cleanup ownership begins at launch. Stop/log/receipt I/O errors no longer skip subsequent safe cleanup or replace the acquisition exception. Host/controlled PTY cleanup is attempted even when its GUI cannot join; that receipt remains unjoined. Fault injection into actual collector code observed RED → GREEN for metadata, event, stop file, receipt, GUI join and cleanup log failure, using owned controlled subprocesses. A failed cleanup log explicitly records its error and discards only cleanup stderr while still invoking cleanup.

No re-review was dispatched. The regression/full-suite evidence below verifies the one fix pass; this does not retroactively turn author tests into independent testing or alter the already collected cohort.


## Final post-review checks

On the completed one-pass corrections, fresh commands passed: default `swift test`
**990 tests / 122 suites**, `swift build`, `swift build --product MuxHavenMac`,
performance tooling **23 tests** and release/native-inventory tooling **109 tests**.
The default run includes Mac 212/27, Ingress 31/6, Host 609/67 and Core 138/22;
the nested budget child is not an additional target. The isolated native OpenCode
fixture remains the one expected skip. Negative-path runtime-cleanup diagnostics
are expected tests, not hidden suite failures. No new compiler warnings appeared.

Post-fix export from the preserved cohort is **byte-identical numeric JSON**.
The original frozen driver sources, four native binaries, production source and
raw receipt hashes remain verified. Documentation links, privacy-path scan and
`git diff --check` passed. Packaging assembly above remains the pre-acquisition
check; this Python-only correction did not rerun packaging, native acquisition or
physical/provider acceptance.

## Execution decisions and costs

These preserve every phase ruling, in order, including the reviewer's declined judgments.

| Decision | Reason | Cost / remaining limit |
| --- | --- | --- |
| Reuse the existing checkout and retain ignored evidence | Preserve the established evidence custody | Later integration and local disk use. |
| Use isolated compiled production bodies with owned entrypoints | Protect user Host/configuration and avoid the unavailable AX seam | Narrower than normal packaged-app/operator acceptance. |
| Hidden cases measure current attachment; switch timing applies only while visible | Hidden SwiftUI view adoption is deferred | No hidden switch-latency claim. |
| Run the full 180-window cross product | Avoid extrapolating across PTY/grid/visibility conditions | 270 minutes warmup/measurement plus setup and 15-minute returns. |
| Original cohort used a separate 15→35 s post-measurement join supervisor | Accommodate ordinary RPC30 + exit drain without changing frozen measurement | Original delay unproven; temporary process-wide adapter provenance required. |
| Explicitly replace original slot 57 once while retaining its failed attempt | Incomplete window had no valid full statistic; extra accepted byte had unknown cause | Success-only medians could be optimistic; historical failure retained, old cohort never pooled. |
| Restart the whole matrix after the proven workload-lock fix and audit changes | Changed workload/instrumentation cannot be mixed | Approximately 100 minutes of old measurement excluded from primary statistics; full matrix paid again. |
| New cohort uses direct 35 s GUI join and removes temporary global adapter | Restart permits a cleaner unfrozen collector | Cleanup may wait 35 s; original delay still unproven. |
| Keep completed cohort after post-collection collector fixes | Native workload/binaries/arithmetic/thresholds unchanged; frozen snapshots retained and numeric re-export identical | Reproduction uses the corrected collector, distinct from original acquisition bytes. |
| Physical keyboard/IMEs/focus/scroll/resize/normal-app attach-detach remain OPEN | Synthetic observation cannot substitute | Manual acceptance remains. |
| Coherent frame budgets remain OPEN | Emulator polling has no frame/content/generation attribution | No visible-budget qualification. |
| Historical foreground/input/teardown causes remain UNPROVEN | No causal reversal for those occurrences | Historical symptoms unresolved. |
| No production-wide CPU/throughput/tail claim | Shared load, instrumentation and five repeats bound inference | Narrow fixture applicability. |
| No extra lower-cadence foreground acquisition | Both candidates already fail relative echo gate | No lower-cadence foreground qualification. |
| No fresh native qualification of unchanged P1/P2 and terminal invariants | Retain source/tests and run final default suite | Neither lower-cadence correctness nor unchanged native behavior newly qualified. |
| Providers/notifications/audible VoiceOver remain OPEN | Outside synthetic phase | Their acceptance remains pending. |
| No installed-app/distribution/CI/release action | Outside delivery authorization | No distribution acceptance. |
| Reviewer does not rerun full builds/suites/acquisition | Read-only review inspects arithmetic/source; executor runs final checks | Final suite is executor evidence, not an independent rerun. |

Deferred minors: **none**. The feature branch/worktree and ignored evidence remain preserved for the user's later integration decision.
