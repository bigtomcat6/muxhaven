# libvterm Input Sub-probe Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Answer the approved byte-preserving input-adapter question with an honest narrow PASS, FAIL or BLOCKED result, not a G1 pass.

**Architecture:** One standalone C diagnostic, immutable synthetic fixtures and small in-memory checks in the existing isolated worktree. Public libvterm APIs are the only emulator boundary; a one-byte feeder changes call boundaries, never input bytes. Harness self-tests validate reporting independently of whether the pinned candidate succeeds.

**Tech Stack:** Existing macOS C compiler, C99, unmodified neovim/libvterm `934bc2fbf21800ac3458a499df8820ca5fb45fd3` (MIT); no new dependencies.

**Spec:** [Approved bounded recovery question and acceptance](../specs/2026-10-16-g1-recovery-proposal.md) §§3B,5; §6 remains future G1 work.

**Status:** Implementation plan pending user review; no execution authorized or performed. Preserve the selected implementer + independent-review method.

## Global Constraints

- Work only in the existing host-compatibility worktree, under new `Probes/LibvtermInputSubprobe`; preserve `Probes/HostCompatibility`, prior evidence and candidate checkouts.
- No product/root-manifest changes, library patches/upgrades, private headers, UTF-8 re-encoding, inserted VT, replay, arbitrary input/commands, user shell/config, or real sessions.
- No PTY, AppKit, subprocess supervisor, Process/Pipe/kill, socket, service or installation. Shell compilation/invocation of this single diagnostic is allowed only after plan review authorizes execution.
- Exclude known CSI overflow, allocator exhaustion, hostile stress, resource-budget and lifecycle experiments. Default small allocations are not a 64 MiB enforcement claim.
- Keep 512-column/256-row/2,000-history-line caps, 64 MiB aggregate canonical/parser and separate 64 MiB snapshot requirements unchanged and **unproved**; use only fresh 80×24 fixtures here.
- First verified mandatory adapter mismatch is a valid narrow FAIL: record its counterexample and unrun cases, stop, never repair the library or weaken expected values to force green.
- English, fixture-only evidence; no personal paths/environment dumps, credentials or real transcripts. No staging, commits or pushes absent a later explicit request.
- No broad cleanup or recursive deletion; free in-memory terminals, retain disclosed run-owned artifacts by default. Uncertain provenance/permissions means BLOCKED, not replacement/removal of existing paths.

## Review Focus

1. **RF1:** Split Unicode and empty feeds must preserve ordered bytes exactly once and cover all partitions → `test_feeder_and_partitions` / `unicode`.
2. **RF2:** Single-byte calls fragment OSC/ST, styles and alternate transitions → `test_controls_style_osc_charset` / `controls`.
3. **RF3:** Encoded input must not be counted as a device reply or replied twice → `test_modes_and_reply_drain` / `modes-replies`.
4. **RF4:** ASCII after reset can hide stale separate UTF-8 state → `test_malformed_and_reset_isolation` / `reset`, `malformed`.
5. **RF5:** Green harness tests, missing cases or a known FAIL plus unrun cases must not become PASS → `test_verdict_and_fail_fast` / harness self-tests.

---

## Source/build basis and file map

Official source: https://github.com/neovim/libvterm/tree/934bc2fbf21800ac3458a499df8820ca5fb45fd3 ; retain its `LICENSE` MIT notice.

Inspected upstream `Makefile:11,26,54–69` uses C99, `-Wall -Wpedantic`, all `src/*.c`, and encoding include prerequisites. Its Darwin wrapper uses glibtool; do **not** install it or invoke `make install`.

Use the direct compiler command below, mechanically adapting that source list/flags, not claiming it is an upstream documented standalone command. All three required `.inc` files are tracked at this pin; absent/mismatched files block rather than regenerate or edit third-party files.

API evidence: `include/vterm.h:338–375,538–581,606`; `screen.c:190–191,989–1024` exposes a continuation sentinel via public cells; `state.c:312–320,2100–2165` explains decoder selection/reset risk; `encoding.c:48–56` grounds the approved malformed fixture.

**Files touched today:** this plan and the recovery proposal's approval wording only. All following paths are **future**, relative to the isolated worktree:
- Create `Probes/LibvtermInputSubprobe/input_subprobe.c`: fixtures, adapter, callbacks, assertions, self-tests and two-mode entrypoint in one file; no shared framework/header/package.
- Create `Probes/LibvtermInputSubprobe/REPORT.md`: one sanitized evidence/decision report, including source/build preflight or BLOCKED reason.
- Derived only: `Probes/LibvtermInputSubprobe/build/input-subprobe` and `build/diagnostic.txt`; never overwrite the old Swift probe/results.

### Task 1: Build and independently review the bounded diagnostic

