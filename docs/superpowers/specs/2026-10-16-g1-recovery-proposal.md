# G1 Recovery Proposal

- **Date:** 2026-10-16
- **Status:** Bounded libvterm question/approach and acceptance APPROVED 2026-10-16; runtime unverified; scoped implementation plan pending user review.
- **Closed 2026-10-20:** superseded by the phased delivery revision; libvterm track archived.
- **Authority:** Does not amend the [approved architecture][architecture] or existing [validation plan][plan].
- **Current result:** G1 BLOCKED; G2–G4 not run; no production backend selected.
- **Work performed here:** Read-only source/evidence review and planning documentation only; no new runtime evidence or execution permission.

## 1. Intent and unchanged boundary

Recover an honest feasibility question, not manufacture a passing gate or select another architecture.
Only self-created PTYs are managed; Host alone parses output, owns canonical state and emits device replies.
The GUI remains passive; quit/detach must not end healthy Host sessions. HostID and Host-qualified terminals remain distinct from tabs.
The approved V1.x SSH / V2 additional-client direction is unchanged; this proposal implements none of it.
Keep 512 columns, 256 rows, 2,000 history lines, **64 MiB aggregate canonical/parser state**, and a separate **64 MiB snapshot cap**.
Per-feed limits, smaller fixtures, RSS samples, cached observations and missing manual inspection cannot satisfy those requirements.

## 2. Attribution of the present blockers

| Finding | Ownership and consequence |
| --- | --- |
| Inactive SwiftTerm buffer missing | Pinned public API gap. The original observation-dependent cache was a harness defect, now removed; neither proves complete restore. |
| Aggregate budget / silent OSC overflow | Library behavior plus insufficient adapter accounting. A per-write or post-serialization check does not bound retained state or prevent allocation. |
| Renderer echoed snapshot fields | Harness evidence defect; not evidence that passive drawing is impossible. Actual drawing, layout and glyph correctness remain unverified. |
| No manual visual observation | Unavailable observer/environment, not a library limitation. A user can inspect a later standalone macOS harness without agent browser/desktop control. |
| Unsafe subprocess runner | Harness safety defect: stale-PID signalling and blocking stdin. Deletion/refusal is appropriate; it does not establish that a safe renderer boundary is impossible. |
| libvterm split-input failure | Genuine decoder-state selection defect for the recorded initialization/input. Rejecting every byte-preserving public-API adapter was a stronger conclusion than the evidence established. |
| Ghostty declined | Unstable public API and unavailable Zig in the recorded environment; not a demonstrated terminal incompatibility. |

The [canonical report][report] and worktree ledger record 15 green limitation/model/safety tests, eight blocked cases, narrow limits PASS, cleanup PASS and exit 2.
These are historical observations, not rerun here. Current `UnavailablePassiveGridProbe.render` refuses before I/O; `cleanupOwnedResources` deletes nothing and rejects nonempty registries.
The inspected probe source now describes the earlier metadata round-trip as historical; the final tester's stale-wording note does not justify another source edit here.
Worktree evidence: `.superpowers/sdd/2026-10-16-host-compatibility-validation/progress.md`, `task-1-fix-report.md` and `task-1-test-final-report.md`; inspected probe symbols live in `Probes/HostCompatibility/Sources/ProbeSupport/TerminalProbe.swift` and `ProbeRun.swift`.

## 3. Pinned capability evidence

Sources below use immutable upstream revisions. Local SwiftTerm candidate and SwiftPM checkout HEADs match; libvterm HEAD also matches, with clean candidate checkouts.
All three inspected licenses are MIT, requiring preservation of notices; no new dependency or redistribution decision follows from that fact.

### A. SwiftTerm — `37cc25eeb8f3a06a86b2f13179d3c570d61cf478`

