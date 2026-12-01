# Quick switch Q1–Q3 acceptance

Executed 2026-10-29 on macOS 26.7.1 arm64 with Apple Swift 6.4. Package tools version is 6.2; the Mac deployment minimum is macOS 26.

## Scope and candidate

Q1–Q3 implementation and automated validation are complete. The simulated native-window checks below passed. Physical IME, VoiceOver listening and attributable visible-latency acceptance remain OPEN. No Git review or worktree-launch feature is included.

Approved plan: [Quick switch](../plans/2026-10-27-workspace-03-quick-switch.md); binding design: [workspace §§2,5,8](../specs/2026-10-27-workspace-improvements-design.md). The plan's Draft header is historical; the user explicitly authorized Q1–Q3 execution. Baseline repair is separately recorded in the [baseline report](2026-10-29-workspace-baseline-resolution.md).

Branch: `feat/workspace-quick-switch`. Q1–Q3 review base: `ebda7dec91cf5faf7cdf2fb67d44a3df7570cb3f`.

- Q1: `e475819` — deterministic Foundation-only matching.
- Q2: `1613f8a` — catalogue projection, bounded recency and generation-safe selection.
- Q3: the commit introducing this report — native panel, input/focus ownership, bilingual resources and acceptance evidence.
- Final independent review: completed on `ebda7de..d7bc3ca`; two Important/P2 findings were accepted and fixed in the corrective commit updating this report. See final verification below. No Critical/Minor findings; no deferred minors.

The original uncommitted handoff document and all ignored baseline/diagnostic evidence are preserved separately. No installation, running-Host replacement, push or merge was performed.

## Implemented behavior

- Exact, prefix, substring and ordered-subsequence tiers; all whitespace tokens must match. Case/diacritic folding, Chinese/Unicode scalar handling, deterministic recency/UUID ties, 256-scalar query bound, unique results and a total 50-row cap.
- One projection of loaded sessions from existing names, workspace/project, branch, directory and harness. Needs you reuses attention policy; Working requires observed activity and the corresponding started/retry capability, excluding stale/ended and completion-only idle evidence. Ended follows process state.
- Recent choices use stable session-record identity where available, unique/newest-first/capped at 20; legacy preferences default to an empty list. Corrupt values follow existing quarantine policy. Failed saves keep navigation and show a nonblocking notice.
- ⌘⇧P, native NSSearchField, arrow selection, Return commit, Escape cancel, explicit actions, empty/changed state, existing history pagination and honest loaded-only scope. All actions count toward the row cap and appear only in All.
- Composition leaves Return/Escape/arrows with the native input system. No new global event monitor or synthetic terminal input is used. Search/cancel do not navigate, change control or mark attention read. Selection checks presentation generation, terminal lifetime and record identity before reusing normal navigation.
- Existing launch/recovery sheets retain ownership. Actions wait for actual quick-switch dismissal and run once. Cancellation restores a still-attached responder on the same route; a shared field editor restores through its owning control. Explicit selection is acknowledged after a sheet's parent-key transition; cancellation does not acknowledge attention arriving during search.
- Row accessibility labels include name, project/branch, harness and status including staleness. English and Simplified Chinese resources resolve through Strings. Native Xcode source inventory includes all three new Mac sources.

## Test-first evidence

Private logs remain under the ignored plan workspace `.superpowers/sdd/2026-10-27-workspace-03-quick-switch/`; they are local evidence, not distribution artifacts.

