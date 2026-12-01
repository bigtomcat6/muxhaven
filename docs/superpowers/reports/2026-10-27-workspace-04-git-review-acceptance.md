# Local Git review G1–G4 acceptance

Executed 2026-10-29 on macOS 26.7.1 arm64 / Apple Swift 6.4. SwiftPM tools version 6.2; Mac minimum macOS 26.

## Scope and candidate

G1–G4 implement local read-only Git review and editor handoff. Physical Apple Pinyin/Sogou, audible VoiceOver and attributable input-to-visible latency acceptance remain OPEN. Worktree launch is phase 5 and is not included.

Approved [plan](../plans/2026-10-27-workspace-04-git-review.md); binding [design §§2,6,8](../specs/2026-10-27-workspace-improvements-design.md). Draft headers describe the earlier planning state; the user explicitly authorized execution.

Branch: `feat/workspace-git-review`; review base: `a19c266d8e83888a9656106ce7bb4d89e05b7012`, the reviewed Quick switch tip. G1 `4d8c01c`; G2 `7b7544e`; G3 `c0fbe9f`; G4 is the commit introducing this report. The existing untracked handoff and ignored diagnostics are preserved. No installation, user Host replacement, provider session, push, merge or release occurred.

## Implemented behavior

- One Host-owned runner, separate from PTY queues: fixed system Git, explicit literal argv, sanitized child repository overrides, closed stdin, no pager/prompts, two active children / sixteen queued reads, 5-second read budgets, 2 MiB stdout and 16 KiB stderr, owned cancellation/reaping and shutdown joining.
- Typed canonical worktree/common/git paths, optional unborn/detached/branch HEAD, unique changed-file counts, strict NUL/UTF-8 status parsing, destination/source rename paths and explicit conflicts/submodule changes. Index/worktree sides use literal pathspecs and disable external diff, textconv and fsmonitor helpers without writing configuration.
- Preview text is at most 256 KiB. Domain bodies are capped at 384 KiB and full ordinary replies at 512 KiB without increasing transport limits. Binary, untracked, changed, oversized and unavailable cases do not claim a clean repository.
- Independent optional repository capability revision 1, old-peer codec tests, pre-transmission gating, bounded request IDs/timeouts and cancellation, typed domain failures. Healthy PTY input/catalogues remain usable after Git errors.
- Session toolbar Changes and a current-session Quick switch action; actual quick-switch dismissal precedes Changes presentation. Single-sheet focus guards and native composition-aware Escape are reused. A→B→A, selected side/file, refresh and sheet lifetime each invalidate stale reads.
- Open/manual/app-activation refresh only; activation coalesces for 250 ms and closing cancels unused reads. No Git watcher/polling loop or sidebar branch-refresh coupling. Bounded plain NSTextView, file summaries and English/Simplified Chinese states.
- Settings saves an installed editor bundle identifier transactionally; legacy data defaults to nil and corrupt values use existing quarantine policy. NSWorkspace resolves the identifier again on every use and opens the canonical root/selected file without shell commands. Untracked/oversized files can be opened or revealed separately from the preview. Opaque untracked directory markers remain one entry and open/reveal as directories. If the entire status list exceeds its limit, an explicitly named action opens the Host-reported session folder; it may be a subfolder and is not presented as a canonical worktree identity.

## Test-first and final verification

Logs remain in the ignored plan workspace `.superpowers/sdd/2026-10-27-workspace-04-git-review/`. API/fixture/compiler issues are retained separately from behavioral RED.

| Window | Evidence |
| --- | --- |
| G1 | 8 runner tests RED (17 issues) → GREEN; complete suite 886 / 110 and both builds passed. |
| G2 | Parser/service RED (21 Host issues and one Core count issue) → GREEN; 24 Host + 8 Core focused tests; complete suite 904 / 113 and both builds passed. |
| G3 | Behavioral RED including compatibility, size, failure isolation, cancellation/deadline ownership → 38 expanded regressions GREEN; complete serial suite 917 / 114 and both builds passed. |
| G4 | Complete behavioral RED: 55 Mac issues + 2 preference issues → 34 Mac + 4 related Host + 21 Core focused tests GREEN. |
| Final full suite | `swift test`: **938 tests / 116 suites**, exit 0 after the review fix pass (195 Mac / 25, 31 Ingress / 6, 576 Host / 63, 136 Core / 22). |
| Builds | `swift build` and `swift build --product MuxHavenMac`: exit 0. |
| Native inventory/release tools | Regenerated Xcode source inventory; 109 Python release-tool tests passed. |
| Guarded app assembly | `bash scripts/app/test-build-app.sh`: exit 0; release layout, relocated signatures/resources, both owner-localized Strings checks, metadata/icon, hook isolation, short PATH and guarded refusals passed. Local ad-hoc assembly only. |