- `TerminalContentSnapshot.swift:50–56,157–205`: `contentSnapshot(region:)` copies **displayBuffer**, with active-buffer history, wrap flags, text, widths, attributes and input flags under its lock. It has no buffer selector. [S1]
- `Terminal.swift:567,8970–9010`: `normalBuffer`/`altBuffer` and `bufferFromKind` are internal. Public `getBufferAsData(kind:)` selects either buffer but translates rows to plain text; it loses styles/width roles/cursors. [S2]
- `getCursorLocation` (`:7779`) returns the current buffer cursor. `inputStateSnapshot` is expressly not complete encoder state; `hostPointerModes` (`:8740–8759`) **does** publicly expose SGR/1006. Do not repeat the unavailable-SGR claim. [S1], [S2]
- `makeRenderSnapshot(scope:)` (`:7563–7687`) publicly copies active viewport cells, width roles, cursor visibility/style/blink, palette/default colors and reverse-video state. This can improve a passive drawing harness, but still does not export both buffers/history in one complete snapshot. [S2]
- **Correction in precision:** public `TerminalOptions.maximumOscBytes` (`:180–182,230,246`) can lower the default 65 MiB **single-OSC** limit; it is not an aggregate budget API. The probe did not configure it. [S3]
- `EscapeSequenceParser.swift:489–529,982–1007,1143–1157,1456–1458`: OSC/APC accumulators persist across feeds; APC has its own 65 MiB cap. OSC overflow sets a flag, drops further payload and logs only in DEBUG; APC overflow similarly returns without a Host failure callback. [S4]
- Lowering OSC alone leaves cells, history, graphemes, other parser storage and APC unaccounted for. No enforceable aggregate admission/failure mechanism was established by this inspection.
- A coherent both-buffer export and allocation-before-growth budget/failure hooks would require an explicitly reviewed upstream change or fork. Access via `@testable`, copying internal types or switching buffers through injected VT is **not supported snapshot API use**.

### B. neovim/libvterm — `934bc2fbf21800ac3458a499df8820ca5fb45fd3`

- Public `vterm_input_write`, UTF-8 configuration, output callback, keyboard/paste/mouse encoders, state callbacks and screen/history callbacks are declared in `include/vterm.h:316–375,427–480,538–606`. [V1]
- Root cause is more specific than “ASCII decoder drops a byte”: `state.c:2136–2144` initializes GL encodings to UTF-8 when UTF-8 mode is set before reset; `:312–320` selects GL or a **different** UTF-8 instance using the run's first byte. `encoding.c:9–26,28–155` retains partial codepoints per instance. Thus `[41,E7]` and `[95,8C,65]` can put the lead and continuation bytes in different decoders. [V2], [V3]
- `vterm_state_reset` (`state.c:2100–2165`) reinitializes `encoding[]`, not the separate `encoding_utf8`. ASCII `41` selects the former, so seeing only A after `E7 ESC c 41` does not prove the pending lead byte was discarded; later continuation bytes must challenge the separate decoder. [V2]
- `parser.c:111–139,361–385` accepts byte slices, advances through callbacks and returns the supplied length; upstream parser tests explicitly cover split escapes and fragmented OSC. There is no inspected official “one-byte adapter” recipe or guaranteed fix. [V4], [V8]
- A caller feeding unchanged bytes one at a time invokes a public API; it neither decodes VT nor creates a second emulator. It is an integration workaround for a real defect, **not** a repaired library or proven general streaming solution. Invalid UTF-8, charset shifts, resets and fragmented strings still need checking.
- `vterm_screen_get_cell` reads `screen->buffer` (`screen.c:83–89,989–1024`); both `buffers[2]` are private (`:44–69`). `vterm_screen_enable_altscreen` only allocates the second buffer (`:1061–1068`), not a nonmutating selector. No complete both-buffer getter exists in the inspected public header. [V1], [V5]
- History is caller-owned through `sb_pushline`/`sb_popline`/`sb_clear` (optionally `sb_pushline4` for continuation); `vterm_state_get_cursorpos` exposes current cursor, not the internal saved cursor. [V1], [V2]
- `VTermStateCallbacks` exposes glyph/pen/erase/scroll/property/resize events: a possible **Host-owned canonical grid** integration, not a GUI snapshot cache. However `screen_new` installs its own single state callback table (`screen.c:855–904`); replacing it while retaining the screen layer is not a transparent tap. Complete dual-buffer/history/resize/cursor semantics would need a separate design/proof. [V1], [V5]
- `request_dec_mode` (`state.c:871–945`) supports queried cursor/paste/mouse protocol flags, documented as DECRQM in `doc/seqs.txt:131`. This is a VT query/response path, not a complete modes snapshot or application-keypad getter. Synthetic queries must never be mixed into the real PTY reply stream as if requested by the child. [V2], [V10]
- Budget opportunity: `vterm_build` accepts allocator callbacks and fixed temporary/output sizes. String fragments carry initial/final flags instead of requiring a whole retained OSC. These are useful API surfaces, **not** existing 64 MiB enforcement. [V1], [V4], [V6]
- Hard gaps: `grow_combine_buffer` (`state.c:202–212,346–359`) can grow across feeds; `vterm_build` and `alloc_buffer` dereference allocation results without a safe NULL-failure path. A quota allocator that simply returns NULL is unsafe; aborting the Host is not isolated screen failure. [V2], [V5], [V6]
- Further source risk: CSI uses a fixed 16-argument array (`vterm_internal.h:24,216–217`), while `parser.c:233–235` increments/indexes without a visible bound check. Small synthetic successes cannot establish hostile-input safety; no overflow experiment is proposed here. [V4], [V9]
- Internal struct access, a new buffer/mode getter, decoder repair or safe allocation-failure propagation would be **upstream-change proposals**, not supported APIs already available. The pinned README also says this fork is no longer used by Neovim and directs contributions there; do not assume active maintenance. [V7]

