# Libvterm Reset Repair — Canonical Report (2026-10-16)

Status: **EXPERIMENTAL candidate — hard-reset source fix validated, full probe
still FAIL.** `G1=BLOCKED`, `G2–4=NOT_RUN`.

- Original sub-probe report: [2026-10-16-libvterm-input-subprobe](./2026-10-16-libvterm-input-subprobe.md)
- Approved plan: [2026-10-16-libvterm-input-subprobe](../plans/2026-10-16-libvterm-input-subprobe.md)
- Approved recovery proposal (spec): [2026-10-16-g1-recovery-proposal](../specs/2026-10-16-g1-recovery-proposal.md)

## What was approved and what this is

The user approved a **bounded hard-reset-only fix** to libvterm's separate
UTF-8 decoder state. The result is a **local, experimental candidate** — not
upstream-merged and not product-selected. No product code, service, config,
install or commit was made; nothing new was staged.

## Location, base and preservation

Artifacts live only in the isolated worktree on branch
`probe/host-compatibility-20261016`, under `Probes/LibvtermResetRepair-20261016/`:

| Artifact | Purpose |
| --- | --- |
| `candidate/` | libvterm clone at the immutable pin, patched, with new tests |
| `libvterm-hard-reset-utf8-init.patch` | two-file patch |
| `LICENSE-MIT.txt`, `README.md`, `REPORT.md` | preserved MIT notice; probe-local material |
| `build/`, `logs/` | build products and red/green/suite/probe logs |

Base pin `934bc2fbf21800ac3458a499df8820ca5fb45fd3`. The original
`.candidate-src/libvterm` checkout and all earlier probe artifacts (source,
binary, diagnostic and the [original report](./2026-10-16-libvterm-input-subprobe.md))
remain byte-for-byte unchanged. No dependency, full candidate, build product or
patch code was copied into canonical `main`; only this report was added under
`docs/superpowers/reports/`.

## The defect and the change

`vterm_state_reset(state, hard)` reinitialised the per-set `encoding[0..3]`
decoder instances but not the separate `state->encoding_utf8` instance created
in `vterm_state_new()`, so a partial multi-byte lead could survive `RIS`
(`ESC c`). The fix re-runs the existing UTF-8 `init` inside the `if(hard)`
branch only. Soft reset (`DECSTR`), GL/GR charset mapping and the input encoder
are untouched; the soft-reset path keeps its prior behaviour by design (a
compatibility observation, **not** a protocol guarantee).

Patch `libvterm-hard-reset-utf8-init.patch`, sha256
`eec3bad2baba929fb26957b13a25ce82d4d927f1711ef72802c9a4b822e5166c`, is a
70-line `git diff`: `src/state.c` **8 added lines**, `t/27state_reset.test`
**43 added lines**. `git apply --check` against the clean pin passes; the patch
was never applied to the original, and the MIT licence notice is preserved.

Core source fix (3 of the 8 added lines):

```c
state->encoding_utf8.enc = vterm_lookup_encoding(ENC_UTF8, 'u');
if(state->encoding_utf8.enc->init)
  (*state->encoding_utf8.enc->init)(state->encoding_utf8.enc, state->encoding_utf8.data);
```

## Reproduce (from the verified reports)

GNU `glibtool` is not installed and `/usr/bin/libtool` is Apple's, so the
Makefile libtool link step is replaced by the equivalent one-shot `cc` recipe
grounded in `Makefile` + `t/harness.c`:

```sh
R=Probes/LibvtermResetRepair-20261016
C="$R/candidate"
cc -std=c99 -Wall -Wpedantic -I"$C/include" "$C"/src/*.c "$C"/t/harness.c -o "$R/build/harness-patched"
perl "$C/t/run-test.pl" "$C/t/27state_reset.test" --executable "$R/build/harness-patched"
```

Run this from the isolated worktree where the probe was created, with its
retained `Probes/LibvtermResetRepair-20261016` candidate and `build` directory
present. It is a rerun command for that existing artifact, not a fresh setup
step, so it does not create directories implicitly; the canonical `main`
checkout has no such candidate tree and cannot be used here.

The full upstream suite loops every `t/[0-9]*.test` through `run-test.pl`. The
sub-probe is compiled unchanged against the patched candidate and run once
(`--self-test`, then a single run stopping at first FAIL).

## Red–green evidence (independently re-verified)

A separate tester re-validated from source ground truth. RED was isolated to the
**byte-split** hard-reset block only (expected `{0xfffd} width=1`, actual
`{0x754c} width=2`); the same-feed control passes on the original, and the other
new test blocks are not claimed RED.

- Original source + new regression test: **42/43** test **files** (only
  `27state_reset.test` fails).
- Original source + original tests: **43/43** — the original test contains no
  new regression, so this is not a contradiction of the red baseline.
- Patched source + new tests: **43/43** test **files**, 0 failures.

The 43/43 figure counts test **files, not assertions**.

## Input sub-probe (unchanged oracle, patched build)

| case | required | patched result |
| --- | --- | --- |
| `unicode` | 65 | PASS 65/65 |
| `controls` | 10 | PASS 10/10 |
| `modes-replies` | 2 | PASS 2/2 |
| `reset` | 2 | **PASS 2/2** — hard-reset leak fixed |
| `malformed` | 2 | **FAIL 0/2** |

79 variants completed and pass (65+10+2+2); the probe stops at the first FAIL,
so `malformed` reports its first (**whole**) variant 0/2 while the later
byte-split variant is **UNRUN** — not all 81 variants ran. First new failure,
input `E7 41`: expected `U+FFFD` then `A`, cursor `(0,2)`; observed `A` only,
cursor `(0,1)` — predicted independent malformed-input behaviour, **not fixed in scope**.

## Scope, gates and concerns

- Full sub-probe still FAILs on the independent `malformed` case; the repair is
  not a claim that every variant passes.
- No G1 pass: buffer/history export, memory budget, rendering and manual gates
  remain **BLOCKED**; `G2–4 = NOT_RUN`.
- Candidate clone status is exactly `M src/state.c`, `M t/27state_reset.test` (2 files); the original checkout is clean.
- Immutable artifacts re-hashed unchanged: `input_subprobe.c ea1559ca…`, `build/diagnostic.txt d5587afc…`, `REPORT.md 32f6209e…`.
- Fixture-specific; no upstream merge or product selection is claimed.

## Decision lines

- `G1=BLOCKED`
- `G2=NOT_RUN`