| Window | Observed result |
| --- | --- |
| Q1 `swift test --filter QuickSwitchTests` | Behavioral RED (14 issues), then all 7 matcher tests GREEN. Full Q1: 848 tests / 107 suites. |
| Q2 `swift test --filter 'QuickSwitchModelTests|PreferencesTests'` | Behavioral RED (24 Mac + 3 preferences issues), then GREEN. Retry-only observed capability regression separately RED→GREEN. Full Q2: 860 / 108. |
| Q3 `swift test --filter 'QuickSwitchPanelTests|LocalizationTests'` | Behavioral RED (33 issues), then GREEN. Stale-status label and detached field-editor regressions separately observed RED→GREEN. Fixture/compiler corrections are retained separately, not counted as behavioral RED. |
| Q3 focused final | `QuickSwitchPanelTests|QuickSwitchModelTests|LocalizationTests|TerminalInputContextTests|RetainedWorkbenchTests|SessionControlTests|NeedsYouTests|QuickSwitchTests|PreferencesTests`: 52 Mac / 6 suites, 4 Ingress / 1, 35 Core / 3; exit 0. |
| Q3 `swift test` | **875 tests / 109 suites**, exit 0 (176 Mac / 23, 31 Ingress / 6, 536 Host / 59, 132 Core / 21). One existing isolated-native-OpenCode fixture skip; no provider acceptance inferred. The nested one-test Host helper is part of the Host population, not an extra total. |
| `swift build` | exit 0. |
| `swift build --product MuxHavenMac` | exit 0. |
| `xcodegen generate --spec release/project.yml --project release` | exit 0; inventory regenerated. Generated embed-phase ordering varies; file/destination pairing is retained. |
| `python3 -B -m unittest discover -s scripts/release/tests -v` | all 109 tests passed. |
| `bash scripts/app/test-build-app.sh` | exit 0; guarded non-installed bundle, signatures, relocated resources, both owner-localizations, helper boundaries and refusal checks passed. |

The pre-review default full run took about 134 seconds including build. The final corrective run took about 162 seconds; these are test-run wall times, not product latency measurements. The 1,000-record synthetic model test retained the 50-row cap and found the unique selected record; the focused open/query proxy was about 72 ms. It is not a frame-completion, p95 or physical-display measurement. Existing unrelated spawn-chdir deprecation and weak-capture warnings remain in cold packaging output.

Model/AppKit tests additionally cover disappeared results, stale generations/records, recovered lifetimes preserving recency, persistence failure, paginated history, no create/recover/input while another sheet owns focus, four actions only after dismissal and only once, attention during search/cancel, field-editor ownership and synthetic catalogue disconnect/reconnect. Fake Host and programmatic marked text are labeled automated evidence.

## Owned native-window exercise

A private review bundle copied the tested debug executable and resource bundle; only its review metadata differed. It used an independent application identifier, `MUXHAVEN_DEMO=1`, a synthetic project/HEAD and private temporary preferences. The visible Chinese demo banner identified every session as simulated. No provider executable was launched, no real Host was connected and no notification permission was granted. The first bundle without an identifier could not be selected by the UI tool; its owned process was reaped before the identified review run.

Observed through the native UI tool:

1. ⌘⇧P opened one sheet and focused the native search field. Accessibility rows included project, branch, harness and truthful status.
2. Typing `zsh` filtered results; Down changed highlight; Return closed the sheet and opened the selected simulated shell. Reopening placed that record first through committed recency.
3. Typing a search-only sentinel and Escape returned to the same shell. A subsequent synthetic focus sentinel appeared in the demo terminal; the search text did not. This checks native focus/input isolation in the demo, not real PTY delivery.
4. Needs you showed existing attention results; Working stayed empty for completion-only idle Codex; Ended showed the ended session. Empty/scope messages were localized.
5. Pasting the Chinese Settings action matched only that action; Return closed the sheet and navigated to the existing Settings route. Unicode paste is not physical Chinese composition. The UI tool's direct Chinese `typeText` did not insert text; paste succeeded, so no IME verdict is inferred from that attempt.

The owned process was terminated through its retained child handle and reaped; no historic PID or user process was signaled. Raw private runtime evidence stays ignored.

## Performance and remaining acceptance

The owned demo enabled phase-2 tracing. Its process/category-filtered log contained 12 `presentationApplied` and 11 `inputSent` messages. These establish structural application/feed events only. Demo has no real Host encoder. The existing tracer emits no attributable display-completion event; it cannot establish coherent switch p95 ≤150 ms or a regression comparison. No visible-latency improvement/nonregression is claimed.