### C. libghostty-vt — `b3dc3d794513c11633e7c3347935693957744e83`

- Official `include/ghostty/vt.h` explicitly warns that the API is incomplete/unstable; `build.zig.zon` declares minimum Zig `0.16.0`. Missing Zig was recorded previously, not rechecked by running tools here. [G1], [G5]
- Public `snapshot.h` documents `ghostty_snapshot_encode` / `ghostty_snapshot_decoder_decode`: complete state, screen manifests for each declared screen, history and unfinished parser continuation, with READY/FINISH completeness rules. That is a stronger supported-but-unstable export surface than active text; it has **not** proved passive rendering here. [G2]
- `terminal.h` provides `GHOSTTY_TERMINAL_OPT_WRITE_PTY` effects for replies. `GHOSTTY_TERMINAL_OPT_CONTINUATION_MAX_BYTES` limits replay-safe continuation tracking, not aggregate parser state; memory-usage data explicitly omits some non-page structures. [G3]
- `GhosttyAllocatorVtable` has alloc/resize/remap/free, but `ghostty_terminal_vt_write` returns void and documents internal logging rather than write failure. Unknown-sequence callbacks report truncation only for certain completed unsupported sequences, not universal pre-overflow notification. Aggregate refusal/visible failure therefore remains unresolved, not supplied by the header's allocator claim. [G3], [G4]
- Snapshot decode restores a terminal/parser continuation; feeding later VT to a GUI copy would violate the passive boundary. Any later evaluation must extract structured drawing/input state, not quietly adopt dual active emulators. No Zig installation or Ghostty build is proposed now.

## 4. Architecture-preserving options

| Option | Benefit / remaining cost |
| --- | --- |
| **1. Reassess libvterm public-API integration, starting with the tiny input probe below (recommended).** | Cheapest way to test the overbroad rejection with existing pinned source/toolchain. It may fail; even a pass leaves explicit dual-buffer/modes/budget gaps and selects no backend. |
| **2. Review narrow upstream changes for an existing candidate.** | Specify coherent nonmutating both-buffer export and pre-allocation aggregate accounting with visible failure; libvterm may also need decoder/allocation/CSI fixes. Review maintenance/license/revision implications before any patch; no silent fork, unsupported access or claim that a smaller OSC cap solves the budget. |
| **3. Reopen the existing Ghostty candidate at source/API level first.** | Promising complete snapshot API, but unstable ABI and unresolved write-failure/budget semantics. A later toolchain/build probe needs separate approval; do not add a fourth candidate or build first and ask about missing guarantees later. |

No option is a production selection. None currently demonstrates all mandatory G1 prerequisites without further design or evidence.

## 5. Approved bounded question — not an execution plan

**Question:** Can an unmodified pinned libvterm, behind a byte-preserving single-byte public-API feeder, satisfy the prescribed split-input fixture and short control/reply checks, including reset-state isolation, without changing bytes, replaying input or introducing another parser?

Approved scope is a disposable **headless synthetic sub-probe only**, using current source and existing toolchain; no package upgrades, PTY, AppKit runner, child supervisor, service, socket or product changes.
The external `feed` still accepts the exact approved chunks. Only its internal calls become one byte each; no UTF-8 decoding/re-encoding, escape interpretation, inserted sequences or retained raw log.
Each case gets a fresh terminal with recorded initialization/reset order. The supplied-byte trace must equal the synthetic fixture byte-for-byte, exactly once, with constant feeder storage.
Reset comparisons use independently allocated subject/reference terminals with identical options, UTF-8 enablement-before-initial-hard-reset order and blank hard-reset baseline. Only the subject receives `E7 ESC c`; the fresh reference receives only the post-reset suffix. Never clone/share parser, decoder or pending state, and never feed E7 to the reference. Use the same feeder and corresponding suffix chunk schedule for both.

