# Host Compatibility Validation — Report

- **Plan:** [2026-10-16-host-compatibility-validation](../plans/2026-10-16-host-compatibility-validation.md)
- **Spec:** [Local Host lifecycle design](../specs/2026-10-16-local-host-lifecycle-design.md) §12
- **Status:** G1 **BLOCKED** (initial PASS retracted after review). G2/G3/G4 **not run**. Architecture status remains **unverified**; this is a gate report, not a completed-plan claim.
- **Updated:** 2026-10-16

> **Correction:** an earlier revision of this report recorded G1 as PASS. Independent review
> retracted that. The passive check is a metadata echo (no drawing proof), no interactive
> visual check exists, the 64 MiB aggregate parser/canonical bound is unenforced, and the
> inactive buffer is not exportable via supported APIs. G1 is **BLOCKED**; no product
> readiness is claimed and G2 must not start.
>
> **Round 2 (controller ruling):** external renderer subprocess execution is **disabled
> entirely** pending safe process isolation. The earlier round-1 `BoundedProcess` timeout
> runner was found unsafe (stale-PID `kill`, synchronous stdin write without a deadline) and
> has been deleted. Current sources create no child process and no pipe; renderer-dependent
> cases are **blocked**, never pass. Historical renderer fixtures were observed at the
> original revision, but the current full integration is unavailable and is not claimed.

## Environment

- Apple Swift 6.2.4, arm64, macOS 26.4.1, Xcode 26.3.
- Disposable SwiftPM package `Probes/HostCompatibility` (Swift 6 language mode), independent of the shipped manifest.
- All candidate source downloads and build products stayed inside the isolated probe workspace; no global install, service registration, or user terminal changes.

## Candidate Evidence

Official URL, access date 2026-10-16, immutable revision, license, and relevant symbols.

| Candidate | Revision | License | Verdict |
| --- | --- | --- | --- |
| SwiftTerm `github.com/migueldeicaza/SwiftTerm` | `37cc25eeb8f3a06a86b2f13179d3c570d61cf478` | MIT | **Experimental candidate only** |
| libvterm `github.com/neovim/libvterm` | `934bc2fbf21800ac3458a499df8820ca5fb45fd3` | MIT | Rejected for this gate |
| libghostty-vt `github.com/ghostty-org/ghostty` | `b3dc3d794513c11633e7c3347935693957744e83` | MIT | Not selected (unstable, Zig toolchain) |

- **SwiftTerm** exposes a headless `Terminal` (not GUI-owned): `contentSnapshot(region:)` returns per-cell `text`/`width`/`attribute` and a `TerminalInputStateSnapshot` (dimensions, alternate buffer, application cursor/keypad, bracketed paste, mouse mode, focus reporting); `getCursorLocation()`, `resize(cols:rows:)`, bounded `history(maximumScrollbackRows:)`, `sendHostKey`/`sendHostTextPaste`/`sendHostMouse`, and device replies via `TerminalDelegate.send`. All verified in source and empirically.
- **libvterm** is headless and MIT, but its text-run decoder is selected by the run's first byte (`on_text` in `src/state.c`), so a run that starts ASCII and ends mid-multibyte loses the pending lead byte. The exact fixture chunk `[41,E7]` decodes `界` as `FFFD FFFD`, reproduced against the pinned source. Rejected rather than worked around.
- **libghostty-vt** advertises the needed capabilities but its own header calls the API incomplete/unstable, and the build needs a revision-pinned Zig toolchain that is not present.

No production dependency, backend, or renderer is selected by this experiment.

## G1 Terminal

Executed without any external process. Renderer-dependent model cases still run their canonical
assertions but are **blocked** because external renderer subprocess execution is disabled; only
the pure `limits` case passes. (Round 1 historically ran an AppKit renderer subprocess;
that path is removed.)

