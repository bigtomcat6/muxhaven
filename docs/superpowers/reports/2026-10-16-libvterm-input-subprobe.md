# Libvterm Input Sub-probe — Task 1 Report (reviewed, sanitized)

- Approved plan: [2026-10-16-libvterm-input-subprobe](../plans/2026-10-16-libvterm-input-subprobe.md)
- Approved recovery proposal (spec): [2026-10-16-g1-recovery-proposal](../specs/2026-10-16-g1-recovery-proposal.md)

Scope: one bounded, headless, synthetic diagnostic answering only the approved
byte-preserving input-adapter question. This is **not** a G1 result.

> Artifacts location: the executable probe (`input_subprobe.c`), its build product
> and diagnostic, and the original task report live only in the isolated worktree
> on branch `probe/host-compatibility-20261016`, under
> `Probes/LibvtermInputSubprobe/`. No prototype source, build product, dependency
> checkout or report copy was copied into the canonical `main` checkout; only this
> sanitized report was added under `docs/superpowers/reports/`.

## Status

- **Outcome: narrow FAIL** — the adapter is disproven by the mandatory `reset`
  case. Process exit status `1` (a verified mandatory mismatch).
- Harness self-tests: `HARNESS_SELFTEST_PASS`, exit `0`.
- `G1=BLOCKED; G2=NOT_RUN`.

## Source, pin and licence

- Official source: <https://github.com/neovim/libvterm/tree/934bc2fbf21800ac3458a499df8820ca5fb45fd3>
- Checkout: `.candidate-src/libvterm`, revision `934bc2fbf21800ac3458a499df8820ca5fb45fd3`.
- `LICENSE` is the MIT licence (Copyright (c) 2008 Paul Evans `<leonerd@leonerd.org.uk>`); notice preserved in the unmodified checkout.
- Required tracked includes present at the pin: `src/fullwidth.inc`, `src/encoding/DECdrawing.inc`, `src/encoding/uk.inc`.
- Unmodified: no library patch, upgrade, private header or `.inc` regeneration.

## Provenance clean — before and after

| Check | Before | After |
| --- | --- | --- |
| `git -C $SRC rev-parse HEAD` | `934bc2fbf21800ac3458a499df8820ca5fb45fd3` | `934bc2fbf21800ac3458a499df8820ca5fb45fd3` |
| `git -C $SRC status --porcelain --untracked-files=all` | empty | empty |
| worktree `git rev-parse HEAD` | `ef861fdce037036d18e2231dfab27cfe43659832` | `ef861fdce037036d18e2231dfab27cfe43659832` |

Only new files under `Probes/LibvtermInputSubprobe/` were created; nothing staged,
committed or deleted.

## Environment and build

- macOS `26.4.1` (build `25E253`), arm64.
- `cc` = Apple clang `17.0.0` (clang-1700.6.4.2).
- Flags: `-std=c99 -Wall -Wpedantic`, public include only (`-I$SRC/include`), all
  `$SRC/src/*.c`.
- Build/run command (identical for every rebuild):
  ```sh
  cc -std=c99 -Wall -Wpedantic -I"$SRC/include" "$SRC"/src/*.c \
     "$P/input_subprobe.c" -o "$P/build/input-subprobe"
  "$P/build/input-subprobe" --self-test
  ```
  where `SRC=.candidate-src/libvterm` and `P=Probes/LibvtermInputSubprobe`.
- No warnings in the final build.

## Red–green harness cycle (recorded)

| Stage | Command result |
| --- | --- |
| RED (stub feeder/aggregator) | `FAIL: test_feeder_and_partitions`; `FAIL: test_verdict_and_fail_fast`; exit `1` — named assertion failures, not a toolchain error |
| GREEN (feeder/aggregator implemented) | `HARNESS_SELFTEST_PASS`; exit `0` |
| RED (stub comparator, candidate stubs) | `FAIL: test_observation_comparator`; exit `1` |
| GREEN (integration complete) | `HARNESS_SELFTEST_PASS`; exit `0` |

The three pure self-tests are `test_feeder_and_partitions`,
`test_verdict_and_fail_fast` and `test_observation_comparator`. They construct no
candidate and print only `HARNESS_SELFTEST_PASS` on success.

Harness correction disclosed: a first candidate invocation after the initial
integration exited `1` because the expected default cells omitted the pinned
public `VTERM_COLOR_DEFAULT_FG`/`VTERM_COLOR_DEFAULT_BG` type flags. That was a
harness expectation defect, not candidate evidence; it was corrected, the
harness re-verified green, and the mandatory suite then run once.

Post-review scoped fix (pure self-test only; no backend behaviour change): a
reviewer found that the width/style/colour self-tests also changed the cell
codepoint, so the comparator failed at the codepoint comparison before the
intended field was exercised, and that the reply-bytes test changed `output_len`
so equal-length/different-byte comparison was never tested. The self-test now
independently re-initialises both observations for every subcheck, asserts the
equality baseline, and mutates only the codepoint, width, style, colour tag,
colour value, cursor or reply bytes as intended; the reply-bytes check compares
equal-length outputs differing in one byte (`0x41` vs `0x42`); the
continuation-width normalisation check is retained. Candidate checks, fixtures,
expected backend values, pin and candidate flow are unchanged and the backend was
not re-run after this fix. Validation:

```text
$ "$P/build/input-subprobe" --self-test
HARNESS_SELFTEST_PASS        (exit 0)
```

Independent tester confirmation: a separate tester reproduced the recorded
candidate diagnostic bit-identically (`reset` FAIL with the same counterexample),
found the libvterm checkout clean, and found no harness bug affecting the verdict;
the first three cases remained PASS (77/81 variants) with the remaining variants
UNRUN. The candidate execution reported above is therefore historical and predates
this pure self-test change.

## Direct diagnostic (informational, not a PASS requirement)

Fresh terminal, original approved Unicode chunks `[41,E7] [95,8C,65] [CC] [81]`
written directly with `vterm_input_write`:

```text
direct vterm_input_write chunk_len=2 consumed=2
direct vterm_input_write chunk_len=3 consumed=3
direct vterm_input_write chunk_len=1 consumed=1
direct vterm_input_write chunk_len=1 consumed=1
direct[0][0] chars= U+0041 width=1
direct[0][1] chars= U+FFFD width=1
direct[0][2] chars= U+FFFD width=1
direct[0][3] chars= U+0065 U+0301 width=1
direct cursor=(0,4) output_len=0
```

This separately records the original-chunk behaviour it was asked to record; it is
not evidence for or against the adapter.

## Mandatory case table

| id | status | completed/required variants | first counterexample / stop reason |
| --- | --- | --- | --- |
| `unicode` | PASS | 65/65 | — |
| `controls` | PASS | 10/10 | — |
| `modes-replies` | PASS | 2/2 | — |
| `reset` | FAIL | 0/2 | whole schedule: subject vs reference mismatch |
| `malformed` | UNRUN | 0/2 | stopped after the `reset` FAIL; not executed |

Case totals: 77/81 variants completed; one case FAIL, one case UNRUN.

### First counterexample (`reset`, whole schedule)

- Subject input `E7 1B 63 41 95 8C`; reference input `41 95 8C`; both fed through
  the same single-byte feeder with identical post-reset suffix boundaries.
- First differing cells (row 0):
  - col 1 — reference `U+FFFD` width 1; subject `U+754C` width 2.
  - col 2 — reference `U+FFFD` width 1; subject continuation sentinel (`CONT`) width 1.
- Cursor and output equal: cursor `(0,3)`, `output_len=0`.

Interpretation (source-level, no fix attempted): pinned `vterm_state_reset`
reinitialises `encoding[0..3]` but not the separate `encoding_utf8` instance
(`src/state.c:2100–2165`). The subject's `E7` was a pending 3-byte lead in
`encoding_utf8`; after `1B 63` (RIS) and ASCII `41` via `encoding[gl_set]`, the
post-reset continuation bytes `95 8C` completed `E7 95 8C` into `U+754C`.
The independent reference, which never received `E7`, produced `U+FFFD U+FFFD`.
The A-only prefix is therefore insufficient, exactly as the approved acceptance
rule requires.

## Cleanup and artifact retention

- All terminals are in-memory (`vterm_new`/`vterm_free`); every allocation path
  in the probe frees its terminal(s) on all return paths, including the paired
  subject/reference reset terminals.
- No PTY, AppKit, socket, service, subprocess, `Process`/`Pipe`/`kill`, file
  descriptor, signal, or child supervision capability exists in the source; only
  `stdlib.h`/`stdio.h`/`string.h` and public `vterm.h` are used.
- Retained (run-owned, non-destructive):
  - `Probes/LibvtermInputSubprobe/input_subprobe.c`
  - `Probes/LibvtermInputSubprobe/build/input-subprobe`
  - `Probes/LibvtermInputSubprobe/build/diagnostic.txt`
  - `Probes/LibvtermInputSubprobe/REPORT.md`
- No existing artifact, previous probe or library file was modified or deleted.

## Limitations / unresolved concerns

- The narrow adapter question is **disproven** by `reset`; `malformed` and the
  reset byte-split variant remain UNRUN. A known FAIL takes precedence over
  unrun cases.
- Nothing here addresses G1: both-buffer/history export, complete modes,
  aggregate 64 MiB admission, exhaustive CSI/allocator safety, actual drawing,
  manual observation and safe separate-process integration all remain unproved.
- The result is fixture-specific; it is not a general UTF-8 or terminal policy
  claim.
- The outer "whole" and "byte-split" schedules both dispatch the same one-byte
  feeder over the same bytes, so they test adapter partition handling rather than
  two distinct backend chunkings; they are not counted as additional backend
  evidence, and the case totals above are unchanged (77/81 variants, 5 cases).

## Decision lines

- `G1=BLOCKED`
- `G2=NOT_RUN`