| Acceptance | Status |
| --- | --- |
| Pure matcher, persistence, filter truth, generation/record guards, action ownership, synthetic pagination/reconnect | PASS, automated |
| Native marked-text callback ownership for Return/Escape/arrows; field/editor responder restoration | PASS, programmatic AppKit |
| Native window shortcut, text search, arrow/Return/Escape, demo terminal focus, filters, Chinese action paste and AX labels | PASS, simulated native runtime |
| 1,000 loaded records | PASS, model bound/search; large native-window responsiveness remains OPEN |
| Apple Pinyin and Sogou on a physical keyboard | OPEN; no global input-source/configuration changes made |
| VoiceOver spoken output/navigation | OPEN; AX labels inspected, screen reader not enabled or heard |
| Real retained-Host pagination/reconnect with active PTYs | OPEN; synthetic boundary tests passed |
| Matched baseline/candidate visible switch p95 and CPU | OPEN; phase-2 feed marks lack causal display identity |

These open gates do not change the completed implementation or automated results. They remain explicit human/runtime acceptance rather than guessed passes. Earlier phase-1 provider/notification/IME and phase-2 cadence/performance gates are not closed by Quick switch.

## Final review and corrective verification

One fresh-context independent reviewer inspected the complete Q1–Q3 range and relevant consumers read-only. Its verdict was **With fixes**: two Important/P2 findings, no Critical or Minor. The executor accepted both by user impact, completed one test-first fix pass and did not request a second review.

1. **Sidebar keyboard/AX navigation and recency:** the actual SidebarView List binding assigned route directly, bypassing committed-recency persistence. It now sends session choices through `open(id)`, preserving ordinary non-session routes and automatic catalogue replacement. The actual binding regression also verifies missing session IDs cannot replace the route, persisted recent records match navigation and terminal input stays zero.
2. **Escape after leaving the search editor:** a sheet-local native Cancel button now provides the Escape key equivalent throughout its owning window. A standard SwiftUI cancel shortcut was tried and rejected when the native marked-text regression demonstrated premature dismissal. The native button yields the key equivalent whenever its owning window's field editor has marked text; the search-field delegate also leaves composition commands to AppKit. No global interception was introduced.

`sidebarSelectionRecordsKeyboardNavigation` and `escapeCancelsWithFocusOutsideSearchField` observed behavioral RED (five issues combined). `panelEscapeShortcutLeavesNativeCompositionOwned` then caught the standard-shortcut regression RED (one issue), and the native correction made all three GREEN. Latest related focused run: **49 tests / 4 suites**, exit 0.

Final unchanged-source validation:

| Command | Result |
| --- | --- |
| `swift test` | **878 tests / 109 suites**, exit 0: 179 Mac / 23, 31 Ingress / 6, 536 Host / 59, 132 Core / 21. Same inherited native-OpenCode fixture skip. |
| `swift build` | exit 0 |
| `swift build --product MuxHavenMac` | exit 0 |
| `bash scripts/app/test-build-app.sh` | exit 0, guarded non-installed packaging |
| `git diff --check` | clean |

The native inventory and release tooling were unchanged by these fixes; their earlier regeneration and 109 passing tests still apply. Existing unrelated packaging warnings remain.

A new private owned-demo runtime copied the final debug executable/resources. Tab visibly moved focus from the search editor into the results list (active blue result observed); Escape dismissed the panel and returned to Home. Repeated tab/cancel paths also dismissed. The native owning-window regression separately covers footer-like button focus and active field-editor composition. No claim is made that every segmented-control keyboard-focus mode was manually exercised under the current system keyboard settings. The owned child was reaped through its retained handle. All physical/runtime gates in the preceding table remain OPEN.

Review dispositions retain those gates explicitly. Earlier baseline/provider work, Git review/worktree-launch extensions, installation/formal distribution and the user-owned predecessor handoff remain outside this Q delivery. Separately requested global commands retain their existing semantics; Quick switch does not introduce a blanket command remapping. Search/open/cancel themselves do not invoke those independent commands.