**Interfaces (all local to `input_subprobe.c`):**
- `CaseStatus = { UNRUN, PASS, FAIL, BLOCKED }`; fixed mandatory order/IDs: `unicode`, `controls`, `modes-replies`, `reset`, `malformed`.
- `Trace`: fixed 128-byte fixture-only byte array, length/call count and overflow flag; `Probe`: owned `VTerm*`, `VTermState*`, `VTermScreen*`, Trace, fixed 256-byte output queue, 32-byte title accumulator and completion/alternate/overflow flags; checked capacities, no silent truncation.
- `Observation`: independently owned `VTermScreenCell cells[24][80]`, `VTermPos cursor`, `uint8_t output[256]` and output length; contains values only, never live terminal/decoder pointers.
- `typedef size_t (*ByteWriter)(void *ctx, const uint8_t *bytes, size_t len);`
- `static bool feed_one_byte(ByteWriter write, void *ctx, Trace *trace, const uint8_t *bytes, size_t len);` calls writer once per byte with length 1, verifies consumed length 1; zero bytes means no calls. Fixed trace storage is evidence, not a raw-output log.
- `static bool init_probe(Probe *p); static void dispose_probe(Probe *p);` construct/zero independent ownership; initialize 24 rows/80 cols, set UTF-8 before obtaining/resetting screen, install screen/output callbacks, enable alternate screen, then `vterm_screen_reset(screen,1)`; free with `vterm_free` on every return path.
- `static size_t drain_output(Probe *p, uint8_t out[256]);` copies/clears only the captured output queue; callback never feeds bytes back. Overflow is a recorded harness BLOCKED condition.
- `static bool observe_probe(const Probe *p, Observation *out);` zero/collect each public cell, current cursor and full undrained output into caller-owned observation values.
- `static bool equal_final_state(const Observation *a, const Observation *b);` compares all cells semantically (codepoints through NUL/continuation sentinel, width, attribute fields, color tags/values), cursor and output; no struct-padding `memcmp` or private state access. This pure comparator is testable without constructing libvterm.
- `static CaseStatus finish_case(size_t index, CaseStatus outcome, size_t completed);` uses immutable required counts `{65,10,2,2,2}`: FAIL stays FAIL; PASS requires the exact count and all checkpoints checked, otherwise BLOCKED. Keep five completed-variant counters for the final report, initialized to zero.
- `static CaseStatus candidate_case(size_t index); static int run_suite(CaseStatus (*run)(size_t), CaseStatus status[5]);` initialize every status UNRUN, execute in fixed order, flush each observation, stop on FAIL/BLOCKED and print all five statuses.
- `static int overall_exit(const CaseStatus status[5]);` any verified FAIL → 1 even with UNRUN/BLOCKED; otherwise any non-PASS/invalid value → 2; exactly five PASS → 0. Only candidate-mode output may label this **NARROW_PASS, G1_BLOCKED**.
- Named tests: `static bool test_feeder_and_partitions(void); static bool test_verdict_and_fail_fast(void); static bool test_observation_comparator(void);` are pure harness self-tests.
- Candidate checks: `static CaseStatus test_unicode(void); static CaseStatus test_controls_style_osc_charset(void); static CaseStatus test_modes_and_reply_drain(void); static CaseStatus test_malformed_and_reset_isolation(bool reset_case);` the last dispatches reset for true, malformed for false.
- `main`: only no-argument candidate run or `--self-test`; unknown arguments → 2. Self-tests never construct a candidate and print only `HARNESS_SELFTEST_PASS` on success (exit 0), never NARROW_PASS. Candidate checks return evidence/status, not aborting C assertions.

**Fixture assertions (zero-based cursors; every variant starts fresh):**

Define immutable literal byte arrays; do not parse runtime escape notation or rely on C hex escapes that can absorb following hex characters. The table's ESC means byte `1B`, BEL means `07`, and ESC-backslash means `1B 5C`.

