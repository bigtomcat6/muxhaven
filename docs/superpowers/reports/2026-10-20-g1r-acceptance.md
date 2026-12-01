# G1-R acceptance — run 1 and automated evidence

- **Date:** original preparation/run 1: 2026-10-20; U6, round-5 V4 and round-6 W3 documentation reconciliation: 2026-10-21.
- **Current state:** human run 1 exists; not accepted. Its original results and recorded user risk acknowledgment are preserved verbatim below. Earlier preparation-only claims of all cases UNRUN, absent captures or absent acknowledgment are historical, not current facts; run 1 takes precedence. Risk acknowledgment does not pass failed or blocked mandatory cases.
- **Gate:** **PASS WITH ACCEPTED RISK** (decided by the user on 2026-10-21). Run 1 (the user, `7d76628`) and run 2 (reruns by an automated agent at the user's request, `9a57d22`) together give every human case a PASS; risks R-a to R-e are acknowledged. See § G1-R outcome at the end. The sections below record the preparation, the automated evidence and both runs.
- **Evidence revisions:** historical sections below remain as recorded at their revisions, including failed runs and then-blocked U1/U2. Round 5: design-owner UI `7db8883`; V1 PTY ending `834bfc9`; V2 Host appearance `139e801`; V3 user capture mechanism `105c2ef`; V4 reconciliation `17daac0`; final bounded fix `51d9cff`. Round 6: design-owner client `583a973`, W1 `22576dc`, W2 plus final-presentation review correction `e17ed40`, W3 `ae8c148`. Independent final automated validation passes at exact `ae8c1484b7146114deea6d0fcab3a96bc1a27f1d`; whole-round review of `51d9cff..ae8c148` passes W1/W2 and W3 provenance, not the protected-UI queued-callback case. The [subsequent appendix](#round-6--subsequent-final-evidence-and-review-blocker) supersedes current-status interpretations of earlier appendices, including W3's pending-final-gate and broad P2-resolution statements, without rewriting them or the original human record. Phase 2 status/attention UI remains unimplemented.
- **Authority:** [approved phased-delivery spec](../specs/2026-10-19-phased-delivery-design.md) §§4–7, 9, 11 (revised Appearance/Ending decisions); [plan](../plans/2026-10-19-phase-0-1-terminal-core-and-status.md) Tasks 10c/10d/10e/10f/13 and Task 12 Step 9; [handoff](../handoffs/2026-10-20-executor-handoff.md) §§3a, 6–9, 13, 16–21; [UI spec](../specs/2026-10-20-ui-information-architecture-design.md). W3 records approved decisions and attributed evidence, not a new design, API approval, live check or human signoff.

## Environment

Historical command outputs from the original preparation run (no user paths; not rerun by S4):

```text
$ swift --version
swift-driver version: 1.127.15 Apple Swift version 6.2.4 (swiftlang-6.2.4.1.4 clang-1700.6.4.2)
Target: arm64-apple-macosx26.0
$ sw_vers
ProductName:            macOS
ProductVersion:         26.4.1
BuildVersion:           25E253
$ uname -m
arm64
$ xcodebuild -version
Xcode 26.3
Build version 17C529
```

These identify the build machine, not a completed human acceptance environment. Fill the following when the person actually runs acceptance:

| Human-run field | Value |
| --- | --- |
| Observer and date/time | PENDING — not supplied |
| Tested revision and real/demo mode | PENDING — must use real Host for acceptance |
| macOS version/build and hardware/display | PENDING — confirm at human run |
| Terminal font, size and relevant display settings | PENDING — not observed; do not infer defaults |
| Keyboard layout and input source / Chinese IME | PENDING — not observed |
| Shell version and normal configuration, Oh My Zsh if used | PENDING — not inspected or changed |
| vim and top/htop versions | PENDING — not run manually |
| OpenCode / Claude Code / Codex versions and consent | PENDING — none run here; handoff §12 grants scoped Task 2 capture consent, not completed human acceptance |
| English / Simplified Chinese language setting | PENDING — no system settings changed by agent |

## Historical automated evidence (not human acceptance; superseded where noted)

The following first-run observations retain their original counts and limitations. Their three known issues and unresolved focus/Shift/launch/grid/drain decisions are **historical**, superseded by the approved round-2 decisions and implemented/tested evidence below. They are not the current suite state.

Historical task reports and full logs are retained locally under `.superpowers/sdd/2026-10-19-phase-0-1-terminal-core-and-status/` (ignored scratch evidence, not portable committed artifacts). The seeds below are attributed observations, not new executions:

| Source | Recorded result and limitation |
| --- | --- |
| Task 4, `627555a`, `task-4-report.md`, `task-4-test.log` | Baseline full `swift test`: exit 0, **149 tests / 17 suites WITH 3 known issues**; not 149 issue-free tests. Full `swift build` and hook product build exit 0. Core tracker and private ingress/hook implemented; no provider adapter or status UI wiring. |
| Task 9 review fixes, `d45224e`, `task-9-report.md` | Convergence coverage includes scrolling, ALT first attach/return, Unicode margins, colors, resize, clear/refill and dropped buffer switches. Focus and Shift fidelity remain known issues; no blanket convergence pass. |
| Task 10 review fixes, `28fe9d4`, `task-10-report.md` | Late-callback, reply-backlog and quiet synchronized-output regressions fixed. Real-PTY synthetic tests are not normal-shell, real-harness or visible UI acceptance. Runtime-exec no-record guarantee remains a known issue. |
| Task 10 startup, `task-10-startup.log` | Default and demo app processes stayed alive for six seconds and were reaped through owned process handles. No visual observation, shell launch through UI or manual smoke pass. |
| Task 11, `374f7f3`, `task-11-report.md`, `task-11-final-isolated.log` | Isolated `swift test --filter BudgetTests`: 1 test / 1 suite, exit 0; before **4,637,224**, after **26,477,120**, `budget-measurement: 21839896` bytes. Below 67,108,864 by 45,268,968 bytes. |
| Task 4 latest Linux check, `task-4-linux-build.log` | Exact Task 8 Step 4 read-only source-copy Docker `swift build --build-tests -j 2` exited 0, compiled/linked tests and hook (53.48 s). **Compile/link only; zero Linux runtime tests.** Not a Linux budget or macOS behavior check. |

Budget fixture: 512 × 256 screen plus 2,000 history lines, 2,256 populated lines cycling styled truecolor ASCII, wide `界` and combining `e\u{0301}`, followed by a near-4-MiB OSC 52 sequence. No Sixel workload. The isolated delta is not a peak/transient, per-allocation, whole-Host or full-session/encoder bound. Concurrent full-suite footprint values are not substituted for this isolated attribution.

### Historical preparation checks

| Command | Result | Local log |
| --- | --- | --- |
| `swift build` | Exit 0; build complete (0.30 s) | `task-13-build.log` |
| `swift test` | Exit 0; **149 tests / 17 suites WITH the same 3 known issues**, 18.355 s; no new unexpected failure | `task-13-test.log` |
| Linux check | Not required/not rerun: no Host or manifest change | Historical evidence above only |

Both fresh outputs were read in full. Swift Testing 1501 reports the 149 tests; the preceding XCTest wrapper's zero tests is not the suite count. Fresh concurrent full-suite output printed `budget-footprint: before=31621768 after=53379840` and `budget-measurement: 21758072`; this is recorded honestly, but is **not** an isolated attribution or a replacement for Task 11's isolated **21,839,896-byte** evidence. No isolated budget rerun is claimed for this documentation task.

### Independent final validation — pre-fix, `db8e202`

The later read-only validator's `final-validation-report.md` and `final-validation-*.log` supersede the preparation checks for **that revision**, not for the subsequent fix. All six commands exited 0: isolated `swift test --filter BudgetTests`, full `swift build`, full `swift test`, Mac and hook product builds, and the exact Task 8 Step 4 Docker source-copy check. Full macOS runtime: **149 tests / 17 suites WITH 3 known issues, 0 unexpected failures**, 18.331 s. Linux compiled/linked tests and hook (54.93 s); **zero Linux runtime tests**.

Fresh independent isolated budget: before **4,997,672**, after **26,804,776**, delta **21,807,104 bytes**, below 67,108,864 by **45,301,760 bytes**. This is distinct from historical Task 11's 21,839,896. Concurrent full-suite delta **56,787,088** is not isolated attribution. This canonical/parser fixture does not bound pending presentation snapshots, encoder memory, peak/transient allocations or the whole Host.

### Historical bounded final fix — author-run evidence, not independent acceptance

Problem: newest-64 bounds event count, not bytes. A stalled consumer with populated styled history retained separately generated full resyncs after successive changes. Choice under handoff §3a and the user's explicit lower-cap authority: **newest-one per attachment**. No signature or VT alphabet change, no new helper/hook, no blocking consumer wait, and no reuse of stale snapshots. The existing dropped-incremental invalidation/coalesced recovery and non-retrying full-resync branch remain unchanged.

- **RED before production edit:** `styledHistoryStalledConsumerRetainsOnlyLatestPresentation`, 1 test / 1 suite, exit 1 with 3 assertion failures. At 512 × 256 with 2,000 populated history rows, 64 truecolor style runs per row and 70 successive updates while consumption was stalled: **64 retained frames, 7 full snapshots, 47,422,592 presentation bytes**. This exercises real Host State callbacks/encoder/AsyncStream, not a synthetic 1-MiB queue or an RSS proxy.
- **GREEN:** same regression, exit 0: **1 frame / 1 full snapshot / 6,750,431 retained presentation bytes**; fixture byte ceiling **16,777,216** and lower-size sanity check >4 MiB. The latest frame alone matches cells/styles, cursor, modes and all 2,000 history rows, contains the literal latest update, emits no client bytes and stays quiet for 150 ms. This is a fixture-specific byte bound and general one-pending-element policy, **not a universal 16-MiB snapshot limit**.
- **Healthy consumer:** the added real-PTY ordered-incremental test passes. Existing lag/no-loop test now expects one queued frame. Existing event/detach fixtures consume transitions as produced (with producer gates/delayed exit), retaining their title/bell/attention/process assertions instead of assuming lossless delivery to a stalled consumer.
- **Risk/revisit:** slow consumers now lose intermediate presentation and out-of-band events sooner; title/process truth remains in the catalogue, but bells/notifications have no replay guarantee. Successive real changes can require more full re-encodes and CPU, although quiet stalls do not self-loop. One snapshot, encoder caches, producer-local replacement allocations and consumer-owned frames can still be large; neither hard peak memory nor hard PTY scheduling latency is established. Revisit on measured legitimate lag/event loss, encode cost or oversized snapshots, with an owner-approved byte-accounted transport/event policy rather than silently raising the cap. This is a conservative implementation choice, not a newly acknowledged G1-R exception.

All logs below are retained in the existing ignored task workspace. No new `withKnownIssue` or change to the three existing known-issue scopes.

| Fresh final-fix command | Actual result | Local log |
| --- | --- | --- |
| `swift test --filter styledHistoryStalledConsumerRetainsOnlyLatestPresentation` | Exit 0; 1 test / 1 suite, no issues, 94.859 s (RED log separately retained) | `final-fix-styled-green.log`, `final-fix-styled-red.log` |
| Four-case event/detach/lag/ordered-incremental filter | Exit 0; 4 tests / 1 suite, no issues, 3.582 s | `final-fix-cap-compatibility-green.log` |
| `swift build` | Exit 0; 0.31 s | `final-fix-build.log` |
| `swift test` | Exit 0; **151 tests / 17 suites WITH the unchanged 3 known issues**, **0 unexpected failures**, 113.316 s; styled regression again retained 1 / 1 / 6,750,431 bytes | `final-fix-test.log` |
| `swift build --product MuxHavenMac` | Exit 0; 0.30 s; app not launched | `final-fix-mac-build.log` |
| `swift build --product muxhaven-hook` | Exit 0; 0.09 s | `final-fix-hook-build.log` |
| `swift test --filter BudgetTests` in isolation | Exit 0; 1 test / 1 suite; before **4,932,136**, after **26,673,704**, delta **21,741,568 bytes**, 1.690 s | `final-fix-budget-isolated.log` |
| Exact Task 8 Step 4 Docker source-copy check | Exit 0; tests and hook compiled/linked, 55.75 s; **zero Linux runtime tests** | `final-fix-linux-build.log` |

The compatibility investigation before fixture adaptation had 3 failing tests / 6 issues: two old stalled-consumer event assumptions and the old 64-frame drain timeout (`final-fix-cap-compatibility.log`); none was waived or hidden as a known issue. Final source/test outputs above were inspected. Final full-suite concurrent budget delta **38,584,440** (before 13,107,800 / after 51,692,240) is recorded separately from the isolated result. These author-run checks do not turn the earlier independent validation into a post-fix independent review.

Exact Docker command, unchanged from the approved plan (read-only checkout, all Linux build writes in the container copy):

```sh
docker run --rm -v "$PWD":/src:ro swift:6.2 sh -c 'mkdir /work && tar -C /src --exclude=./.build --exclude=./.swiftpm -cf - . | tar -C /work -xf - && cd /work && swift build --build-tests -j 2'
```

**At that historical preparation milestone acceptance remained BLOCKED / not signed off.** No UI, real harness, global configuration, dependency, protocol, approved spec or probe edit in that fix; all human cases remained UNRUN.

## Historical round-2 evidence — supersedes first-run known-issue candidates

Authority: handoff §11 decisions D1–D6/D8–D10, phased-delivery §§4–5 and UI §§7–8. R1–R6 reports/logs are in the existing ignored task workspace; these are attributed author-run observations, not new R8 runtime executions:

| Revision / item | Recorded result and current contract |
| --- | --- |
| `93f5c7a` R1, Host focus | **156 tests / 17 suites**, 2 then-remaining known issues (Shift/exec). Host aggregates attached-view focus; immediate `CSI O` while unfocused, transitions `CSI I`/`CSI O`, repeated/second-attachment/no-reporting/unknown/ended cases and detach/cancel covered. Generated presentation still resets `?1004`; replica emits no bytes. Old focus known issue removed, not waived. |
| `ab242ac` R2, Shift setter | **157 tests / 17 suites**, only exec then remaining. Approved XTSHIFTESCAPE `CSI > 1 s` / `CSI > 0 s` setters in incremental/full resync, pointer bit 64 convergence and no replica output covered. Old Shift known issue removed. |
| `8276f10` R3, narrowed launch | **158 tests / 17 suites**, **zero known issues**. Detectable pre-child failures throw and leave no record. Runtime exec failure (missing interpreter) retains an ordinary record ending with the child's status; legitimate exit 127 is never reclassified. Existing preflight tests retained. The old literal no-record guarantee/known issue is superseded, not hidden. |
| `d370bb6` R4, final drain | **159 tests / 17 suites**, zero issues. Every process configured for **2 seconds** before launch; burst-exit coverage retained. This mitigates, not eliminates, approved risk (d). The old 0.5-second default is no longer current behavior. |
| `aaec0f2` R5, retention | **162 tests / 17 suites**, zero issues. Exit updates `lastActivityAt` without the ordinary activity throttle; eviction uses oldest end activity then creation time, including first-created/last-ended and tie coverage. |
| `b1db127` R6, Foundation-only hook | **163 tests / 18 suites**, zero issues; Core/Ingress-only hook dependency closure and existing ingress tests retained. Release hook **527,232 bytes**, no AppKit/Metal/CoreText/SwiftTerm in `otool -L`; 20 no-server runs all exit 0 within 250 ms, median **4.730500 ms**, max **27.377375 ms**. No provider adapter is implemented by this extraction. |
| `ac9321e` R7, encode measurement | Focused **release** test: **1 test / 1 suite**, zero issues. Median-of-five encoding only: (a) worst full **112.933125 ms / 5,536,757 bytes**; (b) shell full **15.431750 ms / 133,666 bytes**, ≤50 ms met; (c) shell incremental **13.259042 ms / 10,158 bytes**, ≤5 ms **missed**. Full debug suite **164 tests / 19 suites**, zero known issues/failures, 125.815 s. See [reproducible measurement report](2026-10-20-encode-cost.md); no optimization/queue restructuring. |

Each R1–R7 ran full `swift build`/`swift test` and the exact plan Task 8 Step 4 Docker source-copy compile/link check (including R7's Host-test-only change). R7 Docker build: 59.60 s, exit 0, **zero Linux runtime tests**. Release measurement is not debug suite duration. Historical isolated canonical budget measurements remain attributed to their original revisions; R7's concurrent full-suite delta **62,226,600 bytes** is not an isolated result or an encoder/whole-Host/peak bound.

### Design-agent UI verification — attributed, not human acceptance

Handoff §11 records design-agent verification with the real Host at **`62c8573`**, using a temporary probe that was removed: with a 2-point font the display stopped at **512 × 256**, extra space became a margin, and only valid sizes reached the Host. With the normal font, child `stty size` matched the sizes sent (**50 × 142**, **29 × 79**, **53 × 154**, rows × columns). Focus false/true was reported on responder changes and app hide/unhide. That revision also supplies **⇧⌘T “New shell in folder…”**, including the Home New menu and localized strings.

These are **the design agent's observations**, not this executor's UI run or the user's acceptance. They do not fill any H/N result, establish Chinese IME/TUI fidelity, or verify the four-directory grouping scenario. Every manual row and boundary checklist below remains UNRUN. R8 edits no UI or protocol.

### Fresh R8 documentation validation

All commands used a 600-second timeout; full outputs were read. R8 changes only this report and README, not tests or production code. **The default concurrent full-suite run failed**; a later full serial run executed every test and passed. This is a change to validation scheduling, not a source fix or a claim that bare `swift test` is now reliable.

| Command | Actual result | Local log |
| --- | --- | --- |
| Full `swift build` | Exit 0; 1.89 s | `round2-R8-build.log` |
| Full `swift test` (default concurrency) | **164 tests / 19 suites**, **1 unexpected issue/failing test**, 124.613 s: `BudgetTests.worstCaseFootprintWithinBudget` measured **67,682,472 > 67,108,864 bytes** (before 10,945,088 / after 78,627,560). Other tests passed; no known-issue waiver | `round2-R8-test.log` |
| `swift test --filter BudgetTests` in isolation | Exit 0; **1 test / 1 suite**, zero issues, 1.712 s; before **5,161,536**, after **26,903,104**, delta **21,741,568 bytes**, below budget by **45,367,296 bytes** | `round2-R8-budget-isolated.log` |
| Full `swift test --no-parallel` | Exit 0; **164 tests / 19 suites**, **zero known issues / zero failures**, no tests filtered/skipped, 180.028 s. Its budget delta **21,692,416** (6,439,488 → 28,131,904) is separately labeled serial-suite evidence, not the isolated process result above | `round2-R8-test-serial.log` |
| Docker | **Not triggered for R8**: no Host/test/manifest change. R7's actual passed exact Task 8 Step 4 check remains separate | No R8 Docker rerun claimed |

Investigation: the budget helper reads **whole-process** physical footprint, not per-screen allocations. In the failed default run, the new benchmark was simultaneously constructing/replaying large fixtures and retaining outputs; the budget test completed at 2.535 s while the benchmark ran for 37.434 s. The unchanged canonical fixture passes in isolation and when all tests are serial. This supports concurrent-allocation contamination rather than establishing an isolated per-terminal budget breach; exact allocation attribution is not claimed. R7's concurrent run passed at 62,226,600 bytes, so no claim of deterministic default-suite failure is made either.

**Conservative validation ruling:** keep the limit/assertion/fixtures unchanged, retain the failing log, run the entire suite serially, and record a **test-isolation follow-up** below. No source-level repair, new `withKnownIssue`, threshold increase, omitted benchmark or product optimization was made to make validation green. This additional evidence does not invalidate R7's isolated release timing. No product launch, real harness, independent review or human acceptance is claimed here.

### Bounded round-2 final review fix — author-run evidence, not acceptance

Baseline: `9d2696250c0c3dbbb9194ad19186dcc64b0706b5`. Independent static review identified (1) process-wide budget contamination, (2) protected UI attachment ordering and (3) the existing R7 performance decision. **Only finding 1 is repaired here.** No production architecture, dependency, cap, UI, protocol, spec, plan or handoff change. Historical failed logs, including R8's **67,682,472 > 67,108,864**, remain intact.

The normal `BudgetTests.worstCaseFootprintWithinBudget` now launches the current macOS SwiftPM testing helper with an exact fixture filter verified against this runner. Only that fixture executes in the fresh child; it retains the original screen/OSC workload and exact 67,108,864-byte assertion. The parent forwards the original measurement and throws on nonzero exit, invalid selection or missing measurement. A controlled parent-ID/mode guard prevents recursion; executable/bundle paths come from the current process/loaded test bundle, not environment-supplied commands. Captured combined IO is bounded to 65,536 bytes; the fixture deadline is 60 seconds, followed by bounded termination/kill/reap of only the owned child handle. Runner/output-format changes fail closed, not silently select zero tests.

| Actual command (600-second outer timeout) | Result | Retained local log |
| --- | --- | --- |
| `swift test --filter BudgetIsolationTests` before implementation | **RED**, 3 tests / 1 suite, 4 issues: missing isolation, missing child guard and unimplemented bounds | `round2-final-fix-red.log` |
| `swift test --filter separatePIDAndFailurePropagateWhileHeavyTestIsActive` with new recursion assertion, before guard exercise | **RED**, 1 test / 1 suite, 1 issue: child had not exercised/reported recursive-launch refusal | `round2-final-fix-recursion-red.log` |
| `swift test --filter 'BudgetIsolationTests\|BudgetTests\|EncodeCostTests'` final | **GREEN**, 5 tests / 3 suites, zero issues, 35.175 s. Regression held **100,663,296 bytes** in parent **55376**, measured in child **55379**, delta **21,610,496**, and caught controlled fixture exit **1** while EncodeCostTests was active. Normal budget child **55377** measured **21,528,576**. Exact selection, real recursive-launch refusal and bounded timeout/output tests passed | `round2-final-fix-green-heavy-final.log` |
| Full `swift build` | Exit 0, 0.38 s | `round2-final-fix-build-final.log` |
| Full default `swift test` (no filter/serial override) | Exit 0, **208 tests / 23 suites**, zero known issues/failures, **130.144 s**. Parent **55756**, budget child **55758**: **5,587,520 → 27,099,712**, delta **21,512,192**. Heavy regression separately used child **55760**, delta **21,479,424**, propagated exit **1**. Benchmark and styled-history tests both ran/passed | `round2-final-fix-test-final.log` |
| `swift build --product MuxHavenMac` | Exit 0, 0.75 s; no app launch | `round2-final-fix-mac-build-final.log` |
| `swift build --product muxhaven-hook` | Exit 0, 0.11 s | `round2-final-fix-hook-build-final.log` |
| Unchanged `swift test --filter BudgetTests` | Exit 0, **1 test / 1 suite**, 1.927 s parent / 1.841 s child. Parent **57687**, child **57688**: **5,571,136 → 27,247,192**, delta **21,676,056**, below 67,108,864 by **45,432,808** bytes | `round2-final-fix-budget-isolated-final.log` |
| Unchanged `swift test -c release --filter EncodeCostTests` | Exit 0, **1 test / 1 suite**, 3.006 s. Median-of-five: worst full **113.321125 ms / 5,536,757 bytes**; shell full **15.553750 ms / 133,666 bytes** (50 ms met); incremental **13.149250 ms / 10,158 bytes** (**5 ms missed**) | `round2-final-fix-release-encode-final.log` |
| Exact Task 8 Step 4 Docker command shown above | Exit 0, build 66.42 s; tests/products compiled/linked in read-only source copy, **zero Linux runtime tests** | `round2-final-fix-linux-build-final.log` |

Release benchmark source and all five independent states per workload, actual output consumption, full convergence and zero replica replies are unchanged. Raw final timing samples (nanoseconds, in execution order): worst full `[117118666, 113321125, 112154166, 115087291, 112409125]`; shell full `[15553750, 15406000, 15612792, 15669500, 15385875]`; incremental `[13149250, 13064166, 13031167, 13449500, 13248875]`. This does not replace or waive R7's **13.259042 > 5 ms** decision; the final **13.149250 ms** result also misses. Earlier in this fix, release medians were **124.428125 / 16.763250 / 13.890708 ms**, and full default runtime was **126.948 s / 208 tests / 23 suites**; those distinct initial logs are retained, not pooled or cherry-picked. No queue optimization.

Footprint remains a retained canonical/parser fixture delta, not peak/per-allocation/whole-Host/encoder memory. Added regression pressure and helper modes are test-only; no public executable/helper target or arbitrary execution option was added. All logs (including initial runner-discovery and implementation failures) remain in the existing ignored workspace. This is author TDD/self-review evidence, not independent runtime validation or human acceptance.

## Current round-3 reconciliation — S4 documentation only

Local sources are retained in the ignored task workspace named above: `round3-S1-report.md`, `round3-S2-report.md`, `round3-S3-report.md`, `round3-progress.md` and their full logs. These are prior author observations, not independent S4 runtime validation. Independent post-fix **round-2** runtime validation already ran at `302dc7c` (`round2-final-validation-report.md`): full default **208 tests / 23 suites**, zero issues, 125.140 s, both products, isolated budget and Docker compile/link passed. That closes the old missing-post-fix-automated-validation item **for that revision only**; it is not a round-3 independent review.

### Design-owner ordering, initial focus and historical process check

- **Resolved by the design owner at `b0e52a8` (handoff §13 E1):** `TerminalConnection` attaches first, delivers accepted input/size/focus in order, and detaches only after earlier messages. The owner's **five suspension tests** cover the controlled lifecycle ordering finding. Initial keyboard focus after ⌘T is also fixed: the view takes focus when entering a window rather than before it has one. These protected files/tests are untouched by S4.
- **Attributed owner runtime observation, not this executor's run:** handoff §13 records three real-Host runs with a temporary probe, since removed. A program enabling `?1004` received `ESC [ I` once with session-page focus, `ESC [ O` on hiding, `ESC [ I` on showing, `ESC [ O` on Home, and `ESC [ I` on reopening, without spurious pairs. Owner baseline: **213 tests / 24 suites**, zero known issues, plus passed Linux Docker check. This does not fill H16, N11 or any human row.
- **Historical Task 2 third Claude process — uncertainty superseded by owner evidence (handoff §13 E3):** the design owner checked the process table and found **no orphan**; the only Claude Code processes were the desktop app's own sessions, all started before round 2. **Nothing was signalled.** The round-2 **UNCONFIRMED** cleanup record remains historical evidence, not a current liveness gate. S4 performed **no process inspection or cleanup**, and does not claim a fresh process-table observation. Historical Task 2 counts remain Claude **3/3**, Codex **1/3**, OpenCode **0/3**; no round-3 sessions were added.

### S1/S2 capability versus missing real evidence

- **S1 `4775c02`: implemented user-run capture kit**, with private scratch directories, scenario checklists, before/after configuration checksums, Claude launch/project marker hooks, per-directory Codex trust/notify capture and bounded loopback OpenCode `/doc`/SSE collection. Synthetic non-interactive validation: **27/27 Python tests**, seven source files compiled in memory, and **50/50** concurrent-collector repeats (1,200 writes). These do not verify any installed harness, hook-source merge, permission flow, notify delivery or OpenCode schema/stream compatibility. See the [actual commands, prerequisites, privacy limits and send-back instructions](../../../scripts/harness-capture/README.md).
- **S2 `3e62d47`: implemented read-only top-level Codex notify parser and detached notify chaining** in the Foundation-only ingress/hook boundary. Targeted synthetic validation: **15 tests / 2 suites**, including opaque final payload, argv preservation, bounded ingress and non-waiting command launch. The parser fails closed on unsupported/unreadable configuration. The S1 Python kit is intentionally independent of the production Swift parser/hook. Neither implementation supplies actual Codex payloads, user-notify delivery proof, an integrated adapter or status UI.
- **No actual round-3 captures exist.** The prior four observed Claude event structures remain only a fixture-driven subset; unobserved Claude scenarios/co-firing, Codex mapping and OpenCode version/endpoint/event/session evidence are still missing. **Missing fixtures and Tasks 5–7 WAIT FOR ROUND 4**, after the user's captures; generic SSE/loopback helpers are not an integrated provider monitor. No real harness or global configuration was inspected/run by S4.
- **Historical test failures are not erased:** S1 `round3-S1-verified-test.log` failed **1/213** tests and S2 `round3-S2-test.log` failed **1/224** tests: unchanged `StatusIngressTests.saturatedConnectionsRecoverAndStopIsBounded` threw **POSIX 61 / Connection refused**. Exact isolated reruns passed (0.375 s / 0.378 s), then final full runs passed **213/24** and **225/25** respectively. At S4, scheduling/backlog sensitivity remained a hypothesis, not an established root cause or fix. S3 passed this unchanged test (0.376 s); that did not resolve or waive the failures. S4 made no ingress code/test changes.
- **Current status — separately authorized final review fix, after `58c65d1`: fixed and verified, test-only.** A bounded gate on the real local ingress worker made the original 24-connect loop deterministically fail with POSIX 61 before recovery. The corrected test preserves actual errno, handles only explicit `ECONNREFUSED`, and requires 15 live accepted silent peers, at least 16 successful queued connections and an observed refusal; no retry-until-success or known-issue waiver. All **30/30** repeated ingress-suite runs passed (**690/690 tests**): each observed **16 queued / 8 refused (errno 61)**, then checked silent-peer closure, oversized rejection, valid recovery beside eight live silent peers and unchanged **stop <300 ms**. An added ENOENT regression proves unexpected errno 2 propagates. Full default `swift test`: **228 tests / 25 suites**, zero failures/known issues, **93.891 s**; full build, both products, separate isolated budget (**21,839,872 / 67,108,864 bytes**), exact Task 8 Step 4 Linux source-copy compile/link and **27/27** synthetic Python tests passed. Linux ran **zero runtime tests**. Full RED/GREEN logs, decisions and commit provenance: local `round3-final-fix-report.md` / `round3-progress.md`. Production, protected UI/client tests and all human acceptance rows remain unchanged; this is not live-provider or independent whole-round review evidence.

### S3 measured profile and release results — attributed to `ad0fca8`

Sources read by S4: `round3-S3-release-before.log`, `round3-S3-release-final.log`, both profile logs and the [committed encode-cost report, Round 3](2026-10-20-encode-cost.md#round-3--s3-profile-guided-incremental-optimization). Measurements are **release, median of five independent states**, retaining and replaying all outputs with convergence/no-client-reply checks. Workloads (a)/(b)/(c) and timing boundaries are unchanged; (d) is one character at a 160 × 48 prompt with 2,000 history rows, no scrolling. Setup/feed/priming/replay are untimed; snapshot/validation/encoding/cache work stays inside the measured encode call.

| Workload | Round-2 R7 median (ms) | S3 fresh before (ms) | S3 final after (ms) | Bytes per output, before and after | Review target / result |
| --- | ---: | ---: | ---: | ---: | --- |
| (a) Worst full | 112.933125 | 114.960167 | **63.220500** | 5,536,757 | Not slower than round 2: **met** |
| (b) Shell full | 15.431750 | 16.158625 | **9.216750** | 133,666 | Not slower than round 2 (also ≤50 ms): **met** |
| (c) Shell incremental, 100 lines | 13.259042 | 13.576542 | **0.937750** | 10,158 | ≤5 ms: **met** |
| (d) Prompt character | Not measured | 14.137667 | **0.293458** | 62 | ≤0.5 ms: **met** |

Rounded (a)/(b)/(c)/(d): **63.221 / 9.217 / 0.938 / 0.293 ms**. Historical later round-2 incremental medians **13.149250** (author final fix) and **13.300625** (independent `302dc7c` validation) also missed 5 ms; they are distinct runs, not pooled or discarded.

Profile stage medians (ms) came from temporary clocks **inside `update`**, removed before final validation:

| Stage | Before (c) / (d) | After (c) / (d) |
| --- | --- | --- |
| Render snapshot | 0.085959 / 0.011333 | 0.084375 / 0.011709 |
| Full history content snapshot | 5.999083 / 5.897583 | Replaced by bounded snapshot below |
| History fingerprints | 7.326208 / 7.128416 | Replaced by identity/generation validation below |
| Old validation / live rows | 0.029833 / 0.025750 | Split into new boundaries below |
| Old writer / cache / finish | 0.625584 / 0.433833 | Split into new boundaries below |
| Live-top / history identity-generation validation | — | 0.086500 / 0.089250 |
| Bounded content / live rows | — | 0.408709 / 0.136584 |
| Writer | — | 0.191916 / 0.034167 |
| Cache / history stamps / finish | — | 0.114958 / 0.012833 |
| Inner total (median separately) | 14.003541 / 13.615875 | 0.885042 / 0.284750 |

Stage medians need not sum to the median total; instrumented outer timings include print overhead and are **not** the final performance figures. Profiling measured repeated history copy/hash cost; S3 replaced it with bounded public line identity/generation validation and copies of newly crossed history plus live rows. No queue restructuring, parser/feed work shift, protocol/alphabet/limit/dependency change. Initial optimized runs and noise remain in the source report/logs, not cherry-picked into the final result.

S3 author-run checks: full build, both products, full **227 tests / 25 suites**, zero known issues/failures (96.152 s); release benchmark **1/1** (2.946 s); isolated budget **1/1**, fresh child delta **21,889,048 bytes** against 67,108,864; exact Task 8 Step 4 Docker **compile/link** passed (70.16 s), **zero Linux runtime tests**. These S3 results remain attributed; S4's separate build/test results follow below. No remaining S3 target miss or latency exception decision; about 63 ms full encode still occupies the same queue. Retaining at most 2,000 old history line references per attachment can extend allocation lifetimes: canonical-only budget is not attached-encoder, peak or whole-Host memory evidence. No end-to-end/parser-speedup, IME, human responsiveness or drain-safety guarantee.

### Fresh S4 documentation validation

S4 changes only this acceptance report and the minimal current-feature README. Both required commands ran with **600000 ms** timeouts, sequentially, with full combined output retained and read; `pipefail` preserves command failure through logging. No filtered/serial override, skipped benchmark, source/test change or known-issue waiver.

| Fresh S4 command | Actual result | Full local log |
| --- | --- | --- |
| `swift build` | Exit 0; build complete **0.34 s** | `round3-S4-build.log` |
| Full default `swift test` | Exit 0; **227 tests / 25 suites**, **zero known issues / failures**, **90.210 s** (build 0.31 s) | `round3-S4-test.log` |
| Docker | **Not triggered**: no Host, test or manifest change | No S4 Docker rerun claimed |

The full suite includes the existing five `TerminalConnectionTests` (**0.302 s**), unchanged ingress saturation test (**0.372 s**), benchmark and stalled-consumer test (**1 frame / 1 snapshot / 6,750,436 bytes**). This is fresh automated suite evidence, **not** a new design-owner UI/probe run or human acceptance. At S4, S1/S2 saturation failures remained unresolved despite this pass; the separately authorized final review fix is recorded above. The normal budget fixture ran in its fresh child (**5,571,112 →27,181,608**, delta **21,610,496 bytes**); this is full-suite child evidence, not a separately invoked isolated measurement. The isolation regression separately reported delta **21,741,592**, live parent pressure **100,663,296 bytes** and expected controlled child exit **1** successfully propagated; that expected negative case is not a suite failure. Debug benchmark lines are explicitly `debug-not-for-review`, not substituted for S3 release medians.

No release/profile/separately invoked isolated-budget/explicit product/UI run is claimed for S4. S3's passed exact Docker source-copy compile/link result above remains attributed, not a new S4 check. Full S4 logs/report/ledger are retained locally in the ignored task workspace, not committed capture evidence. Review is author self-review only, not independent whole-round review.

### G1-R requirement mapping

| Spec §7 case | Evidence / outstanding work |
| --- | --- |
| #1 Canonical model | Product tests cover split UTF-8, MAIN/ALT/return, encodings, DSR, style/resize, history and limits; this is not human drawing evidence. |
| #2 Presentation convergence | Scripted product coverage plus approved Shift setter convergence; focus is intentionally Host-owned, not mirrored. S3 baseline has zero known issues, with historical S1/S2 ingress failures retained; visible drawing and human cases still pending. |
| #3 First attach during ALT | Automated fixture checks ALT then restored styled/wide primary content; visible real-client inspection still pending. |
| #4 No client replies | Generated-stream no-emission and single Host DSR coverage retained. Display focus reporting remains disabled; Host-owned aggregate focus sends replies only through the canonical reply path. No unsolicited client replies permitted. |
| #5 Budget | S3 isolated child delta **21,889,048 bytes** below unchanged budget; earlier **21,676,056 / 21,512,192** remain distinct round-2 author observations. Historical R8 failure/serial mitigation retained; process isolation repaired, not a product/attached-encoder/peak memory bound. Approved resource risks still need written G1-R acknowledgment. |
| #6 Human acceptance | All 29 UNRUN; checklist below. Neither demo observations nor attributed `62c8573` / `b0e52a8` design-owner real-Host spot checks pass these cases. |

## Human terminal acceptance — all UNRUN

For each case, replace UNRUN only after observation and record PASS / FAIL / BLOCKED, date, tested revision, observer and sanitized notes. No human result has been supplied.

| ID | Required observation in real client | Result | Notes / evidence |
| --- | --- | --- | --- |
| H01 | Shell and zsh with the user's normal configuration; Oh My Zsh if normally used; prompt, editing, colors and control keys work | UNRUN | PENDING |
| H02 | vim: enter/edit/save a disposable file, redraw, ALT entry/exit and restored shell output | UNRUN | PENDING |
| H03 | top or htop: ongoing redraw and clean return to shell; identify which was tested | UNRUN | PENDING |
| H04 | OpenCode: real TUI rendering and interaction, only within explicit user consent | UNRUN | Task 2 capture consent exists in handoff §12; no harness run here or human acceptance supplied |
| H05 | Claude Code: real TUI rendering and interaction, only within explicit user consent | UNRUN | Same scoped consent distinction; no account/quota use here |
| H06 | Codex: real TUI rendering and interaction, only within explicit user consent | UNRUN | Same scoped consent distinction; no account/quota use here |
| H07 | CJK / Chinese text: correct fixed-cell widths, margins and cursor placement | UNRUN | PENDING |
| H08 | Chinese IME: marked text, candidate selection, commit/cancel and continued terminal editing | UNRUN | Input source PENDING |
| H09 | Emoji, including multi-codepoint/flag sequences: placement, cursor and redraw | UNRUN | PENDING |
| H10 | Combining marks, including near right margin: accents remain attached, no stale cells | UNRUN | PENDING |
| H11 | Window drag-resize smaller/larger with shell and TUI active; content/cursor recover; hidden views do not shrink PTY. At either maximum the display stops at 512 columns / 256 rows, leaving a right/bottom margin; Host receives only valid sizes and child `stty size` equals the display grid | UNRUN | Approved clamp replaces old over-limit divergence candidate; boundary checklist below still requires observation |
| H12 | Mouse in a mouse-enabled TUI; selection/scroll/click behavior and Shift-modified behavior recorded separately | UNRUN | Shift setters/convergence automated; manual behavior not inferred |
| H13 | Bracketed paste: harmless multiline text in a paste-aware editor; no unintended command execution | UNRUN | PENDING |
| H14 | Selection and copy: shell, CJK, emoji, combining text and wrapped history; record inserted newlines from soft-wrap loss | UNRUN | Known soft-wrap risk, acknowledgment still blank |
| H15 | Switch repeatedly between live sessions/Home, including ALT/TUI; same processes survive, earlier output and input still work | UNRUN | App quit/crash is not a lifetime-survival requirement for V0.x |
| H16 | Focus in/out and key handling across sessions: run `printf '\033[?1004h'; cat -v` in a disposable shell; expect `^[[O` (CSI O) on focus loss and `^[[I` (CSI I) on regain, including responder/key-window and hide/unhide changes | UNRUN | Host owns focus; no client-emulator replies. Finish `cat` and reset with `printf '\033[?1004l'`. Automated focus evidence is not this manual pass |

## Task 12 Step 9 navigation and grouping — all UNRUN

| ID | Required observation in real client | Result | Notes / evidence |
| --- | --- | --- | --- |
| N01 | Use ⇧⌘T “New shell in folder…” (also Home New menu) to launch separately in disposable repository A and repository B; distinct repository groups appear | UNRUN | Choose each folder at creation, not by typing `cd` |
| N02 | Use ⇧⌘T to launch in a linked worktree of A; it joins A's group and shows its own branch | UNRUN | Third session; no probe-worktree reuse |
| N03 | Use ⇧⌘T to launch in a non-repository folder; it adds the third group (four sessions total) | UNRUN | Chosen-folder flow resolves the historical setup decision; grouping still needs observation |
| N04 | `cd` elsewhere does not change an existing group; branch display refreshes without moving membership | UNRUN | Use disposable repositories for branch changes |
| N05 | Pin/unpin; Home preview updates with last three non-empty lines, read-only; no process interruption | UNRUN | PENDING |
| N06 | Rename persists across navigation for that session; no process/identity change | UNRUN | PENDING |
| N07 | ⌘W returns Home, does not terminate; reopen shows earlier output and accepts input | UNRUN | PENDING |
| N08 | End session… requires confirmation; Cancel preserves process, confirm ends only intended session | UNRUN | PENDING |
| N09 | Ended section/collapse and Forget remove only the selected ended record; live records cannot be forgotten | UNRUN | PENDING |
| N10 | ⌘0 reaches Home; ⌃⌘S toggles sidebar; Home/sidebar group collapse works | UNRUN | PENDING |
| N11 | ⌘T starts a real shell and focuses its terminal | UNRUN | PENDING |
| N12 | English and Simplified Chinese app strings, menus/dialogs and session labels are checked | UNRUN | Bare SwiftPM system menu items may remain English (handoff §9); agent changes no system language |
| N13 | Quit confirmation warns that live in-process sessions end; Cancel preserves them | UNRUN | Complete actual quit only after disposable work is saved |

## Approved risks carried forward — G1-R acknowledgment still pending

These are approved spec limitations, not newly accepted by this report or personally acknowledged by a user here.

| Risk / authority | Impact | Existing mitigation / limitation | Revisit trigger |
| --- | --- | --- | --- |
| No per-allocation admission (§5(a)) | Pathological/transient allocations can exceed the 64-MiB design budget before caps apply | Configured grid/history/OSC/live-session caps and isolated footprint test; no peak bound or Host-wide watchdog claim | Observed incident or Phase 3 per-terminal processes / OS-level limits |
| Fixed **65 MiB APC** accumulator (§5(b)) | Oversized APC can retain memory outside configurable OSC cap | Avoid unsolicited oversized APC producers; 4-MiB OSC cap does not cap APC; no configurable APC fix at pin | Incident, upstream configurable APC support, or Phase 3 isolation |
| Sixel unadvertised but still decoded (§5(c)) | Unsolicited Sixel can hold up to **64 MiB input plus 64 MiB pixels per terminal** while decoding | `enableSixelReported=false`, DA test omits capability 4; Kitty disabled. This does not disable Sixel decoding; excluded from budget fixture | Incident or Phase 3 process isolation / OS limits |
| Bounded final output drain (§5(d), handoff D5) | Output still in flight after child exit is delivered for at most the final drain time; a slow parser/encode callback on the same queue or an inherited PTY can truncate the final screen | **2 seconds configured** before every start (`d370bb6`); not the old 0.5-second default. Burst-exit coverage is not a no-truncation guarantee; R7 measurements quantify encode cost, not drain safety | Observed truncation/lag incident or Phase 3 process ownership / OS limits |
| Lost client-scrollback soft-wrap markers (§11) | Copying a wrapped history line inserts a newline | Explicit V0.x limitation; inspect H14, do not promise faithful wrapped copy | User workflow/copy failure or renderer/reflow work, including fallback decision |

## Historical candidates resolved/superseded by approved decisions

| Historical candidate | Current approved behavior / evidence | Remaining limitation / revisit |
| --- | --- | --- |
| Focus mirroring/no-client-bytes conflict | D1: Host-owned aggregate focus (`93f5c7a`); replica focus off, no bytes. Old known issue removed | H16 UNRUN; revisit if ownership/transport changes |
| Shift outside closed VT alphabet | D2: exact reply-free XTSHIFTESCAPE setters approved and implemented (`ab242ac`); bit 64 converges | H12 UNRUN; no general alphabet expansion |
| Literal no-record exec/chdir guarantee | D3: narrowed to failures detectable before child runs (`8276f10`); runtime child failure is an ordinary exited record, never inferred/reclassified from code 127 | Revisit Phase 3 spawn/exec-error channel; not an unresolved known issue |
| 0.5-second dependency drain | D5/R4: current value **2 seconds**; bounded truncation is approved risk (d) above | Written acknowledgment still blank; no unlimited-delivery claim |
| Display exceeding Host grid limits | D4: design-agent clamp with margin (`62c8573`), valid Host sizes and matching `stty` spot checks attributed above | H11/boundary human checks still UNRUN; persistent divergence follows stop rule |
| No chosen launch-directory flow for N01–N03 | D6: ⇧⌘T chosen-folder flow (`62c8573`) | Four-session grouping checks still UNRUN; no Phase 2 launch panel claim |

## Historical R7 performance candidate — superseded by authorized S3

**R7 incremental encode target miss:** release median-of-five **13.259042 ms** for a 160 × 48 update after 100 new lines exceeds **5 ms** (10,158 output bytes); (b) full resync meets 50 ms at 15.431750 ms, while (a) is 112.933125 ms. See [R7 report](2026-10-20-encode-cost.md) for all samples, fixtures and timing boundaries. Encoding still runs on the terminal serial queue, so the impact is possible input/output delay during updates/resizes and interaction with approved drain risk (d), not a proven human failure or end-to-end worst-case bound. No new known test issue is introduced.

**Historical proposal, subsequently authorized and implemented:** handoff §13 E2 / Task 10c S3 authorized profiling/optimization without queue restructuring. S3 `ad0fca8` measured and removed the repeated history-copy/hash hotspot; final (c) **0.937750 ≤5 ms**, (d) **0.293458 ≤0.5 ms**, and (a)/(b) improved against round 2 as recorded above. The old miss is preserved, **not a current decision gate or an accepted exception**. Same-queue delay, multiple attachments and bounded-drain limitations remain; revisit on real lag/resize stalls, truncation or Phase 3 ownership work.

## Needs a decision

1. **Human G1-R acceptance and written acknowledgment:** arrange the observer/environment records and every H/N/boundary case. Only the person supplies results and written risk acknowledgment, including the approved **two-second** bounded-drain risk (d), APC/Sixel/transient memory and soft-wrap limitations. Design approval is not the user's G1-R acknowledgment; all 29 rows remain UNRUN and fields below blank.
2. **User captures / round 4:** run the three kit commands under its documented prerequisites and safety stops, return only printed directory paths and blocked-step/gate names, then privately review/sanitize evidence before deriving missing fixtures. Task 2 remains PARTIAL with the historical counts above; remaining Tasks 5–7 wait. Claude unobserved structures/hook co-firing, actual Codex notify/payload behavior and OpenCode compatibility are not proven by S1/S2. Preservation policy/trust scope is settled; actual provider proof is not. Status UI remains unwired. S4 authorizes no new harness/account use or cleanup.
3. **Whole-round independent review/testing:** round-2 static review at `9d26962` and independent post-fix runtime validation at `302dc7c` are supplied, not still missing. Independent review of round-3 changes after `302dc7c` remains outstanding; S4 author self-review is not that review. No subagents or independent runtime pass were run in S4.
4. **Ingress-flake follow-up closed by the separately authorized final review fix:** deterministic RED, explicit errno handling, minimum successful pressure counts, **30/30** repeated ingress-suite passes and full default **228/25** verification are recorded above. Original S1/S2 failures remain intact; no production fix, waiver or G1-R accepted risk is claimed. Reopen only on new failing evidence or a changed Darwin admission policy.

### Resolved historical findings — evidence retained, not current owner gates

- **Budget isolation:** repaired at `302dc7c`, independently runtime-validated there. Earlier R8 **67,682,472 >67,108,864** failure/serial mitigation stays historical; fail closed if runner identity/selection changes. No limit was raised.
- **Protected UI lifecycle:** the original finding covered input preceding delayed attach/initial focus and queued input/focus being overtaken by detach/stream cancellation during a suspended write. Host FIFO alone could not recover UI event order. The design owner's `TerminalConnection` correction at `b0e52a8`, five suspension tests and initial-focus fix supersede this unresolved finding; owner real-Host observations are attributed above. S4's full suite reruns the existing tests, but adds no new controlled trace or independent UI observation and edits no protected files. H16/N11 remain UNRUN.
- **Third historical Claude cleanup:** round-2 **UNCONFIRMED**/unknown-liveness evidence, with no usable owned handle retained, is preserved as the state then; design-owner §13 E3 process-table check found no orphan and signalled nothing. No current orphan gate, new search or stale-PID cleanup.
- **R7 latency decision:** authorized S3 profiling/optimization meets all four review criteria. No remaining target miss, queue redesign decision or newly accepted performance exception.

### Grid maximum and recovery checklist — all UNRUN

- [ ] Record the actual client, font/size, window/display configuration and tested revision; use the real Host and disposable shell/TUI content.
- [ ] Establish a valid grid, including the exact **512 × 256** boundary where reachable; compare display dimensions, canonical dimensions and child `stty size`, not just the requested size.
- [ ] Attempt window sizes that would require **513 × 256**, **512 × 257**, and **513 × 257** without a clamp, including repeated larger drag-resizes. Require the **actual display grid to stop at 512 columns / 256 rows**, excess right/bottom space to become a margin, the Host to receive **no invalid size**, and canonical grid / child `stty size` to match the actual valid display grid. Do not expect the display to grow and the Host to reject it. Unreachable physical sizes stay BLOCKED rather than inferred PASS.
- [ ] Return within bounds (e.g. 80 × 24), then repeat the valid boundary: require display, canonical grid and PTY agreement, a latest full presentation recovery, correct cursor/margins/styles/history and no stale cells. Check shell and active ALT/TUI paths, CJK/combining right margins and input placement.
- [ ] Switch away/back and detach/reattach during/after the clamped resize; ensure no process loss, silent persistent mismatch or hidden-view PTY shrink. Repeat oversized-window → smaller valid grid cycles.
- [ ] Record PASS/FAIL/BLOCKED with sanitized evidence per variant. A persistent display-only divergence follows the existing Track B stop/escalation rule; only the design owner can authorize protected UI/fallback work. This checklist is not authorization to edit UI in the bounded Host fix.

## Acceptance run instructions (for the user / later authorized observer)

1. Record revision, macOS build, font/size, keyboard/input source, locale and tool versions above. Use disposable content and sanitized labels, never account identifiers, absolute user paths, credentials, prompts or transcripts in committed notes. Keep normal shell configuration intact; the agent must not edit global configuration.
2. In the repository, run `swift build` and the complete default `swift test`, recording counts, failures and known issues explicitly. Budget process isolation supersedes the serial workaround; retain historical R8 contamination and S1/S2 saturation failures rather than hiding them. Also run `swift test --filter BudgetTests` separately and record its own child delta. Release timing uses `swift test -c release --filter EncodeCostTests`, not debug-suite values. Automated green is not human acceptance; the prior UI lifecycle finding is already resolved by the owner evidence above.
3. With `MUXHAVEN_DEMO` unset, run `swift run MuxHavenMac`; create a real shell via ⌘T. Use **⇧⌘T “New shell in folder…”** for N01–N03's four chosen launch directories. Demo inspection is separately reachable with `MUXHAVEN_DEMO=1 swift run MuxHavenMac`, but cannot satisfy real-Host acceptance. Launching an app is not itself an observation pass. This S4 update runs no app or real harness.
4. Perform H01–H03 and H07–H16 manually, then navigation checks with the chosen-folder flow. Record each result independently; unavailable tools/setup stay BLOCKED/UNRUN, not PASS. Do not modify this feature checkout or the preserved probe worktree to create test worktrees; arrange disposable repositories with the user.
5. H04–H06 stay UNRUN until a person actually observes them within consent covering the selected harness/accounts/scenario. The user-run kit is the approved round-3 capture path (handoff §13 E5–E7); follow its [README](../../../scripts/harness-capture/README.md), including privacy review and stopping on login/upgrade/trust/global-write gates. Earlier Task 2 consent is not human observation or blanket authorization. These instructions grant no new executor account use, login, prompt or quota use. TUI operation alone does not verify adapters/status UI, which remain unwired; no real harnesses were run by this S4 executor.
6. Record the first failure with sanitized reproduction steps. A display-only-view failure (IME or persistent divergence) **stops Track B** and returns to the design agent for the spec §4 fallback-renderer proposal; do not implement a fallback or waive it here. Other disproven mandatory cases must be recorded as FAIL under §6; this BLOCKED preparation state is not permission to hide a later failure.
7. After all observations and owner decisions, apply spec §6 honestly. No PASS while mandatory evidence is missing; PASS WITH ACCEPTED RISK needs every exception's impact, mitigation, revisit trigger and the user's written acknowledgment. Controller arranges final branch review and independent testing separately; neither is claimed here.

## User acknowledgment — intentionally blank

No human pass, G1-R risk acknowledgment or signoff has been supplied by this preparation or S4 update. Separate Task 2 consent and the user's choice of a user-operated capture kit are recorded in the handoff, not in these intentionally blank acceptance fields.

- Human outcome:
- Acknowledged risk/exception IDs and exact scope:
- User name/signature:
- Date:
- Written acknowledgment / evidence reference:

## Human acceptance run 1 — 2026-10-20, `7d76628`

Observer: the user (Hao), recorded in the private acceptance page; transcribed by the design agent. Real Host (`MUXHAVEN_DEMO` unset).

| Field | Value |
| --- | --- |
| Hardware and displays | Mac17,7 (Apple M5 Max); external LG ULTRAGEAR 1920 × 1080 at 144 Hz (main) and the built-in Liquid Retina XDR |
| macOS | 26.4.1 (25E253), system language Simplified Chinese |
| Input | U.S. and Australian layouts; Pinyin (SCIM, ITABC) |
| Shell | zsh 5.9, Oh My Zsh, powerlevel10k |
| Terminal profile | System Terminal app, profile "Dracula": MesloLGS NF 11 pt, background #535353 at 95 % opacity, no blur |
| Tools | vim 9.1, htop 3.5.1, macOS top |
| Harnesses | Claude Code 2.1.304, Codex CLI 0.163.0, OpenCode 1.19.3 |

| ID | Result | Notes and cause |
| --- | --- | --- |
| H01 | FAIL | Prompt icons showed as boxes (the client used the system monospaced font, which has no Nerd Font glyphs); text wrapped short of the right edge (the PTY stayed 80 × 24 until the window was resized, because the first grid size was computed before the view joined a window and was dropped); the terminal ignored the user's Terminal colors and opacity (the Host's default colors win). The first two are fixed by the design agent; the colors need the Host side of `setAppearance` (round 4). |
| H02 | FAIL, rerun | Typing `123` produced a long run of `123`. Most likely vim's count prefix (digits typed in Normal mode repeat the next insertion), not a MuxHaven fault; the checklist did not say to press `i` first. Rerun with explicit steps. |
| H03 | PASS | top and htop. |
| H04 | PASS | OpenCode TUI. Its row shows no execution status: status UI is Phase 2, so this is expected. |
| H05 | PASS, rerun | Claude Code TUI worked, but on first launch its trust prompt was drawn incompletely until the window was resized. Explained by the 80 × 24 PTY above (Claude laid out for 24 rows); rerun after the fix. |
| H06 | UNRUN | Codex was captured (C2) but its TUI was not checked inside MuxHaven. |
| H07–H09 | PASS | |
| H10 | PASS | The accent stays on `e` with `x` in the last column; `café mañana` correct (screenshot). |
| H11–H13 | PASS | |
| H14 | UNRUN | |
| H15–H16 | PASS | |
| N01–N07 | PASS | Groups for two repositories, the linked worktree and a plain folder; `cd` and branch refresh; pin, rename, ⌘W. |
| N08 | BLOCKED | "End session" stayed at "Ending…": `LocalProcess.terminate` sends only SIGTERM, which interactive zsh ignores. Fix: SIGHUP to the process groups, SIGKILL after 3 s (round 4). |
| N09 | BLOCKED | Same cause; no session reached the Ended section. |
| N10–N13 | PASS | |
| C1 | Captured | Claude Code; both global settings files unchanged. |
| C2 | Captured | Codex; `~/.codex/config.toml` reported changed. The design agent found no MuxHaven or kit entry in it; the change is Codex's own bookkeeping (its model-availability notice counter, or the Codex desktop app, which writes the same file). |
| C3 | Partial | OpenCode; the error scenario was produced with a model outside the user's plan; the other steps are not confirmed. |

Risks R-a to R-e (no per-allocation admission, the 65 MiB APC limit, Sixel decoding, the 2 s final drain, newline insertion when copying wrapped history) were acknowledged by the user in the acceptance page on 2026-10-20.

## Round 4 — U6 documentation reconciliation

### Scope, authority and evidence sources

This appendix updates current status without changing any original human run-1 text/table or user acknowledgment. U6 is documentation only, based on `119e2e2abefe433b4ffb8196ecb34856696d1427` on `feat/ui-shell`. It changes no production/test code, protected UI/client files, protocol, spec, plan, handoff or dependency. No app, real harness, probe, raw capture inspection or actual global-file read/parse was performed by U6; no subagents were used. The supplied independent-thinker conclusion confirms the U1/U2 boundaries; it is not new implementation approval or a fresh U6 independent review.

Authoritative prior sources are the local ignored `round4-U1-report.md` through `round4-U5-report.md`, `round4-progress.md` and their complete logs in the task workspace named above. They are author-run evidence at their stated revisions, not executions repeated by U6. Portable provider structures and limitations are in the committed [harness-surfaces report, Round 4 U3](2026-10-20-harness-surfaces.md#round-4-u3--user-captured-evidence-historical-round-2-above-is-unchanged). Private capture locations, payloads, real identifiers, accounts and prompts are not reproduced here.

### U1 — safe idempotence only; required termination still blocked

`daff997c7955d9affba54527262b44e5e337a698` makes a pending termination idempotent: repeated requests neither resignal nor republish `.terminating`. The real finite-shell regression was **RED: 1 test / 1 issue**, then passed in **38 tests / 1 suite**. Full U1 `swift test` passed **228 tests / 25 suites**, zero failures/known issues. This is not group-signal acceptance.

The required SIGHUP to child/foreground process groups and SIGKILL after 3 seconds are **not implemented**. Pinned SwiftTerm's private reaper can reap before public PID/fd clearing and before final-drain callbacks. Public `shellPid`, `childfd`, `running` and Host state are snapshots, not ownership leases. Checking group/session membership and checking again does not serialize the first HUP or delayed KILL with reap/close; both signals are blocked by stale-identity risk. No direct group signal, timer or fabricated `.exited` was added.

Actual owned real-PTY acceptance reproductions, archived outside the green suite in `round4-U1-acceptance-reproduction.swift` / `round4-U1-acceptance-red.log`: **3 tests / 3 issues**, all failed the **3.5-second** exit assertion. Interactive TERM-ignoring zsh, zsh with a foreground job, and a HUP/TERM-ignoring shell naturally exited 23 after approximately **6 seconds**; all owned launch-child cleanup callbacks were observed. Natural cleanup is not HUP/KILL success. End session and the shared reply-overflow shutdown path can still remain at Ending when SIGTERM is ignored.

**Minimum owner decision:** approve a supported process-owner operation serialized with reaping/PTY lifetime for ownership-safe group signaling and true exit observation, or explicitly approve a changed ownership/scope boundary. This documentation does not authorize a dependency patch, private access, stale-PID workaround or process-owner redesign. N08/N09 remain blocked; a fix-confirming rerun follows the decision, implementation and verification, not this idempotence commit.

### U2 — no implementation or commit; appearance placeholder remains

**No U2 commit exists.** `LocalTerminalHost.setAppearance` remains a no-op. Host profile defaults, palette/query/reset behavior and program-color preservation have not been implemented. Design-owner client font/grid/profile work at `c3606a5` does not supply the missing Host colors.

Archived behavior evidence (`round4-U2-red-behavior.log`): **8 tests / 2 suites / 38 issues** against the unchanged Host placeholder and a temporary compile-only canonical stub. Query/reset and live-update assertions failed; live presentation timed out, so future-terminal/ended-retention assertions were not reached. Stub and temporary tests were removed after archiving; no intentionally failing tests, known-issue waiver or fake U2 green was committed.

Separate public-API RED (`round4-U2-public-api-red.log`): **2 tests / 1 suite / 3 issues**. Public `installPalette` rebuilds all 256 active entries and loses explicit base/extended full-16-bit program overrides. Generated OSC restoration between arbitrary program chunks corrupted an incomplete title sequence. A supported synchronous nested feed at a completed OSC dispatch may help resets; it does not solve arbitrary live profile mutation. Asynchronous observation cannot repair same-feed reset/query ordering. Equality with old defaults does not identify whether a color was explicitly set by a program.

**Minimum owner decision:** approve supported parser-independent public palette/default mutation preserving explicit active overrides and configured reset baselines (or another reviewed supported operation), or explicitly relax the affected guarantees/scope. Recording a reset limitation is not approval to clobber program colors or corrupt parser continuation. No remedy plan or API/dependency change is authored here. H01 colors remain unresolved.

The restored-baseline U2 full test run genuinely **failed: 228 tests / 25 suites / 1 issue**, 227 passed / 1 failed, **90.886 s**, at the previously recorded saturation EOF assertion. Build, both products, separate budget and Linux compile/link passed; none is U2 behavioral acceptance. The failed log remains retained, distinct from U5's later test-only repair.

### U3–U5 — bounded completed work and remaining limitations

| Item / source revision | Actual evidence and current limit |
| --- | --- |
| U3 `b2af771`; `round4-U3-report.md`, `round4-U3-targeted-final.log`, `round4-U3-test.log` | Three observed provider subsets: Claude **0x08b** (`started`, `inputRequested`, `succeeded`, `sessionBinding`); Codex **0x088** (`succeeded`, `sessionBinding`); OpenCode **0x13f** (`started`, `inputRequested`, `inputProvided`, `succeeded`, `failed`, `cancelled`, `liveMonitoring`). Targeted **58 tests / 7 suites**, full **247 / 30**, zero issues. Not full scenario coverage or integrated monitored terminal sessions. |
| U3 monitor / committed harness-surfaces source | macOS server-source `/event` transport only; defaults **unbound**, filters server-wide traffic, requires externally verified selected-session identity. TUI binding/switch evidence and captured status-response semantics for reconnect snapshot resync are absent. No automatic bind from a server session, no success from idle/EOF/missing map entry, no Phase 2 status UI. Non-Darwin streaming emits unavailable; no Linux monitoring runtime proof. |
| U4 `c60126d`; `round4-U4-report.md`, `round4-U4-python.log`, `round4-U4-test.log` | **37/37 synthetic Python tests**, 8-file in-memory syntax check; full Swift **247 / 30**, zero issues. Changed top-level names only, public-name allowlists/redaction, no values; checksum controls retained, invalid snapshots fail closed. Claude throwaway-folder trust exception documented; Codex/OpenCode stops unchanged. Original bytecode left untouched under kit-local ignore, not cleaned up. No actual global file or provider verification by U4/U6. |
| U5 `119e2e2`; `round4-U5-report.md`, `round4-U5-final-targeted.log`, `round4-U5-final-stress.log` | Test-only strict EOF observation: all **9/9** peers must report actual `recv==0` within **one shared absolute 1-second deadline**, separately from unchanged **active stop <300 ms**. Pressure/refusal/31 closures/oversize/valid recovery/live peers retained; no data draining or reset/error acceptance. Controlled real EAGAIN→close→poll→EOF regression was **3 tests / 2 issues RED**, then **26/26 GREEN**. Historical failure's exact syscall result was not captured and is not invented. |
| U5 final repeated/default runs; `round4-U5-final-repeat-01.log` through `-30.log`, `round4-U5-final-test-1.log`, `-2.log` | Final-source **30/30 ingress runs, 780/780 tests**; 270 recovery EOFs, 930 pressure closures, 240 real refusals. Stop **12.795458–17.045292 ms**, separate EOF **54.250–152.875 μs**. Two bare full suites each **250 tests / 30 suites**, zero failures/known issues, **91.301 / 92.631 s**. Earlier preliminary cohort remains separate; no serial waiver or rerun-until-green. |

U5 also ran full build, both products, separate isolated budget (**21,807,104 / 67,108,864 bytes**) and exact Task 8 Step 4 Linux source-copy compile/link (**61.88 s**, zero Linux runtime tests). The inherited U3 test-only URLProtocol unavailable-Sendable conformance warning in FoundationNetworking remains reported, not suppressed or silently ignored. No whole-Host/peak-memory or universal reliability claim follows from these checks.

### Fresh U6 documentation validation

All five commands ran sequentially with **600000 ms tool timeouts**, complete combined outputs retained and read. The default suite had no filter/serial/skip/retry override, code/test edits or known-issue waiver. The preceding XCTest wrapper's zero-test summary is not the Swift Testing count.

| Fresh U6 command | Actual result | Full local log |
| --- | --- | --- |
| `swift build` | Exit 0; **0.33 s** build | `round4-U6-build.log` |
| Bare default `swift test` | Exit 0; **250 tests / 30 suites**, **zero failures / known issues**, **89.266 s** test time (1.65 s build) | `round4-U6-test.log` |
| `swift build --product MuxHavenMac` | Exit 0; **0.60 s**, not launched | `round4-U6-mac-product.log` |
| `swift build --product muxhaven-hook` | Exit 0; **0.10 s** | `round4-U6-hook-product.log` |
| Separate `swift test --filter BudgetTests` | Exit 0; **1 selected parent test + real isolated 1-test child**; child **5,734,952 → 27,509,288**, delta **21,774,336 / 67,108,864 bytes**, **1.769 s** outer / 1.683 s child | `round4-U6-budget-isolated.log` |
| Linux Docker check | **Not triggered / not run:** no Host, test or manifest change | U5's exact result/warning above remains attributed |

Fresh saturation: **31** pressure closures, **16 queued / 8 actual refused**, eight live recovery peers, oversize rejection and exact valid delivery; **stop 15.185417 ms**, **9/9 EOF**, separate wait **96.417 μs**. Controlled regression exercised real EAGAIN→owned close→poll→EOF; all nine withheld peers timed out together at 26.106459 ms under its 25 ms test budget (expected rejection, not a late success). The full-suite budget child separately measured **21,856,280 bytes**; isolation regression measured **21,790,720** under 100,663,296-byte parent pressure and correctly propagated controlled exit 1. These are not the separately invoked budget above or whole-Host/peak bounds. Styled lag retained **1 frame / 1 snapshot / 6,750,436 bytes**. Debug encode lines are `debug-not-for-review`, not new release measurements.

Python 37-test/release-profile/UI/provider checks are not rerun for this documentation-only item. Author self-review only, weaker than independent review; no new human outcome or independent whole-round pass. Local `round4-U6-report.md`, ledger and full logs retain decisions, validation and commit provenance. The documentation integrity check passed: the entire original body from Environment through run1/acknowledgment is byte-identical to the base, exactly two documentation files changed, local links resolve and added-text privacy/whitespace checks pass (`round4-U6-doc-check.log`).

### Current gate items / Needs a decision

1. **U1 ownership boundary:** explicit minimal owner approval for ownership-safe process-owner group signaling/exit support, or a reviewed ownership/scope change; implement and verify before presenting N08/N09 as fix-ready. Ignored-SIGTERM Ending remains unfixed.
2. **U2 palette boundary:** explicit owner approval for supported parser-independent mutation/preservation/reset support or a named relaxation of affected scope. Host colors remain unimplemented; no U2 commit or acceptance pass.
3. **U3 evidence/integration:** verified TUI-selected-session identity/switches and captured status response for resync; missing Claude answer/failure/cancel/retry, Codex non-completion and OpenCode retry/attention remain undeclared. No live provider operation is authorized by U6. Phase 2 status/attention UI remains separate future work.
4. **Human reruns:** retain **H01, H02, H05, H06, H14, N08, N09** without changing run 1. H02 needs explicit Insert-mode steps before typing. Design-owner font/grid observations do not pass H01/H05; U2 colors and U1 shutdown must not be called fixed. Other original run-1 PASS rows and the user's R-a–R-e acknowledgment remain as supplied, not erased by preparation placeholders or converted into final gate acceptance. No new human result is recorded.
5. **Independent whole-round review/testing:** still required separately for changes after `7d76628`. The supplied blocker conclusion and U6 author self-review are not independent whole-round runtime verification. The inherited Linux warning remains a deferred minor; U4/U5/U6 introduce no new owner decision.

**Outcome remains FAIL in run 1 / BLOCKED overall**, not PASS and not PASS WITH ACCEPTED RISK. U6 documents the blockers; it does not resolve or waive them.

## Round 4 — final bounded validation fix and protected-UI review finding

### Port-selection regression and warning cleanup

Base `2899bd3`; this separately authorized fix preserves the public `LoopbackPort.reserve()` interface and its existing bind-loopback-zero/read/close-without-listening behavior. The supplied independent tester reported a default-suite failure: **250 tests / 30 suites / one issue**, rebind `-1` at `LoopbackPortTests.swift:38`. Its historical errno was not supplied. The helper/test predate that review range; a released port is not a future exclusive reservation.

Test-first reproduction against the unchanged helper scheduled a real competing owner after return: its bind succeeded, then the old rebind-success oracle failed **1 test / 1 issue**, actual **EADDRINUSE (48)**. Final regression instead hands a bound-socket reference to a distinct owner using `dup` before closing the helper's descriptor: no unowned-port gap, retry or assumption that a later bind succeeds. It requires the other owner's port to reject a distinct contender with EADDRINUSE **and separately proves real `close(owned)==0`, exactly once, before return**. Internal syscall injection also covers socket-creation failure (no close), bind/name failures (exactly one owned close), original errno preservation despite cleanup changing errno, and unrelated descriptor ownership. Nonblocking `accept` must return EINVAL on still-owned non-listening sockets; arbitrary errors or EAGAIN do not pass. No released descriptor number is probed.

Sensitivity checks were actually RED: omitting cleanup gave **4 tests / 4 issues**; adding `listen` gave **4 tests / 3 issues**. Both mutations were removed. An initial fixture portability failure (**11 tests / 2 suites / 8 issues**, Darwin rejects SO_ACCEPTCONN with ENOPROTOOPT) and the missing-seam compiler RED are retained in local logs, not discarded or relabeled. The test-only URLProtocol fixture now uses inherited FoundationNetworking conformance on Linux and a conditional unchecked restatement on Darwin; no warning-suppression flags or redundant Linux conformance.

### Fresh author-run validation on final Swift sources

All tool timeouts were **600000 ms**. Complete sanitized logs, commands, RED sources, decisions and SHA-256 inventory are retained in local `round4-final-fix-report.md`, `round4-progress.md` and `round4-final-fix-*.log` in the existing ignored task workspace. No final-source validation failure was discarded; no known-issue, serial, skip or retry waiver was added.

| Command / cohort | Actual result |
| --- | --- |
| `swift build` | Exit 0, 2.34 s build |
| `swift build --product MuxHavenMac`; `swift build --product muxhaven-hook` | Both exit 0, 0.10 s each; app not launched |
| `swift test --filter LoopbackPortTests`, fixed 20-run cohort | **20/20 runs, 80/80 tests**; each includes both bind/name error cases, zero issues |
| Bare default `swift test`, twice | **252 tests / 30 suites each**, zero failures/known issues, **93.136 / 91.489 s**; includes heavy canonical, lag, encode and memory-isolation workloads |
| Separate `swift test --filter BudgetTests` | Parent 1 + real isolated child 1 passed; **5,816,872 → 27,443,752**, delta **21,626,880 / 67,108,864 bytes**, outer 1.838 s |
| Exact plan Task 8 Step 4 read-only Docker source-copy `swift build --build-tests -j 2` | Exit 0, **62.10 s** compile/link, no warnings; **zero Linux runtime tests** |
| `PYTHONDONTWRITEBYTECODE=1 python3 -B -m unittest discover -s scripts/harness-capture/tests -v` | **37/37** synthetic tests passed, 0.431 s; existing ignored bytecode not rewritten |

Default suites retained strict ingress pressure/refusal/recovery/stop/EOF coverage: each **31** pressure closures, **16 queued / 8 refused**, eight live recovery peers, oversize rejection and exact valid delivery; stops **15.143125 / 14.507833 ms**, **9/9** actual EOFs with separate waits **95.959 / 111.167 μs**. Each memory-isolation regression exercised **100,663,296 bytes** of parent pressure and propagated controlled child exit 1. Styled lag retained **1 frame / 1 snapshot / 6,750,436 bytes**. These are not whole-Host/peak bounds, release encode measurements, live-provider proof or human UI acceptance.

### P2 — protected UI profile/color and alpha behavior: Needs a decision, not fixed

**Source-reviewed finding, not a new runtime/human observation.** `TerminalContainerView.apply` (`TerminalAttachmentView.swift:141–147`) assigns native foreground/background for **any unequal profile**, including a selection-only refresh. In pinned SwiftTerm `37cc25e`, those setters assign terminal defaults (`MacTerminalView.swift:1179–1197`); the default `.base16Lab` strategy rebuilds the active palette on either assignment (`Terminal.swift:904–931`). Thus Host-canonical program colors already delivered into the display palette, including an explicit extended **index 200** override, can be clobbered even though the program did not reset them. This finding is about display divergence; it does not claim that the Host's canonical palette was mutated or that U2 is implemented.

The same background alpha is also filled by `SessionPageView.swift:17–18`, the container layer (`TerminalAttachmentView.swift:151–152`) and the renderer. Two overlapping same-color 95% fills yield **99.75%** effective coverage (`1 - 0.05²`); a third yields **99.9875%**. Actual visible layers depend on the renderer/backing path. The container's inherited opacity contract also needs review for translucent drawing; window translucency alone does not establish correct one-pass composition. SwiftTerm already clears its Metal backing layer to avoid duplicate alpha, but that does not remove these outer fills.

**Minimum decision:** design/ownership approval for a supported display-profile update that preserves Host-canonical program overrides and parser continuation, and a single effective background-compositing/opacity policy across the page/container/renderer. No protected UI/client files or their protected tests, TerminalHost, dependency, spec, plan or handoff is changed here; no guessed palette restoration, forced resync or opacity workaround is authorized by this finding.

**Regression expectations after that decision:** feed synthetic canonical OSC 4 overrides for base and extended index 200 (full 16-bit values, including explicit equal-to-default values); apply selection-only, font-only, opacity-only and actual color profile changes while attached; require preservation without new program output, including incomplete-OSC continuation, and convergence after incremental updates/reattach. Verify approved reset/query baselines separately, not by relaxing program-color preservation. For alpha, verify 95% remains effective 95% in terminal cells and margins, 0%/100% boundaries, accurate opacity declarations for each drawing view/window, text/explicit cell background opacity and both relevant backing paths. These expectations are **not executed or passed** by this bounded fix.

U1 safe group-signal/exit ownership and U2 parser-independent palette mutation remain **blocked** as described above; U3 selected-session/resync/scenario evidence remains incomplete. Human reruns remain **H01, H02, H05, H06, H14, N08, N09**, with original run 1 and acknowledgment byte-preserved. Author self-review only, no subagents or new independent whole-round pass. **Outcome remains FAIL in run 1 / BLOCKED overall**; automated green is not a changed acceptance contract.

## Round 5 — V4 acceptance evidence reconciliation

### Scope and supersession, not historical failure erasure

Docs-only V4 starts at clean `105c2ef` on `feat/ui-shell`. The original body from Environment through the entire round-4 record, including **all human run-1 text, table and R-a–R-e acknowledgment**, is byte-preserved. Earlier preparation placeholders and round-4 blocked-status statements describe those revisions; this appendix supersedes their current-status interpretation, not their evidence. No human rerun is recorded here.

Task 10e / handoff §18 H1–H2 / revised spec §4 explicitly decided the two mechanisms. **V1 `834bfc9` passes the original macOS PTY scenarios; U2's placeholder is replaced by V2 `139e801`.** This does not establish universal ending: the final-fix appendix reproduces a separate read-EOF/live-child blocker. These are new design/implementation outcomes, not claims that the old failed reproductions actually passed. The original U1 three failed real-PTY cases, U2 behavior/public-API REDs and failed 228-test baseline remain intact above and in their logs. Human N08/N09 and H01 still require reruns, not an automatic PASS.

Prior author reports/full logs are local ignored artifacts under `.superpowers/sdd/2026-10-19-phase-0-1-terminal-core-and-status/`: `round5-V1-report.md`, `round5-V2-report.md` and their named logs. V3 used separate scratch: `.superpowers/sdd/round5-v3/round5-V3-report.md` and logs. This pointer integrates that provenance without moving or modifying historical artifacts. Public V3 structure is in the [harness-surfaces inventory](2026-10-20-harness-surfaces.md#round-5-v3--documented-get-candidate-inventory-structure-only) and [actual capture-kit README](../../../scripts/harness-capture/README.md#v3-read-only-session-evidence). Prior observations below are attributed, not executions made by V4.

### V1 — owned PTY ending, automated macOS evidence

At launch the Host acquires its own **`F_DUPFD_CLOEXEC` master duplicate**, revalidates the publication, and uses/closes it only on the terminal queue. A raced successful acquisition stays owned but unsignaled until the real post-reap callback. `LocalProcess.terminate()` sends its safely owned SIGTERM; PTY `TIOCSIG` sends SIGHUP immediately and every **250 ms**, then SIGKILL every 250 ms after **3 seconds**, until actual exit. The kernel targets the current foreground process group. **Never use a PID/process-group snapshot as signal authority.** Repeated termination does not reset escalation; ended termination changes nothing. Callback-only release cancels the timer and closes the owned descriptor once. Presentation shutdown is not proof of reaping: pending resource ownership survives until the real callback.

| Attributed V1 scenario / source | Observed result |
| --- | --- |
| Private `/bin/zsh -f -i`, idle; three additional `PTYTerminationTests` runs | **6.342 / 6.328 / 6.344 ms**, first HUP |
| Foreground `sleep 100`, then shell | **260.714 / 257.355 / 259.089 ms** (about 260 ms) |
| `trap '' HUP`, then foreground `sleep 100` | **3.255 / 3.261 / 3.258 s** (about 3.26 s), KILL escalation; still terminating at 2.75 s |
| Ended/repeated termination, lifecycle and descriptor coverage | Actual exit preserved; one deadline; CLOEXEC and independent-master ownership; ten natural-exit FD-alias cycles; fast-EOF/acquisition race; release after reap; native ioctl error retained without inventing an exit |
| `round5-V1-verified-test.log` | Full DEFAULT **266 tests / 31 suites**, zero failures/known issues, **93.076 s** |
| `round5-V1-repeat-1.log` through `-3.log` | **14/14** tests each, **13.074 / 12.979 / 13.043 s** |

V1 full build, both products and separate isolated budget passed; isolated child delta **21,856,256 / 67,108,864 bytes**. The exact plan Docker source-copy check passed compile/link (**60.90 s**). Earlier compilation actually failed because public `Glibc.TIOCSIG` is absent; Linux therefore records **ENOTSUP**, retains safe SIGTERM and does not arm the PTY retry timer. No guessed ioctl, dependency patch, shim or PID/group fallback. **Linux forced ending and prompt teardown of TERM-ignoring children remain unsupported; zero Linux runtime tests were run.** This limitation is not macOS failure erasure or a Linux-runtime claim.

### V2 — canonical appearance without byte injection

V2 applies public properties under the canonical terminal lock **between feeds**, before the child runs at creation, and remembers the appearance for later terminals. Live changes run on the existing terminal queue and schedule an encode; exited/final screens stay unchanged. There is **no generated/nested canonical feed, parser reset or restoration-byte injection**.

- Creation queries **OSC 4, 10, 11 and 12** return configured values; **OSC 104** selective/reset-all uses the installed appearance baseline. The synchronous **OSC 112** override restores the latest appearance cursor; nil follows the current effective foreground. Whole and split controls, including immediate same-feed queries, are covered.
- Each program-set dynamic FG/BG/cursor survives a live change **only if its current value differs from the previous appearance's corresponding default**, including full 16-bit RGB. Equality follows the new appearance even if the program explicitly set that equal value; no provenance is inferred. A program OSC 11 background differing from the old appearance is explicitly covered.
- A **genuinely changed** appearance intentionally reinstalls **all 256 palette entries and reset baselines**, losing program overrides in both ANSI 0–15 and extended 16–255. This is the accepted real-profile-change policy, not a preservation guarantee. Identical appearances are no-ops and preserve program palette/default values. Font/opacity/selection-only client refreshes are distinct from a Host color-profile change.
- On first appearance application, the public **xterm** palette strategy is selected: indices 16–231 use the standard six-level cube, 232–255 the grayscale ramp, not the pin's default LAB interpolation. Legacy screens with no appearance retain their strategy. Subsequent program FG/BG changes do not erase OSC 4 overrides under xterm.
- Pinned SwiftTerm **`37cc25e` does not implement OSC 110/111**. Queries retain the program FG/BG and native unknown-OSC diagnostics are expected. No handlers, simulated support or dependency workaround were added.
- Full resync and incremental presentation retain the unchanged convergence/no-replica-reply oracle (cells, attributes, cursor/modes and all 256 colors). The first V2 implementation exposed real incremental palette divergence: the replica's LAB setters rebuilt extended entries. The encoder now replays the complete palette **after** FG/BG updates, using the existing presentation alphabet, not a weaker oracle/client strategy or canonical-byte injection. Pending OSC title and UTF-8 continuations remain intact.

V2 `round5-V2-test.log`: full DEFAULT **281 tests / 32 suites**, zero failures/known-issue waivers, **91.522 s**. Full build and both product builds passed; separate isolated child delta **21,823,488 / 67,108,864 bytes**. `round5-V2-linux-build.log` records the exact Task 8 Step 4 read-only source-copy Docker check: **compile/link PASS, 62.65 s build / 65.121 s elapsed, zero Linux runtime tests**. That is existing V2 evidence, not a V4 execution or visual acceptance.

### Round-4 P2 UI corrections — owner observations, not blanket resolution

**Attribution: design-agent commit `7db8883`, handoff §18 H3/H4; not observed by this V4 executor.**

1. **Client profile refresh clobbering Host/program colors:** the owner changed explicit default RGB assignment to bootstrap **before the first frame**; later refreshes call font, opacity and selection setters. This was the design-owner resolution, not V4 UI changes or newly executed UI regression expectations. The final bounded review below finds that the opacity setter itself mutates replica background/palette; the original observation does not establish color preservation on that path.
2. **Stacked alpha fills:** the container paints padding/backing margins outside the terminal only; the window backdrop paints everywhere except terminals. The owner reports a window-only screenshot measurement of **alpha 243 in terminal cells / 244 in padding at 95.16% profile opacity**, with **sidebar and header opaque and unchanged**. These are attributed samples, not V4 screenshots or proof of every 0%/100%/backing-path variant.

The earlier P2 source finding and requested regression expectations remain above. The owner implementation and alpha samples are retained as attributed observations; the new opacity-only palette gap below remains open. Neither the owner's observations nor V4 automated tests pass H01/H05 or any human row.

### V3 — capture mechanism ready; authority/evidence still missing

V3 `105c2ef` supplies bounded user-operated loopback polling of **five documented list/status GET candidates**: `/session`, `/session/status`, `/experimental/session`, `/api/session`, `/api/session/active`, only when rediscovered as eligible in the next run's `/doc`. It retains all SSE collectors independently. One worker per candidate polls once per second, at most one in flight each, with 0.8-second request / 256-KiB response limits and per-candidate 900-request / 15-minute / 8-MiB framed-file limits. Auth failures and truncation are missing evidence, not outcomes; no authentication is weakened.

**No documented GET is authority for the TUI-selected/current session.** `/api/session/active` is a list, `/project/current` is a project and `/tui/control/next` is an excluded control queue, not selection authority. Dynamic-ID requests are refused. A unique list ID, creation/update event, idle/missing status entry or guessed endpoint cannot supply TUI selection or binding/resync authority; absence never means success. Adapter changes, binding and resync await **the user's new capture and private structural review**, plus an approved authoritative selection contract; no speculative fixture/mapping or executor live check.

Attributed V3 validation: **52/52 synthetic Python tests** (15 V3 + 37 existing), 10-file in-memory syntax check, full DEFAULT Swift **281/32**, both products and isolated budget passed. No actual response payload, real provider or new C3 result was observed by V3/V4. Phase 2 status/attention UI and full provider-scenario compatibility remain unimplemented/unverified.

### Fresh V4 documentation validation

All five commands ran sequentially with **600000 ms tool budgets** and `pipefail`; complete combined output was retained and inspected. Full DEFAULT means bare `swift test`, no serial/filter/skip/retry replacement, source/test edits or known-issue waiver. Logs and `round5-V4-report.md` are in the existing canonical ignored SDD directory above.

| Fresh V4 command | Actual result | Full local log |
| --- | --- | --- |
| `swift build` | Exit 0; **0.34 s** | `round5-V4-build.log` |
| `swift test` | Exit 0; **281 tests / 32 suites**, zero failures/known issues, **98.665 s** | `round5-V4-test.log` |
| `swift build --product MuxHavenMac` | Exit 0; **0.32 s**; app not launched | `round5-V4-mac-product.log` |
| `swift build --product muxhaven-hook` | Exit 0; **0.10 s** | `round5-V4-hook-product.log` |
| Separate `swift test --filter BudgetTests` | Parent 1/1 + real isolated child 1/1 pass; **5,931,584 → 27,722,304**, delta **21,790,720 / 67,108,864 bytes**, outer **1.763 s** | `round5-V4-budget-isolated.log` |
| Linux Docker | **Not triggered / not run for V4:** no Host, test or manifest changes | Existing V2 compile-only evidence above, not a fresh run |

The full-suite budget child separately measured **21,889,072 bytes**; the isolation regression retained **100,663,296 bytes** parent pressure and propagated expected controlled child exit 1. Strict ingress saturation passed **9/9 EOF**, stop **15.792209 ms**, separate EOF wait **138.417 μs**. Styled lag retained **1 frame / 1 snapshot / 6,750,436 bytes**. These are fixture-specific checks, not whole-Host/peak-memory or universal reliability bounds. Debug encode output does not replace the unchanged S3 release medians. Python, release profiling, UI, provider, actual capture and Linux runtime checks were not run by V4. Review is author self-review only; no subagents or independent whole-round pass.

### Remaining gates and exact user reruns

1. **Human acceptance:** original **FAIL run 1 / BLOCKED overall** remains. Rerun **H01, H02, H05, H06, H14, N08, N09** on the real Host, recording revision/environment and each result. H02: open a disposable file in vim, press **`i` before typing `123`**, then Esc, save/quit and check redraw/ALT return. Observe profile colors/font/opacity, initial TUI layout, wrapped-copy behavior, confirmation/Cancel, intended-session-only ending and Ended/Forget separately. Existing R-a–R-e acknowledgment is preserved, not requested as if absent or treated as final acceptance.
2. **C3 and selected-session/status authority:** user supplies new capture evidence; active/list/status data alone cannot prove TUI binding. Missing provider scenarios remain undeclared; no adapter/resync/integration claim is added.
3. **Independent whole-round review/testing:** still required separately for **`5a5fe20..HEAD`** after V1–V4, including design-owned UI. V4's fresh automated checks and author self-review do not satisfy the independent review. No such review was dispatched in this no-subagent item.
4. **Linux forced-ending parity:** absent public TIOCSIG requires a separately approved public API/bridge before claiming parity; current ENOTSUP remains explicit. This does not turn compile-only evidence into runtime acceptance.

User-operated commands from the repository root (**not run by this executor**):

```sh
env -u MUXHAVEN_DEMO swift run MuxHavenMac
```

For **C3**, in an interactive terminal, follow the [kit's prerequisites, privacy warning and stop rules](../../../scripts/harness-capture/README.md):

```sh
python3 scripts/harness-capture/opencode.py
```

Use throwaway data, wait for readiness, perform the prompt/approve/deny/error/Esc checklist, observe the initial session and **switch to another session TWICE** (three observations), pausing **at least three seconds at each**. Exit normally for owned cleanup. Stop at login/upgrade/trust/global-configuration/auth gates; do not weaken authentication or binding. Return **only the printed capture directory path and blocked step/gate names**. Keep `raw/`, responses, streams, IDs, prompts, accounts and tokens private; do not paste or commit them. A rerun or green automated suite is **not** an automatic human PASS.

## Round 5 — final bounded review fix and unresolved evidence

Base **`17daac0e803c5ee9a7e74117aca4a987a638790c`**, `feat/ui-shell`, 2026-10-21. This item changes only the Host termination guards, adds a separate real-PTY EOF regression suite, and reconciles README/this report. The existing **14 PTY tests are byte-unchanged**. No protected UI, Host/Client, Client tests, protocol, spec, plan, handoff or dependency was edited. Original human run-1 text/table/acknowledgment remains byte-identical. Author self-review only; no subagents, app launch, real harness/session/capture, global-file access or probe work.

### P1 — read EOF is not owned-child exit

Pinned `LocalProcess.pipelineDidReachEOF` invalidates `childfd` before closing the read endpoint, independently of its reap-locked child ownership. Both Host termination guards incorrectly treated `childfd < 0` as child death: public safe TERM was skipped, the session became terminating, repeat requests were ignored, and finish retained an owner waiting on a still-running child.

The bounded fix uses public `process.running` rather than primary `childfd` for starting safe `LocalProcess.terminate()` and using the **already accepted, owned CLOEXEC duplicate**. Acquisition identity revalidation remains intact. No PID/group snapshot, guessed exit or early descriptor close was added. The 250-ms HUP / 3-second KILL schedule remains; actual post-reap delivery cancels the queue-owned timer, closes the duplicate and releases pending ownership.

The new child ignores HUP, waits until the Host has acquired its duplicate, redirects **all three standard descriptors to `/dev/null`**, and execs **`/bin/sleep 100`**. A test-owned **8-second alarm surviving exec** bounds cleanup on failure; it is not an ending implementation or a passing deadline. Before each termination the real state is **`childfd == -1`, `running == true`, session running, owned duplicate open**.

| Fresh real EOF scenario | Actual result |
| --- | --- |
| Pre-fix safe TERM / owner release | Both fail their 1-second deadline; real callback/resource release only around 8.02 s |
| Post-fix TERM-responsive child, repeated terminate | PASS; **6.363500 ms** targeted, **5.257959 ms** full DEFAULT |
| Post-fix TERM-responsive child, release owner after finish | PASS; weak owner nil after actual callback, **6.335084 ms** targeted, **6.141125 ms** full DEFAULT |
| HUP/TERM-ignoring child | **FAIL remains**: at **4.001530750 s**, child running, primary FD -1, owned duplicate retained; diagnostic `TIOCSIG(SIGKILL)` on that duplicate returns **0**, cleared `errno` remains **0**, Host `terminationError == nil` |
| Cleanup of that failed case | Real post-reap callback/resource release at **8.018002375 s** from launch, consistent with the fixture's alarm, not the required 3-second KILL ending; state then releases, no fabricated callback |

**Needs a decision — P1 EOF forced ending:** the approved endpoint mechanism is insufficient for this reproduced state even though the kernel reports ioctl success. A zero return is not proof that the still-running child received a signal. No actual kernel error is invented. The closest safe available behavior is public owned-child TERM plus observed waiting (with the existing approved PTY attempts); **this is not approval of a weaker ending guarantee**. A real unbounded TERM-ignoring child may keep teardown ownership/timer/descriptor pending indefinitely. Minimum escalation: a design-owner decision on a supported safe owned-child forced-ending mechanism/API, or an explicit guarantee change. Neither is implemented or silently selected here; the strict regression stays failing, without skip/known-issue waiver.

### P2 — protected UI opacity-only palette gap (static, not repaired)

Source trace at this pin: `TerminalContainerView.apply` lines 169–180 calls `terminal.backgroundOpacity` for an opacity-only change. SwiftTerm's `backgroundOpacity` setter (`MacTerminalView` 1286–1294) calls `nativeBackgroundColor`; its locked setter (1190–1199) writes `terminal.backgroundColor`, even with unchanged RGB. `Terminal.backgroundColor.didSet` (920–931) rebuilds the palette for non-xterm strategy. The display view uses the default **base16Lab** strategy; `rebuildAnsiPalette` (1188–1196) replaces **all 256 active entries**, including program ANSI and index **200** overrides. The canonical Host's identical appearance is a no-op and need not emit any repairing presentation bytes.

**Needs a decision — P2 protected UI remedy:** owner-reported `7db8883` refresh/alpha observations remain valid at their observed scope, not proof against this newly traced path. No UI edit or runtime UI verification was authorized/performed. Minimum escalation: protected UI owner chooses and implements a supported correction, then validates an **already attached** real view after Host-generated colors/program overrides have arrived. Regression expectation: set distinct program ANSI and index-200 colors and differing dynamic defaults; change **only opacity** while Host appearance remains identical; drain queued native FG/BG/color callbacks and the main actor/render queue; send **no further program output or repairing Host frame**; verify all 256 palette values, RGB defaults, cells/attributes and modes remain equal to the canonical screen, only alpha changes, and the display emits no replies. Cover callbacks queued both before and after refresh; retain the single-alpha cells/padding and opaque sidebar/header expectation. A headless convergence test or a later full resync is not this attached-view regression.

### Fresh validation and current gate

All test/build/validation invocations used **600000 ms** tool budgets; subprocess output was captured in full with real exit status and path sanitization. Full DEFAULT means bare `swift test`, no filtering/serial/skip/retry substitute. Complete local logs/report/checksums: `.superpowers/sdd/2026-10-19-phase-0-1-terminal-core-and-status/round5-final-fix-*`; report `round5-final-fix-report.md`, shared `round5-progress.md`.

| Command | Actual result | Log suffix |
| --- | --- | --- |
| New EOF suite before production edit | **RED**, 2 test functions / 3 cases, 5 issues, 24.057 s | `red.log` |
| New EOF suite after minimal fix | Safe TERM/owner release GREEN; ignored-TERM case still RED, 2 issues, 8.041 s | `eof-after-fix.log` |
| Existing `swift test --filter PTYTerminationTests` | PASS **14/14**, 13.023 s; unchanged source | `existing-pty.log` |
| `swift build` | PASS, 0.33 s | `build.log` |
| Full DEFAULT `swift test` | **FAIL**, **283 tests / 33 suites**, **282 passed / 1 failed**, **2 issues**, 94.065 s; only failing function `readEOFStillRequiresPTYKILLForTERMAndHUPIgnoringChild` | `test.log` |
| `swift build --product MuxHavenMac` | PASS, 0.69 s; not launched | `mac-product.log` |
| `swift build --product muxhaven-hook` | PASS, 0.10 s | `hook-product.log` |
| Separate `swift test --filter BudgetTests` | Parent/isolated child PASS, **5,980,736 → 27,820,632**, delta **21,839,896 / 67,108,864 bytes** | `budget-isolated.log` |
| Exact Task 8 Step 4 read-only Docker source-copy `swift build --build-tests -j 2` | PASS compile/link, **64.00 s build / 66.567715 s elapsed**; **zero Linux runtime tests** | `linux-build.log` |
| Separate safe-TERM EOF selection | PASS, 1 function / 2 cases, 0.040 s | `safe-term-green.log` |

The full suite also passes the original 14 PTY tests (13.306 s), canonical appearance/convergence, strict ingress **9/9 EOF**, stop **15.180750 ms**, and styled lag **1 frame / 1 snapshot / 6,750,436 bytes**. The controlled budget isolation child exit 1 is expected regression evidence, unlike the actual EOF test failure. No Python kit check was triggered (kit untouched); no release timing or UI/provider/Linux-runtime claim is added.

**Current automated result is FAIL, not the earlier 281-test PASS generalized to this new scenario. Two new Needs-a-decision items (P1 runtime mechanism and P2 protected UI) remain open.** Existing Linux forced-ending parity and OpenCode selected-session authority/evidence boundaries remain unchanged, as do human reruns **H01, H02, H05, H06, H14, N08, N09 + C3** and separate whole-round independent review. **Human run 1 FAIL / overall BLOCKED** remains; this is a partial safe fix with an explicit blocker, not completion or weaker-guarantee acceptance.

## Round 6 — W3 acceptance evidence reconciliation

### Scope, provenance and supersession

Documentation-only W3 starts at clean `e17ed40` on `feat/ui-shell`. The complete pre-existing body from **Environment through the end of the round-5 final-fix appendix**, including the entire human run-1 table and R-a–R-e acknowledgment, is byte-preserved. Only the current overview is reconciled above; this appendix supersedes historical current-status statements without rewriting failed evidence. The round-5 EOF mechanism failure and protected-UI opacity/palette P2 are **resolved at the scope below**, not current unresolved owner decisions. Human run 1 remains **FAIL / overall BLOCKED**.

Canonical local sources (ignored, not portable committed evidence) are `.superpowers/sdd/2026-10-19-phase-0-1-terminal-core-and-status/round6-W1-report.md`, `round6-W2-report.md`, `round6-task-review.md`, `round6-progress.md` and the shared historical `progress.md`. W3 read those records, the approved Task 10f/handoff §20/spec §4 and actual design-owner commit `583a973`. Prior runtime results below are **attributed to W1/W2 reports**, not rerun or independently observed by this executor. No app, UI observation, real Claude Code/Codex/OpenCode (including help/version), capture entry point, harness capture, private capture or global/startup configuration operation was executed by W3.

### W1/W2 — final ending, actual child ending and final presentation

W1 **`22576dc`** retains safe owned-child TERM and the macOS owned-master HUP immediately/every **250 ms**, then KILL every 250 ms after **3 s**. At the first timer tick at/after **3.5 s**, it sets **`killEscalationDelay = 0.25`**, releases `LocalProcess`, closes the owned master/cancels the timer and breaks pending teardown self-retention. A retained record becomes **`.exited(code: nil)`** and current attachments finish. SwiftTerm's supported deinitializer hands signaling to its reap-locked child reaper: TERM, KILL after **0.25 s**, and background reap. The Host never signals a PID or process-group snapshot. Normal callback exits retain their status/drain behavior; detached descendants that ignore SIGHUP and have left the terminal are outside this ending guarantee.

**Record exit, dependency release, actual child ending and completed reap are distinct.** W1's weak-reference/resource checks alone did not prove child death. W2 **`e17ed40`** keeps both retained-record and owner-release cases, requires end observation **3.5 ≤ elapsed < 4.1 s**, and independently proves direct-child ending through a private, child-held exclusive **flock**. The exec-based sleep holds that descriptor without voluntarily unlocking/closing it; contention is verified before termination and at **2.75 s**, after actual PTY read EOF while the child is still running. The test must acquire the lock within **1 s after record/owner end**. This proves child ending, **not observed waitpid/reap completion**. The **8 s alarm is failure cleanup only**, never passing evidence. Other termination tests remain, without skips or weaker assertions.

| Attributed W2 final run / case | Record or owner end | Lock acquired after end | Total ending-to-lock |
| --- | ---: | ---: | ---: |
| Focused, retained record | **3.503511417 s** | **0.260463125 s** | **3.763974542 s** |
| Focused, owner released | **3.505709792 s** | **0.255002875 s** | **3.760712667 s** |
| Bare default suite, retained record | **3.501298458 s** | **0.255116917 s** | **3.756415375 s** |
| Bare default suite, owner released | **3.502382125 s** | **0.255715041 s** | **3.758097166 s** |

W2's real liveness mutation changed only the final KILL delay from **0.25 to 10 s**, preserving record exit and actual dependency release. Both cases failed specifically on **`childStillHoldsLock`**, including the repeat with the final descriptor fixture; the mutation was restored before final checks. Thus status-only false success is detected by the owned channel. Descriptor accounting uses a test-owned CLOEXEC PTY identity reservation, not PID lookup or signal authority; successful cleanup occurs around 3.8 s from launch, before the alarm.

**Separate W1 review finding, corrected in W2:** ordinary incremental encoding suppresses output during DEC synchronized output, so finishing attachments could lose already-received canonical data. Only the final handoff now calls **`encode(forceFullResync: true)` before `finishAttachments()`**. The real final-timer regression first consumes the initial frame, injects styled text/mode/cursor data through the canonical handler at **3.25 s**, drains actual attachment updates to completion and checks replica convergence while synchronization remains active. Its pre-fix RED had **three issues** (missing text, mode and cursor); the corrected test is GREEN. It does not claim new bytes arrived through the closed PTY, reattach or repair after stream completion. Scheduled/default encoding and normal callback exits are unchanged.

### Design-owner P2 resolution — exclusively attributed screenshot evidence

**Design-agent commit `583a973`, handoff §20 I2 and Task 10f W3:** the actual commit configures the Mac display's `TerminalOptions` with **`ansi256PaletteStrategy: .xterm`**. The client no longer derives palette entries when default colors/opacity change; the **Host sends all 256 entries**. This resolves the round-5 opacity-only palette gap, distinct from the final-canonical-frame review finding above and from the accepted Host policy that genuine color-profile changes reset program palette overrides.

**The following window-screenshot observations belong exclusively to the design agent, recorded in Task 10f W3, not this executor:** a program-set palette color stayed red after an opacity-only change, **3640 → 3646 red pixels**; before the fix it was lost, **3646 → 6**. Alpha changed **243 → 204 with RGB unchanged**; the **sidebar and header stayed opaque**. W3 ran no UI observation or screenshot capture and makes no claim of executing every earlier attached-view/backing-path regression expectation. These owner observations do not fill any human H/N row or pass H01/H05.

### Attributed automated validation and task review

The following are existing **W2 final-source** results from its report, not fresh W3 checks. W1's earlier final bare run was **283 tests / 33 suites GREEN**; W2's added final-presentation regression makes the final count **284 / 33**. Historical round-5 **283 / 33, one failed / two issues** remains recorded above, not waived or relabeled.

| W2 command | Recorded actual result | Canonical local log |
| --- | --- | --- |
| Focused EOF/PTY/lifecycle/encoder/ordinary sync-watchdog filter | Exit 0; **49 tests / 5 suites**, **13.214 s** | `round6-W2-focused-verified.log` |
| `swift build` | Exit 0; **0.32 s** | `round6-W2-build-final.log` |
| Bare default `swift test` | Exit 0; **284 tests / 33 suites**, zero failures/known issues, **90.936 s** | `round6-W2-test-final.log` |
| `swift build --product MuxHavenMac` | Exit 0; build only, no app execution | `round6-W2-mac-product-final.log` |
| `swift build --product muxhaven-hook` | Exit 0; build only | `round6-W2-hook-product-final.log` |
| Separate `swift test --filter BudgetTests` | Exit 0; **1 test / 1 suite**, isolated delta **21,790,720 / 67,108,864 bytes** | `round6-W2-budget-isolated-final.log` |
| Exact plan Task 8 Step 4 Docker source-copy `swift build --build-tests -j 2` | Exit 0; **63.31 s** compile/link including tests; **zero Linux runtime tests** | `round6-W2-linux-build-final.log` |

Linux's absent public Glibc **TIOCSIG / ENOTSUP applies to the initial PTY signal stages only**. W1's platform-independent timer reaches the same 3.5 s dependency-release/reaper mechanism on Linux; the approved final stage covers that mechanism gap without a new ioctl bridge or Host PID fallback. **Only Linux compile/link was verified, not runtime ending or parity.** The old no-final-stage Linux limitation is historical; runtime behavior remains unverified. No Host/test/manifest change in W3 newly triggers a Linux check, and none was run here.

`round6-task-review.md` is the controller's attributed record of independent read-only reviewer returns, **not a reviewer-authored standalone artifact or new runtime observation**. It records W1-with-W2-correction and W2 **spec compliance PASS / quality PASS**, with the final-presentation finding addressed and no material in-scope issue. The reviewer inspected recorded checks but reran none. This task-level closure does not replace the pending **whole-round independent review of `51d9cff..HEAD` or controller final independent verification**.

W3 itself ran documentation byte-integrity, local Markdown-link, added-text privacy/scope and whitespace checks, plus Git diff/index/status inspections; full outputs and exact checks are retained in ignored `round6-W3-*` artifacts. It ran **no Swift build/test, product, budget, Linux, release-profile, Python capture-kit, UI or provider check**. AGENTS/CONTRIBUTING require build/test for Swift/behavior changes; this docs-only item uses explicitly attributed W2 evidence, with controller final checks still pending. This is author documentation self-checking, not independent review or acceptance.

### Remaining gates / Needs a decision

1. **Human acceptance unchanged:** rerun **H01, H02, H05, H06, H14, N08, N09 + C3**. Use the real Host and the [existing exact rerun/capture instructions](#remaining-gates-and-exact-user-reruns); press **`i` before typing `123`** in H02. Preserve the original run-1 results and supplied R-a–R-e acknowledgment; neither owner observations nor automated GREEN turn them into final acceptance.
2. **OpenCode evidence/authority still missing:** new user-operated capture, authoritative TUI-selected-session/switch identity and observed status-response/reconnect-resync semantics remain required. List IDs, idle/missing status entries and disconnection cannot establish selection or success. No harness capture was executed by W3, and no adapter/status/resync capability is inferred. Phase 2 status/attention UI and integration remain planned.
3. **Controller final gates pending:** full build, bare default suite, both products, separate isolated budget, applicable Linux compile/link and one independent whole-round review after `51d9cff`; none is claimed as a fresh final W3 or controller pass. Linux runtime and human/provider compatibility remain unverified.
4. **No new W3 design decision:** round-5 P1 ending and opacity/palette P2 are no longer unresolved mechanism/owner gates. Unknown final status, background reap, detached descendants, bounded output loss, genuine profile-change palette reset and unsupported pinned OSC 110/111 remain explicit limitations, not newly accepted exceptions.

**Outcome: W3 records the approved round-6 resolutions and actual attributed evidence; human run 1 FAIL / overall BLOCKED remains. No final human acceptance, independent whole-round approval or fresh controller verification is asserted.**

## Round 6 — subsequent final evidence and review blocker

### Documentation checkpoint and attribution

This separate docs-only post-review checkpoint starts at **`ae8c1484b7146114deea6d0fcab3a96bc1a27f1d`**, `feat/ui-shell`, under the controller's standing authority recorded in `round6-progress.md`. W1, W2 and W3 each retain their original single commit; no amend. The entire existing historical body from **Environment through the original W3 appendix**, including the human run-1 table and R-a–R-e acknowledgment, is byte-preserved; only the current overview above is adjusted. No design, production/test, protected UI/Client, protocol, dependency, spec, plan or handoff change is made.

Canonical ignored sources: `.superpowers/sdd/2026-10-19-phase-0-1-terminal-core-and-status/round6-final-validation-report.md`, `round6-final-review.md` and the final ruling in `round6-progress.md`. The review file is the **controller's attributed integration of the actual independent reviewer return**, not a reviewer-authored persisted report or runtime reproduction. The controller verified all **14 validation-artifact checksum entries**. Results below are attributed to that independent validator at the exact revision, **not fresh Swift calls by this checkpoint**. This checkpoint runs documentation integrity/link/privacy/whitespace and Git checks only; no application, harness/help/version/capture entry, private capture, global/startup configuration, probe-worktree or subagent operation.

### Independent final automated evidence at `ae8c148`

| Independent validator command | Recorded result |
| --- | --- |
| `swift build` | PASS, **0.31 s** |
| Bare default `swift test` | PASS, **284 tests / 33 suites**, **90.941 s**, zero failures/known issues/skips |
| `swift build --product MuxHavenMac`; `swift build --product muxhaven-hook` | Both PASS, **0.31 / 0.10 s**; no app execution |
| Separate `swift test --filter BudgetTests` | PASS, **1 / 1**, isolated child **5,964,352 → 27,722,304**, delta **21,757,952 / 67,108,864 bytes**; not a whole-Host/peak bound |
| Exact plan Task 8 Step 4 read-only Docker source-copy `swift build --build-tests -j 2` | PASS compile/link, **61.62 s**; **zero Linux runtime tests** |
| `swift test --filter 'PTYReadEOFTerminationTests\|PTYTerminationTests'` | PASS, **17 tests / 2 suites**, **13.130 s**, including all old **14** PTY tests, unchanged |

The focused and bare strict EOF cases observe record/owner end at **3.500469250–3.507189083 s** (required **3.5 ≤ elapsed < 4.1 s**) and independently acquire the child-held contended flock **0.254373875–0.260530875 s later** (required **<1 s after end**). This proves **actual direct-child ending**, not merely record exit/object release and **not Host-observed reap completion**. The eight-second alarm is failure cleanup only. Final synchronized-output attachment convergence passes in both runs: canonical full resync precedes stream finish, with no reattach or later repairing frame. Unknown final status, asynchronous background reap, detached descendants outside the terminal, bounded output loss, genuine profile-change palette reset and unsupported pinned OSC 110/111 remain limitations. Linux ending/runtime parity remains unverified.

### Whole-round review — REQUEST CHANGES, protected UI finding unresolved

The independent reviewer covered **`51d9cff..ae8c148`**, including design-owner `583a973` and W1–W3. **W1/W2 PASS; W3 provenance/scope/historical preservation PASS; overall specification compliance and quality REQUEST CHANGES.** Passing automated validation does not resolve the protected appearance finding.

**Static causal trace only, not a runtime reproduction:** `TerminalContainerView.apply` (`TerminalAttachmentView.swift:171–177`) changes opacity through SwiftTerm's `backgroundOpacity`. That setter uses asynchronously maintained native background cache A and writes RGB back into the display model. A Host frame can already have changed the model to B while native callback B remains queued; opacity refresh then writes cached A, queuing A. Callbacks drain B then A, leaving display RGB A against canonical Host B. An identical Host appearance is a no-op, so no repairing Host frame need arrive. The controller separately confirmed the source chain, including unconditional main-queue dispatch; neither reviewer nor controller ran a UI reproduction.

The **`.xterm` palette-regeneration correction remains valid**: all 256 palette entries can stay correct while the default background RGB diverges. The design owner's original screenshot provenance and measurements (**3640 → 3646 red pixels**, pre-fix **3646 → 6**; alpha **243 → 204**, RGB unchanged; opaque sidebar/header) are unchanged and exclusively attributed to the owner. They do **not** establish preservation for the queued-callback interleaving. No protected UI code or tests are edited here, and no broad alpha/RGB convergence PASS is claimed.

### Needs a decision / remaining gates

1. **Protected UI owner correction and verification:** settle/fix the queued background-callback/opacity RGB ordering finding, retaining `.xterm`, then verify an **already attached view with the Host background callback queued**. Drain native callbacks and the main/render queue with **no further program output or extra repairing Host frame**; require canonical RGB/defaults and all-256-palette convergence, alpha-only change, retained cells/attributes/modes and no client replies. Existing single-alpha cells/padding and opaque sidebar/header expectations remain. This records the review's owner action, not a new mechanism or executor implementation approval.
2. **Closest safe alternative is evidence narrowing only:** describe the owner's opacity observations at settled-callback scope, not as a guarantee for pending callbacks. This does **not** approve a weaker product guarantee, waive the material finding or fabricate owner/reviewer approval.
3. **Human acceptance unchanged:** **FAIL in run 1 / BLOCKED overall**, with **H01, H02, H05, H06, H14, N08, N09 + C3** still required under the [exact existing rerun/private send-back instructions](#remaining-gates-and-exact-user-reruns). The original run-1 table and supplied R-a–R-e acknowledgment remain intact, not final acceptance.
4. **OpenCode evidence/authority unchanged:** user-operated C3, authoritative TUI-selected-session/switch identity and observed status-response/reconnect-resync semantics remain missing; no list ID, idle/missing status or disconnection supplies selection or success. No adapter/status/resync or Phase 2 integration claim is added.

**Outcome: independent final automated validation is PASS at the exact pre-checkpoint revision; independent whole-round review is REQUEST CHANGES for the unresolved protected-UI finding. This documentation checkpoint neither fixes nor waives it. No fresh Swift/UI/provider validation or human acceptance is asserted.**

## Design-agent resolution of the round-6 review finding — 2026-10-21

The round-6 review found that an opacity change on an attached view could write SwiftTerm's cached default background back over a color the Host's stream had just set (the view's color callback is queued on the main queue). Resolved by not changing font or opacity on an attached view at all: the session page keys the terminal view on the profile's font and opacity, so a change recreates the view, which sets its colors before its first frame, reattaches and receives a full resynchronization. Only the selection color, which affects drawing alone, changes on an attached view.

Checked with the real Host and window-only screenshots (window in front): a program set the default background (OSC 11) to green and palette entry 200 to red and drew a red block; the live view showed the program's green with alpha 243 and 3646 red pixels; after an opacity change to 0.8 the view was recreated (new container), showed the same green with alpha 204, the same 3646 red pixels, the earlier output and the prompt, and the process kept running. One earlier capture showed a blank view while the window was covered by other windows; the identical sequence rendered correctly with the window in front and the Host's full-resynchronization bytes were correct, so it is recorded as a capture artifact of an occluded window, not a product result. `swift test`: 284 tests in 33 suites, no failures.

## Acceptance run 2 (reruns) — 2026-10-21, `9a57d22`

At the user's request the reruns were performed by an automated agent (Codex) driving the real app with keyboard and mouse events and window screenshots, not by the user in person. Its results never reached the acceptance page's store (that view was not connected), so they are transcribed here from the user's paste. Run-1 results, risk acknowledgments R-a to R-e and the signer name in the store are unchanged.

| ID | Result | Evidence |
| --- | --- | --- |
| H01 | PASS (automated) | Initial grid 128 × 34 with no window resize; Meslo Nerd Font icons and the right prompt correct; Tab, history, Ctrl-R, Ctrl-A/E and Ctrl-C checked; Dracula background read as RGB 84/84/84, screenshot alpha 243/255. Typing through AppleScript strings dropped digits and punctuation; physical key codes worked (an automation limitation). |
| H02 | PASS (automated) | `i`, three edited lines, `:wq` from Normal mode; file content checked; shell output restored after exit. |
| H05 | PASS (automated) | New shell with ⌘T, no resize, Claude Code started in a fresh temporary directory: its trust prompt was complete on the first screen; "No, exit" chosen, no prompt sent. |
| H06 | PASS (automated, limited) | Codex started through the capture launcher in its temporary directory: layout, input and an answer correct; `/quit` exited. |
| H14 | PASS (automated) | ⌘A and ⌘C into TextEdit, on screen and after scrolling into history: CJK, emoji (ZWJ, flags, variation selectors) and combining accents identical; a 300-digit line complete; the known limitation (2 extra newlines at soft wraps) observed. Mouse-drag selection not separately checked. |
| N08 | PASS (automated) | "End session…" on a `sleep 300` session: Cancel kept it running; confirming ended it within 4 s (exit code 1); the other five sessions kept running; no lasting "Ending…". |
| N09 | PASS (automated) | The Ended section's context menu removed only that record; running sessions offer no such action. The checklist called it "忽略", the app's Chinese label is "清除" (a checklist wording error, not an app defect). |
| C3 | PARTIAL | OpenCode: a question, a failing command, Esc (interrupted), two session switches of more than 3 s each and a normal exit, about 8 minutes. Native permission approve and deny were not produced: the user's OpenCode configuration already allows the test commands. The invalid-model error was not repeated (run 1 has it). Three SSE streams exited 0; list polling partly reached its 8 MiB cap; no documented GET endpoint names the TUI's selected session. |

The agent's own report and 17 window screenshots are kept in a local evidence folder outside the repository (with a separate limited Codex capture used for H06, which does not replace C2). The design agent checked two of them against the claims: H05 shows Claude Code's trust prompt complete on the first screen of an unresized window; N08 shows the foreground `sleep 300` ended by `hangup`, the shell ended next and the header reading "已结束（退出码 1）", the two-step SIGHUP sequence spec §4 expects. The agent's report states it could not sign for the user; the user's decision below is that signature.

With these, every G1-R human case has a PASS result: run 1 for the cases not rerun, run 2 for the reruns. The gate outcome is recorded in the next section.

## G1-R outcome — PASS WITH ACCEPTED RISK

Decided by the user (Hao) in conversation on 2026-10-21, after reviewing run 1 and run 2. This confirmation is the written acknowledgment for spec §6.

- Every spec §7 case passes: #1–#5 by the automated evidence above; #6 by run 1 (observed by the user) and run 2 (reruns of H01, H02, H05, H06, H14, N08 and N09 by an automated agent driving the real app, accepted by the user as such).
- Accepted risks, acknowledged in the acceptance page on 2026-10-20 and confirmed on 2026-10-21: R-a no per-allocation memory admission; R-b the fixed 65 MiB APC limit; R-c Sixel decoding; R-d output after exit is delivered for at most the final drain time; R-e copying wrapped history inserts newlines. Each keeps the impact, mitigation and revisit trigger recorded in this report and in spec §5.
- Not part of G1-R and still open: harness status evidence (OpenCode native permission prompts and the TUI's selected session), Phase 2 status UI.