The nested one-test Host helper is part of the Host population, not an additional test. One inherited isolated-native-OpenCode fixture skip does not establish provider acceptance.

Earlier complete-suite attempts showed varying existing startup/Hook timing assertions under concurrent test load. A G4 serial attempt exited with SIGPIPE near Host RPC startup; its adjacent 8 RPC tests then passed independently. No reliable SIGPIPE root cause was established and no signal suppression, timeout relaxation, skipped assertions or product workaround was added. Those failed windows remain evidence; only the final complete passing window above is a passing claim.

## Native disposable fixture

A uniquely named ad-hoc fixture compiled byte-identical production view/model bodies (50 SHA-256 hashes rechecked), replacing only app/delegate entry points with private preferences/HOME, an owned persistent Host/RPC and a non-executing synthetic Python PTY. This window check preceded the packaging-driven relocation of editor error-message mapping out of Strings; final automated checks cover that presentation-only change. It used real system Git and an actual staged+unstaged, binary, untracked, conflicted and oversized disposable repository. This is native fixture evidence, separate from the standard packaged app.

- Toolbar summary showed five unique files (one staged, four unstaged, one untracked, one conflicted). Both diff sides showed the correct distinct hunks. Actual conflict markers, binary/untracked explanations and truncated scrollable large text were observed.
- Quick-switch shortcut while Changes was visible kept the sheet. Down/Return selected its Changes action and the next sheet appeared only after dismissal. Escape returned to the existing terminal; a synthetic key appeared without another click while continuous PTY ticks continued.
- A fixture-only Finder bundle choice received the canonical owned root through real NSWorkspace. The Finder path/files were verified and only that owned window was closed. This does not qualify third-party editor integrations.
- The minimal fixture menu omitted Edit/Paste; committed-text paste did not update its search field, so no search-paste qualification is claimed from this fixture. Production Quick-switch/native-text tests remain the evidence for that field.
- Fixture setup/link and first-attachment tool delays are retained separately. Host/RPC/PTY cleanup joined. A retained-session notice delayed the fixture GUI quit; Later was selected, then the still-owned GUI PID/UID/executable were verified and the GUI received TERM through its retained parent handle. This does not qualify graceful production quit.

## Open acceptance

Physical Apple Pinyin and Sogou composition, audible VoiceOver, and a matched phase-2 input-to-visible p95/p99 comparison were not performed. Programmatic composition/focus checks, structural tracing, debug encoding costs and visible synthetic ticks do not close those gates. No measured performance-improvement claim is made. Standard packaged-app interaction, third-party editor integration, a cold Mac without developer tools/system-Git shim prompts, and rare external-reaper/SIGCHLD ownership behavior remain unqualified. Earlier timing/SIGPIPE windows have no established root cause. Helper-suppression evidence covers external diff, textconv and fsmonitor; native clean filters retain their configured behavior. Continuing edits can change content without changing status flags, so this preview is not an atomic repository transaction.

## Final independent review

A fresh `gpt-6-astra` reviewer inspected `a19c266..d55c4ad` read-only against the plan, spec, extended diff, surrounding code, tests and ledger. It found **0 Critical, 3 Important, 0 Minor** findings. All three Important findings entered one authorized test-first fix pass; no second review was requested.

1. **Opaque untracked directories:** Git can emit `?? nested/` even with `-uall`. Preserve that marker for identity/display, validate the underlying relative components, and handle open/reveal as one opaque directory. Parser, real-Git ordinary-change-plus-nested-repository, and GUI editor handoff regressions observed RED→GREEN. No recursive repository discovery was added.
2. **Status-level overflow:** the complete-list error had disabled its advertised editor escape route. Initial and post-success overflow regressions observed RED→GREEN. The normal editor action still uses the canonical successful snapshot. Overflow has an honestly named session-folder action because the v1 error supplies no canonical identity; no stale/guessed root or partial clean list is exposed.
3. **Cancellation before admission:** a deterministic admission gate let the server acknowledge cancel and serve a catalogue request before releasing a read. Before the fix, Git launched and the read timed out; after it, the read returns cancelled without launching Git. A bounded per-connection registry records repository ownership in wire order before independent actor tasks, associates cancellation with the same token/task, and releases it on finish/close. Long Git execution and ordinary terminal operations remain independent; create/recovery cancellation semantics are unchanged.