| Case / check | Exact fixture and required observation |
| --- | --- |
| `unicode` / RF1 | Bytes `41 E7 95 8C 65 CC 81`; outer chunks `[41,E7] [95,8C,65] [CC] [81]`, then all 64 boundary masks across six gaps. Each byte trace equals input once; cells A width1, U+754C width2, continuation, e+U+0301 width1 (or NFC U+00E9); cursor `(row0,col4)`, no output. |
| `controls` / RF2 | `ESC[2J ESC[H MAIN` → MAIN/cursor4; `ESC[?1049h ESC[H ALT` → active ALT/cursor3; `ESC[?1049l` → MAIN/cursor4, active primary. Spaces between these tokens are notation, not bytes. No inactive-buffer export claim. |
| `controls` / RF2 | Fresh `ESC[31mXESC[0m` → X width1, indexed foreground1, cursor1. Fresh `ESC]2;BEL_TITLE BEL` and `ESC]2;ST_TITLE ESC-backslash` → respective title exactly once through initial/final fragments; append Z → cell Z/cursor1, no output. Fresh bytes `1B 28 30 71 1B 28 42` → U+2500 width1/cursor1. |
| `modes-replies` / RF3 | Feed `ESC[?1h ESC[?2004h ESC[?1000h ESC[?1006h ESC[H ESC[6n` (no notation spaces): first drain `ESC[1;1R`, second drain empty. Then Up → `ESCOA`; paste xy → `ESC[200~xyESC[201~`; left-down at row0/col0 → `ESC[<0;1;1M`; drain each phase separately. |
| `reset` / RF4 | Independently initialize subject/reference identically. Subject gets `E7 1B 63 41 95 8C`, reference only `41 95 8C`; compare all final cells/cursor/full replies. Reference never receives E7 and shares/clones no terminal/decoder/queue storage. A-only prefix cannot pass. |
| `malformed` / RF4 | `E7 41` → U+FFFD then A, both width1, cursor `(0,2)`, no output; this is the approved fixture-specific oracle, not a universal replacement policy. |

For controls/modes, use whole outer feeds and outer one-byte feeds; explicitly split ST between ESC/backslash. For malformed/reset, use whole and byte-split outer feeds, keeping corresponding post-reset suffix boundaries identical in subject/reference. Adapter-internal calls remain one byte in every variant.

Required variant totals are `unicode=65` (original chunks plus 64 masks), `controls=10` (five subfixtures × two schedules), `modes-replies=2`, `reset=2`, `malformed=2`: 81 variants, five mandatory cases. The byte-split ST schedule provides the explicit ESC/backslash split; direct diagnostics do not count toward acceptance.

Continuation assertion: require the public raw `chars[0]==UINT32_MAX` at column2; normalize its width to 0 **only in comparison**, since pinned `get_cell` reports raw width1 there. Never infer continuation from text alone or alter backend cells.

Public encoders: `vterm_keyboard_key(...,VTERM_KEY_UP,VTERM_MOD_NONE)`, start-paste/unichar x/unichar y/end-paste, `vterm_mouse_move(...,0,0,VTERM_MOD_NONE)` then `vterm_mouse_button(...,1,true,VTERM_MOD_NONE)`; live encoder proof only, not restored mode snapshot proof.

- [ ] **Step 1 — Verify source and create only fresh probe-local space.** Set tool workdir to the existing isolated worktree; set `SRC="$PWD/.candidate-src/libvterm"` and `P="$PWD/Probes/LibvtermInputSubprobe"`. Inspect LICENSE, Makefile and cited APIs before compilation; record official URL/pin/license and clean-state evidence. Missing source/compiler/permissions → BLOCKED; no download/install fallback.

```sh
git -C "$SRC" rev-parse HEAD
git -C "$SRC" status --porcelain --untracked-files=all
git -C "$SRC" ls-files -- src/fullwidth.inc src/encoding/DECdrawing.inc src/encoding/uk.inc
command -v cc
cc --version
ls Probes
test ! -e "$P" && test ! -L "$P" && mkdir -m 700 "$P" && ls "$P" && mkdir -m 700 "$P/build"
```

Expect exact approved revision, empty status, three tracked includes and an existing compiler; verify readable files/safe nonsymlink worktree parents with read-only tools. Existing probe path is refused, not adopted. Record a preflight BLOCKED report in verified fresh space if possible; otherwise report in chat without writing into an uncertain location.

- [ ] **Step 2 — Add compile-ready harness tests before behavior.** In `input_subprobe.c`, add stub helpers and `--self-test` assertions: `test_feeder_and_partitions` uses a writer spy to check len1/ordered trace/exact counts, empty feeds, original partition lengths 2/3/1/1 and all 64 distinct masks. `test_verdict_and_fail_fast` checks all-UNRUN→2, partial-PASS→2, all-PASS→0, FAIL+UNRUN→1, BLOCKED+UNRUN→2; `finish_case(0,PASS,64)==BLOCKED`, `(0,PASS,65)==PASS`, `(0,FAIL,0)==FAIL` and corresponding incomplete counts for the other four IDs; injected fake runner fails first and later invocation count stays zero. No fake terminal result is presented as candidate evidence.

- [ ] **Step 3 — Compile and observe RED self-tests, not a toolchain failure.** Use the same build command for every later rebuild:

```sh
cc -std=c99 -Wall -Wpedantic -I"$SRC/include" "$SRC"/src/*.c "$P/input_subprobe.c" -o "$P/build/input-subprobe"
"$P/build/input-subprobe" --self-test
```

Expected RED: named harness assertion failure with nonzero exit from stub behavior. Compile/link/source errors are BLOCKED setup, not a successful red phase; do not run candidate mode yet.