| Outcome | Approved acceptance / stop rule |
| --- | --- |
| **PASS, narrow only** | Original `[41,E7] [95,8C,65] [CC] [81]` and all 64 partitions of its seven bytes produce `A界é` (NFC-equivalent), widths 1/2/continuation/1 and cursor column 4. Compare to explicit expected cells, not only another run. |
| **Additional mandatory checks** | Short MAIN/ALT/return, red-X, OSC-title with BEL and split ESC-backslash terminators, and modes/DSR fixtures preserve expected semantics. `ESC(0 q ESC(B` (without spaces) produces U+2500, cursor column 1. Up/paste/SGR mouse match the approved bytes; one DSR gives one Host reply, draining again gives none. These use live Host encoder APIs, not a claimed modes-snapshot restore. |
| **Malformed-input control** | Record direct original-chunk behavior separately. Retain the explicit approved `E7 41` oracle: U+FFFD then A, cursor column 2, as a fixture-specific expectation grounded in `decode_utf8` (`encoding.c:48–56`) when one decoder sees both bytes, not a universal malformed-UTF-8 policy. Run whole and split; source selection suggests the single-byte feeder may fail this oracle. [V3] |
| **Reset-leak control** | Feed the subject `E7 ESC c 41 95 8C`; compare its final cells, cursor and complete reply stream with the independent fresh reference receiving only `41 95 8C`. Run whole and split with corresponding suffix boundaries. Equality is mandatory; seeing only A before appending 95 8C is not a reset pass. This reference equality makes no assumption about universal malformed-UTF-8 replacement semantics. |
| **FAIL** | Any mandatory cell/cursor/control/encoding/reply mismatch, including final reset subject/reference inequality even when the A-only prefix matched; byte omission/duplication, forbidden transformation or known unsafe behavior. Valid-fixture success cannot override a failed control. Stop and report the smallest counterexample; do not patch upstream or optimize framing in the same probe. |
| **BLOCKED** | Missing pin/toolchain, unavailable required fixture/control evidence, unsafe required resource handling, or unavailable required observation. No substitute mock or subset pass; no attempt to trigger known CSI/allocator exhaustion defects. |

A narrow PASS answers only this question, **never G1**. Both-buffer export, complete modes, aggregate budget, actual drawing, manual observation and safe separate-process integration remain BLOCKED.
The user approved this bounded question/approach and acceptance on 2026-10-16. The [scoped test-first implementation plan][subprobe-plan] requires user review before code or experiments; question approval is not execution permission. Preserve the already-selected implementer + independent-review method without asking for another method choice.

## 6. Later recovery acceptance, without weaker guarantees

- **State:** first-ever snapshot while ALT is active, with styled Unicode MAIN and primary history created before ALT, must restore both buffers, widths/wraps/styles, relevant cursor/saved-cursor and input state. Repeat after resize/reset/transitions; export must not mutate canonical semantics, emit replies or depend on earlier snapshot calls.
- **Budget:** demonstrate pre-allocation admission for all per-terminal canonical/parser ownership: both grids, history/graphemes, retained string/decoder state, metadata/graphics if supported, adapter-owned authoritative copies and overlapping growth allocations. Charge capacities/overhead, not just serialized lengths; document any shared allocations conservatively. Snapshot admission remains separately capped at 64 MiB.
- **Exhaustion:** refuse before crossing 67,108,864 bytes; report unusable/unsynchronized screen and disable input, stop that terminal's consumption with bounded backpressure, preserve other terminals, and require explicit termination/recreation. No silent truncation, process-wide abort or arbitrary relaxation of the cap. RSS/stress tests supplement, never replace, allocation-path evidence.
- **Drawing:** semantic/serialization checks establish data flow only. A later minimal AppKit grid should test actual fixed-cell placement, wide/combining glyphs, cursor, foreground/background, reverse/conceal and resize using fixture-scoped layout/raster assertions plus human inspection. A nonempty bitmap/hash alone is not fidelity evidence; neither pixel-identical full-terminal rendering nor every Unicode/font combination is required by this feasibility probe.
- **Human evidence:** offer a user-run standalone window with synthetic checkpoints and an observation checklist; record OS/font/settings, case results and failures separately. Missing human observation stays BLOCKED, not replaced by an agent's semantic assertions or lack of browser-control tools.
- **Proportionate safety:** an in-process AppKit harness can later test drawing with a separately owned headless Host-side module/executor and snapshot-only renderer code. It proves neither process isolation nor GUI-exit independence. The original separate passive-process requirement remains unproved until a separately reviewed safe integration approach exists; this proposal does not replace it.
- **Ownership:** keep subprocess invocation disabled; do not reintroduce Process/Pipe/kill, synchronous stdin supervision or PID authority casually. Keep non-destructive cleanup and reject nonempty/uncertain registries without deleting evidence. A manual standalone app owns only its window/in-memory fixtures and creates no supervised children.