The fix-pass RED window recorded 7 Mac and 4 Host issues; the focused GREEN window passed 36 Mac + 38 Host tests / 8 suites. Final default full suite: **938 / 116**; both builds, 109 release-tool tests and guarded packaging passed. No assertion, timeout, response-size cap or transport-congestion limit was relaxed. No deferred minors.

The final-source native fixture also passed ordinary modification plus opaque nested repository, directory actions, refresh-to-overflow and initial-overflow editor availability, actual NSWorkspace/Finder folder opening, and current Chinese guidance/action labels. Its initial stale fixture resource bundle was refreshed only after that owned app had exited; no loaded bundle was overwritten. Final source hashes were rechecked and all final owned Host/PTY/GUI cleanup joined with exit 0. The synthetic repository's Finder-created `.DS_Store` was honestly reported as untracked.

Packaging validates the pre-commit source snapshot. Its local runtime receipt identifies `d55c4ad` plus dirty source; this is not an installer or a final-SHA release artifact. The code fix and this report are recorded by the corrective commit updating this section.

## Execution decisions

- Ruling: start at reviewed predecessor tip a19c266 on a focused new branch in this same worktree — preserves local history/evidence without performing external integration — cost: future integration remains separate.
- Ruling: extract exact G1–G4 headings into named briefs because task-start accepts numeric headings only — preserve the approved plan — cost if wrong: brief extraction correction.
- Ruling: retain this phase's validation evidence along with the explicitly preserved diagnostic scene — keep audit results reviewable — cost: local disk usage.
- Ruling: disable fsmonitor only on child-local read command argv — configured fsmonitor can execute a hook during status/diff, so the no-helper read boundary needs it — cost: those reads may do a fresh scan rather than reuse that optimization.
- Ruling: use an additional full --no-parallel scheduling run to control cross-suite load — existing wall-time probes are sensitive to shared host scheduling; explicit within-test Git/PTY and request concurrency checks remain active — cost: this run does not qualify arbitrary concurrent test-suite load. Default failures remain visible evidence, not a claimed fix.
- Ruling: offer Changes for a current session and let the Host verify the worktree on explicit open — cached sidebar grouping is not current Git authority and may lag newly created/linked worktrees — cost: a plain-folder session shows a typed not-repository state after one explicit read.
- Ruling: keep physical IME, audible VoiceOver and matched visible-latency gates open — synthetic native input, structural traces and tests cannot prove those human/scanout observations — cost: those acceptance classes need a later real-input/measurement session.
- Final: Ruling: snapshot-level overflow offers a clearly named session-folder editor action — the existing v1 failure carries no canonical identity, so use the Host-reported session directory explicitly; the normal worktree action still uses the successful canonical snapshot — cost: this limited-state action may open a subfolder rather than the worktree root.
- Final: Ruling: physical IMEs, audible VoiceOver and attributable visible latency remain OPEN — source/synthetic evidence cannot qualify them — cost: a later real-input/measurement session remains required.
- Final: Ruling: standard packaged-app interaction and third-party editor behavior remain unqualified — the owned native fixture and actual Finder handoff establish narrower behavior — cost: those delivery/editor combinations need separate acceptance.
- Final: Ruling: retain earlier SIGPIPE/startup failures as unresolved historical evidence alongside the complete final passing windows — no supported root cause was established and no suppression/workaround was added — cost: underlying test-environment flakiness may recur.
- Final: Ruling: a Mac without developer tools remains an unqualified system-Git shim case — the missing-executable test does not prove native shim/install-UI behavior; do not alter this machine or trigger installation — cost: no cold-machine no-install-prompt qualification is claimed.
- Final: Ruling: rare external-reaper/SIGCHLD waitpid(ECHILD) behavior remains outside the qualified sole-reaper runner path — no supported-runtime trigger was established in the review — cost: no ownership-safety claim is made for that untested external-reaper scenario.
- Final: Ruling: preserve native file-backed Git configuration and limit helper-suppression claims to external diff, textconv and fsmonitor — this phase does not establish suppression of all native clean-filter behavior — cost: configured clean filters may have their native side effects.
- Final: Ruling: previews are bounded observations rather than atomic repository transactions — continuing edits can change content while status flags remain equal; Refresh reobserves state — cost: no atomic content-consistency guarantee is claimed.
- Final: Ruling: phase-5 mutations, installed App/Host replacement, providers and publishing remain outside this review — user authorized G1–G4 implementation/testing/review — cost: those workflows remain separate work.