- [ ] **Step 4 — Implement only feeder/reporting helpers; prove GREEN.** Use one local ByteWriter wrapper around public `vterm_input_write`; no pre-decoder. Complete fixed-status aggregation/fail-fast and bounded evidence capture. Rebuild and rerun `--self-test`; require every named self-test pass, exit 0 and label HARNESS_SELFTEST_PASS only.

- [ ] **Step 5 — Add candidate assertions and comparator tests before integration.** Implement the named RF1–RF4 candidate check functions from the table, returning BLOCKED while terminal setup is still stubbed. Add `test_observation_comparator`: independent synthetic Observation values compare equal initially and reject changed cells, width/style/color, cursor or reply bytes. Rebuild/rerun `--self-test` and observe RED on the stub comparator, not a backend run; keep references independently mutable.

- [ ] **Step 6 — Complete public-API integration.** Implement init/dispose, screen `settermprop` title-fragment/alternate observation and output callback; never replace the screen's internal state callbacks. Zero each public cell before reading, compare fields rather than padding, and keep both reset terminals alive independently through final comparison. Capture reset outputs from initialization through suffix without draining early. Do not bypass the single-byte feeder during candidate acceptance checks; `candidate_case` must finalize through `finish_case`, never return a raw PASS for a subset.

Implement `observe_probe` and the pure comparator; fixed evidence-capacity overflow → BLOCKED, whereas wrong consumed length, trace bytes or required backend observation → FAIL. Callback tables must outlive their terminals; title fragments reset on initial and increment completion only on final.

- [ ] **Step 7 — Verify harness only before candidate execution.** Rebuild; rerun `"$P/build/input-subprobe" --self-test`. Require green harness checks; record OS/compiler/flags and any warnings. Inspect source for forbidden input/resource paths, private-header access, state sharing, changed expected values and any capacity truncation; unresolved material findings block candidate mode.

- [ ] **Step 8 — Record direct-input diagnostic, then run the mandatory suite once.** No-argument entrypoint first records original Unicode chunk behavior through direct `vterm_input_write` on its own fresh terminal (not a PASS requirement), then runs the five mandatory adapter cases in order. Each case emits its first mismatch as fixture hex/partition/checkpoint plus expected/observed codepoints, widths, cursor or output hex; no automatic retry or extra minimization experiments.

```sh
"$P/build/input-subprobe" > "$P/build/diagnostic.txt" 2>&1
```

Capture the command's actual exit status, then read the entire small diagnostic with the read tool. Expected outcome is **not necessarily green**: 1 is a valid disproven adapter, 2 is unverified/BLOCKED, 0 only NARROW_PASS. Stop candidate checks immediately on first FAIL/BLOCKED and retain the predeclared remaining IDs as UNRUN with the stop reason; missing final summary/crash without a verified mismatch means BLOCKED, never inferred PASS.

- [ ] **Step 9 — Write `REPORT.md` and verify completeness.** Fields: status/exit, source URL/revision/MIT notice evidence, source-clean pre/post, OS/compiler/build flags/commands, harness self-test result, direct diagnostic, mandatory case table (`id`, status, completed/required variants, first counterexample or stop reason), completed/required case totals, cleanup/artifact retention, limitations and `G1=BLOCKED; G2=NOT_RUN`. No giant JSON/CLI framework. A known FAIL takes precedence over missing/unrun cases; without FAIL, incomplete evidence is BLOCKED. Report fixture bytes only and use worktree-relative paths.

- [ ] **Step 10 — Finish independent review and safe retention.** Verify source pin/clean status again using Step 1's git commands; confirm every allocated terminal was freed and no resource-creation capability exists. Leave the new probe source/build/diagnostic/report in its verified directory and disclose retention; delete nothing from old artifacts. Independent reviewer checks RF1–RF5, provenance and outcome honesty; a fresh implementer addresses bounded harness/report defects, but a genuine candidate FAIL ends this question without backend remediation or G2.

## Self-review and handoff

- One cohesive task owns all future source, harness tests and evidence; every named interface, case, output and five Review Focus checks is assigned above. No cross-package abstractions, migration or production work.
- Coverage is only approved §5; both-buffer/history/full-mode export, 64 MiB enforcement, rendering/manual observation, process separation and all downstream gates remain explicitly unproved. Harness green and direct diagnostics cannot promote the candidate verdict.
- Validation commands are future instructions, not executed results. Source recipe/API/license evidence was inspected read-only; no code, build products, experiment, installation, service registration or commit was created during planning.
- **User review required before execution.** Please review this scoped plan and confirm it captures the approved question. After confirmation, preserve the already-selected implementer + independent-review method; do not ask for another execution-method choice or infer G1/product approval.