## 7. Approval boundary and self-review

**Option 1's bounded question/approach and acceptance are approved; runtime remains unverified.** The scoped implementation plan is pending user review, not authorized for execution. This supplemental approval does not amend the architecture, select a production backend or authorize G2.
Self-review: source facts are separated from historical observations and hypotheses; unsupported/internal access and upstream changes are named; no backend selection, new architecture, waived cap/manual requirement, implementation checklist or placeholder is included.
This approval-record update and the scoped implementation plan are documentation-only; the approved architecture/original validation plan, report/ledger/probes, product source and dependency checkouts are preserved. No builds/tests/experiments, installs, registrations, commits or pushes were performed for this planning stage.

## Pinned citations (inspected 2026-10-16)

[architecture]: 2026-10-16-local-host-lifecycle-design.md
[plan]: ../plans/2026-10-16-host-compatibility-validation.md
[report]: ../reports/2026-10-16-host-compatibility-validation.md
[subprobe-plan]: ../plans/2026-10-16-libvterm-input-subprobe.md
[S1]: https://github.com/migueldeicaza/SwiftTerm/blob/37cc25eeb8f3a06a86b2f13179d3c570d61cf478/Sources/SwiftTerm/TerminalContentSnapshot.swift
[S2]: https://github.com/migueldeicaza/SwiftTerm/blob/37cc25eeb8f3a06a86b2f13179d3c570d61cf478/Sources/SwiftTerm/Terminal.swift
[S3]: https://github.com/migueldeicaza/SwiftTerm/blob/37cc25eeb8f3a06a86b2f13179d3c570d61cf478/Sources/SwiftTerm/TerminalOptions.swift
[S4]: https://github.com/migueldeicaza/SwiftTerm/blob/37cc25eeb8f3a06a86b2f13179d3c570d61cf478/Sources/SwiftTerm/EscapeSequenceParser.swift
[V1]: https://github.com/neovim/libvterm/blob/934bc2fbf21800ac3458a499df8820ca5fb45fd3/include/vterm.h
[V2]: https://github.com/neovim/libvterm/blob/934bc2fbf21800ac3458a499df8820ca5fb45fd3/src/state.c
[V3]: https://github.com/neovim/libvterm/blob/934bc2fbf21800ac3458a499df8820ca5fb45fd3/src/encoding.c
[V4]: https://github.com/neovim/libvterm/blob/934bc2fbf21800ac3458a499df8820ca5fb45fd3/src/parser.c
[V5]: https://github.com/neovim/libvterm/blob/934bc2fbf21800ac3458a499df8820ca5fb45fd3/src/screen.c
[V6]: https://github.com/neovim/libvterm/blob/934bc2fbf21800ac3458a499df8820ca5fb45fd3/src/vterm.c
[V7]: https://github.com/neovim/libvterm/blob/934bc2fbf21800ac3458a499df8820ca5fb45fd3/README.md
[V8]: https://github.com/neovim/libvterm/blob/934bc2fbf21800ac3458a499df8820ca5fb45fd3/t/02parser.test
[V9]: https://github.com/neovim/libvterm/blob/934bc2fbf21800ac3458a499df8820ca5fb45fd3/src/vterm_internal.h
[V10]: https://github.com/neovim/libvterm/blob/934bc2fbf21800ac3458a499df8820ca5fb45fd3/doc/seqs.txt
[G1]: https://github.com/ghostty-org/ghostty/blob/b3dc3d794513c11633e7c3347935693957744e83/include/ghostty/vt.h
[G2]: https://github.com/ghostty-org/ghostty/blob/b3dc3d794513c11633e7c3347935693957744e83/include/ghostty/vt/snapshot.h
[G3]: https://github.com/ghostty-org/ghostty/blob/b3dc3d794513c11633e7c3347935693957744e83/include/ghostty/vt/terminal.h
[G4]: https://github.com/ghostty-org/ghostty/blob/b3dc3d794513c11633e7c3347935693957744e83/include/ghostty/vt/allocator.h
[G5]: https://github.com/ghostty-org/ghostty/blob/b3dc3d794513c11633e7c3347935693957744e83/build.zig.zon