| Case | Verdict | Result |
| --- | --- | --- |
| buffers | **BLOCKED** | Canonical primary `MAIN` / alternate `ALT` / restore semantics verified; renderer integration unavailable. Inactive-buffer export unsupported. |
| unicode | **BLOCKED** | Canonical split `[41,E7] [95,8C,65] [CC] [81]` → `A` w1, `界` w2 + continuation, `e`+combining w1; cursor col 4; renderer integration unavailable. |
| modes-replies | **BLOCKED** | Canonical modes incl. SGR/DECSET 1006 (`pointerModes`), `up`/paste/mouse encodings, one `ESC[1;1R` verified; renderer integration unavailable. |
| resize-style | **BLOCKED** | Canonical resize 80×24→100×30→40×12, red `X` `ansi256:1`, cursor col 1, 2000 scrollback, screen contains `L2050`; renderer integration unavailable. |
| limits | **PASS (per-write)** | Rejected 0/negative, 513 columns, 257 rows, oversized single payload; bounded scrollback with newest line visible. Does not establish the aggregate parser bound. |
| render-fidelity | **BLOCKED** | Passive check compared echoed metadata only; bitmap/layout and cursor/background/reverse/conceal not verified. |
| manual-visual | **BLOCKED** | No interactive visual/manual inspection available. |
| parser-state-budget | **BLOCKED** | Aggregate 64 MiB canonical/parser bound not enforced or observable. |
| buffer-export | **BLOCKED** | Only the active buffer is exportable; no coherent both-buffer cells/styles/cursor snapshot. |
| cleanup | **PASS** | Non-destructive cleanup; non-empty registry blocks (exit 2) leaving every path and prior evidence intact. |

Commands: `swift build --package-path Probes/HostCompatibility`, `swift test --package-path Probes/HostCompatibility --filter TerminalProbeTests` (**15/15 pass**), and `swift run --package-path Probes/HostCompatibility CompatibilityProbe terminal --evidence "$PROBE_EVIDENCE"` (1 pure pass + 8 blocked + cleanup pass (10 records); exit 2). `grep -rn "Process(|waitUntilExit|kill(|Pipe(" Sources` → NONE.

Evidence limits: external renderer subprocess execution is disabled (safe refusal before any
process/pipe creation), so drawing fidelity and manual visual inspection are BLOCKED; offscreen
AppKit rendering is retained only as an unvalidated artifact. The 64 MiB canonical/parser budget
is enforced only per write; the aggregate bound is BLOCKED (pinned SwiftTerm retains an
incomplete OSC across feeds up to 65 MiB and drops overflow with a DEBUG-only log). Run
directories require an ownership marker plus owner-only/euid checks; unowned, non-empty,
symlinked, protected, and root paths are refused.

## G2 Lifecycle

Not run. Prerequisite G1 is **BLOCKED** under the already-approved plan; G2 is gated by that
prerequisite, not by any question of user authorization.

## G3 Stream

Not run. Prerequisite G2 is **not run** under the already-approved plan; G3 is gated by the
prerequisite chain, not by any question of user authorization.

## G4 IPC

Not run. Prerequisite G3 is **not run** under the already-approved plan; G4 is gated by the
prerequisite chain, not by any question of user authorization.

## Cleanup

No services, PTYs, sockets, or LaunchAgents are owned at G1. Run directories are created or adopted only when empty/private/euid-owned and carry an ownership marker; unowned, non-empty, symlinked, protected, and root paths are refused. The cleanup gate is deliberately non-destructive: a non-empty registry blocks with exit 2 and deletes nothing, retaining all prior evidence. No child process is launched at all (external renderer execution disabled), so there are no child processes to reap; none remained after validation.

## Decision

**G1 is BLOCKED.** The headless canonical adapter works at the model level with SwiftTerm at a
pinned MIT revision, but mandatory feasibility claims remain unproven: no drawing-fidelity or
manual visual proof, no aggregate 64 MiB parser/canonical-state enforcement, and no supported
inactive-buffer export. External renderer subprocess execution is disabled pending safe process
isolation. These are capability/environment limits, not waived requirements. Do **not** proceed
to G2; no production dependency, backend, or renderer is selected by this experiment.

## Deferred Coverage

- libvterm and libghostty-vt were not exercised end-to-end (rejected/declined for source-level or toolchain reasons).
- External renderer subprocess integration (DISABLED; requires a safe process-isolation design in a later, separately authorized task).
- Interactive human visual inspection of the renderer (BLOCKED).
- Drawing/glyph/layout fidelity of the passive renderer (BLOCKED; the check was a metadata echo).
- Allocator-level or observable aggregate 64 MiB canonical/parser bound (BLOCKED).
- Coherent inactive-buffer (both primary and alternate) cell/style/cursor export (BLOCKED; public APIs expose the active buffer only).
- SGR/DECSET 1006 pointer encoding is now exported via `Terminal.hostPointerModes` and tested from restored snapshot modes (earlier "not exposed" note was incorrect).
