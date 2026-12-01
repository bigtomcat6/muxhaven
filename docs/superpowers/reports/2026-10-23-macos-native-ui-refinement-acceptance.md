# Native UI refinement acceptance — phases 0 and 1

- Date: 2026-10-23, Australia/Sydney.
- Scope: User authorized baseline and native title/toolbar only; no commits. Phases 2–6 remain deferred.
- Plan: [Reviewed implementation plan](../plans/2026-10-23-macos-native-ui-refinement.md).
- Design: [Revised design](../specs/2026-10-23-macos-native-ui-refinement-design.md).
- Execution status: Phase 0 recorded and phase 1 implemented; builds/tests and the native observations below verified on macOS 26; uncommitted. The complete W02 activation cycle remains open. This is not phases 2–6, macOS 14, provider, or release acceptance.

## Baseline

- Checkout: `feat/ui-shell`, HEAD `3118150012485e92c4e424c0bbad838a09585aa9` plus the existing dirty tree.
- Environment: macOS 26.4.1 (25E253), arm64; Xcode 26.3 (17C529), Swift 6.2.4; target floor macOS 14.
- Exact pre-execution snapshot: ignored `.superpowers/sdd/2026-10-23-macos-native-ui-refinement/before/`, SHA-256 manifest `before-hashes.json`, and `baseline-status.txt` (184 existing tracked/untracked files).
- Existing installed app is running user sessions. It is not the current-source baseline and will not be terminated/replaced. Visual evidence uses a separately identified local review bundle with the existing demo Host; no installation.
- First sandboxed `swift test` was blocked by compiler-cache permissions before tests ran. Retried with authorized execution outside that sandbox; this is an environment limitation, not a test failure.
- Historical Phase 2 run 1 failures/blockers remain historical; this task does not resolve provider/notification acceptance.

## Commands

| Stage | Command | Result |
| --- | --- | --- |
| Baseline | `swift test` | PASS — 482 tests / 49 suites, 109.055 s |
| Baseline | `swift build` | PASS |
| Baseline | `swift build --product MuxHavenMac` | PASS |
| Baseline | `git diff --check` | PASS |
| Phase 1 | `swift test` | PASS — final source, 482 tests / 49 suites, 112.428 s |
| Phase 1 | `swift build` | PASS — 0.40 s |
| Phase 1 | `swift build --product MuxHavenMac` | PASS — 0.11 s |
| Phase 1 | `git diff --check`, owned-file whitespace audit | PASS |

## Case register

Each composite case has separate observations below. A not-yet-implemented control is unavailable at baseline, not an existing defect.

| Case | Scope | Result |
| --- | --- | --- |
| W01 | Phase 1 | PASS — local demo action routing, with subcase boundaries below |
| W02 | Phase 1 | BLOCKED for complete activation cycle; geometry/title/accessibility observations pass |
| W03 | Phase 1 | PASS — demo window/route lifecycle; existing modal command limitation retained |
| D01 | Later phase, not authorized in this batch | NOT RUN |
| D02 | Later phase, not authorized in this batch | NOT RUN |
| D03 | Later phase, not authorized in this batch | NOT RUN |
| S01 | Later phase, not authorized in this batch | NOT RUN |
| L01 | Later phase, not authorized in this batch | NOT RUN |
| L02 | Later phase, not authorized in this batch | NOT RUN |
| L03 | Later phase, not authorized in this batch | NOT RUN |
| L04 | Later phase, not authorized in this batch | NOT RUN |
| L05 | Later phase, not authorized in this batch | NOT RUN |
| L06 | Later phase, not authorized in this batch | NOT RUN |
| T01 | Later phase, not authorized in this batch | NOT RUN |
| T02 | Later phase, not authorized in this batch | NOT RUN |
| T03 | Later phase, not authorized in this batch | NOT RUN |
| N01 | Later phase, not authorized in this batch | NOT RUN |
| N02 | Later phase, not authorized in this batch | NOT RUN |
| N03 | Later phase, not authorized in this batch | NOT RUN |
| N04 | Later phase, not authorized in this batch | NOT RUN |
| V01 | Later phase, not authorized in this batch | NOT RUN |
| V02 | Later phase, not authorized in this batch | NOT RUN |
| V03 | Later phase, not authorized in this batch | NOT RUN |
| V04 | Later phase, not authorized in this batch | NOT RUN |
| V05 | Later phase, not authorized in this batch | NOT RUN |

## Observations and evidence

### Source and artifact identity

Only these app sources changed in this execution:

- `Apps/MuxHavenMac/ContentView.swift`: native route title/subtitle and shared toolbar attachment.
- `Apps/MuxHavenMac/Views/HomeView.swift`: remove the duplicate Home title/action HStack; all cards, rows, empty-state actions and menus remain.
- `Apps/MuxHavenMac/Views/MainWindowToolbar.swift`: new native ToolbarContent with the existing model actions, conditional Needs you button and primary-action New Menu.

The session content header intentionally remains until phase 4. AppModel, AppDelegate, scene/commands, terminal renderer/attachment, Core, Host, notifications, resources, dependencies and packaging were not edited in this execution. Existing dirty files were compared byte-for-byte against the pre-execution snapshot and preserved.

All evidence below is under the ignored local scratch directory `.superpowers/sdd/2026-10-23-macos-native-ui-refinement/`. `owned-source.diff` compares against the actual dirty baseline; `final-source-hashes.json` fingerprints the three changed sources and review executable. `baseline-status.txt` and `before-hashes.json` retain the original checkout identity. The final test/build logs use the `phase1-final-` prefix. The initial phase 1 compilation caught an optional-chaining mistake in subtitle composition; it was corrected before the successful builds and native checks.

The review bundle uses the current debug executable and resource bundle, with a distinct local bundle identity. Every native check uses the existing demo Host and keeps DemoBanner visible. No provider commands were executed, and the running installed application was not stopped or replaced. Review-bundle window placement moved between displays during resizing; captures contain both 1× and 2× backing scales. Screenshot pixels must not be confused with layout points.

### Baseline observations

| Observation | Result / evidence |
| --- | --- |
| Home/sidebar and session at initial default size | PASS — `baseline-home-active.jpg`, `baseline-session.jpg`; 2200 × 1440 pixels at 2× backing scale |
| Narrow/minimum content configuration | PASS — `baseline-home-min.jpg`, `baseline-session-min.jpg`; 1640 × 1144 pixels at 2×. The native toolbar adds 52 points above the 520-point minimum content height, giving an observed 820 × 572-point outer window. No window constraints were changed. |
| Launch form | PASS — `baseline-launch.jpg`, `baseline-launch-min.jpg`; fixed sheet independent of main-window width |
| Settings | PASS — `baseline-settings.jpg`, `baseline-settings-min.jpg`; existing content-sized Settings window, not a second 1100 × 720 main window |
| Original New body / indicator | PASS — body opens the existing sheet; indicator contains instant Shell, Shell in folder and workspace prompt |
| Cmd-N / Cmd-J / main-session Cmd-W | PASS — existing launch, oldest-needing session and Home routing observed |
| Sheet Cmd-W | PASS as baseline observation — sheet stays presented while the session route becomes Home; Escape dismisses the sheet |
| Settings Cmd-W implementation | Existing app-wide local monitor is keyed on route, without a focused-window check. Post-change reproduction below confirms this limitation is retained. A complete independent baseline matrix for every Settings focus permutation was NOT RUN. |
| Start-then-Cancel after an in-flight start | NOT RUN — a responsive, reproducible late-start timing interval was not established. Opening/cancelling a lookup sheet does not prove that race. |
| Exhaustive baseline action combinations | NOT RUN — initial source/action mapping and captures are the baseline; final moved actions are exercised below. No claim that every W01 subcase was interactively executed twice. |

### W01 — Actions and attention

| Subcase | Result / observation |
| --- | --- |
| New body on Home and session | PASS — each opens the original LaunchPanel immediately, without first opening a menu |
| New indicator | PASS — native menu contains exactly the three original actions and separator |
| Instant Shell menu / Cmd-T | PASS — each creates one simulated Shell and opens its session; no duplicate launch observed |
| Shell in folder menu / Shift-Cmd-T | PASS — each opens the existing directory-only NSOpenPanel; Cancel returns to the existing session without creating another. Successful directory selection/real launch is outside this UI-routing observation. |
| New workspace | PASS — existing native name alert opens; Cancel dismisses it. Workspace persistence/claim/delete regression belongs to later phases. |
| Cmd-N / Cmd-0 / Cmd-J / Control-Cmd-S / Cmd-comma | PASS — original panel, Home, oldest-needing routing, sidebar visibility and Settings paths retained |
| Needs you nonzero and oldest-first | PASS — toolbar opens older ended OpenCode before Claude's newer wait. Count changes 2 → 1 after the outcome is read. Repeated button/Cmd-J selects the same unresolved wait rather than cycling. |
| Zero-item removal | PASS — after reading OpenCode and ending/forgetting only the synthetic waiting Claude session, the complete Needs you toolbar item disappears; New remains with no empty group. `phase1-zero-attention.jpg` and `phase1-zero-attention-ax.txt`. Ending alone retains the existing waiting reason; no new state policy was introduced. |
| Accessibility and emphasis | PASS — Needs you AX label includes localized count and action; native New pop-up exposes New session with the original help. Orange text is applied within the standard toolbar button. No custom badge, glass background or shortcut handler was added. |
| Cancel sheet / terminal interaction | Sheet dismisses to the existing session unless the existing Cmd-W monitor changed route. Pointer focus followed by typing `ui-review` reaches the simulated terminal and returns its explicit “was not run” response (`phase1-session-input.jpg`). Automatic first-responder restoration without a pointer click is NOT claimed by this observation. |

### W02 — Native identity and adaptation

| Subcase | Result / observation |
| --- | --- |
| Home identity | PASS — native title Home / 首页 and subtitle MuxHaven; former content header removed |
| Session identity | PASS — native zsh title with `muxhaven · feat/ui-shell` subtitle; existing model display name/group/branch used, no cached identity |
| Small window | PASS — `phase1-home-min.jpg` and `phase1-long-title.jpg` are 820 × 572 pixels at 1×, matching the baseline minimum content configuration. Existing 820 × 520 content constraint is unchanged. |
| Sidebar range | PASS — drag reaches native lower layout boundary (AX divider coordinate 208 with configured minimum 200) and 320 maximum; returns to 248 for the existing ideal-width presentation. Native insets explain why the divider coordinate is not a literal content-width assertion. |
| Long title | PASS — synthetic long name truncates before Needs you/New at 820 width with 320 sidebar; complete title plus group/branch remains in native window and title AX text. `phase1-long-title.jpg`, `phase1-long-title-ax.txt`. |
| Native actions at narrow width | PASS — title yields space and both actions remain visible; no overflow was necessary in the tested configuration. Existing File/Session commands also remain available. This does not claim a separately forced overflow presentation. |
| Selection/focus and Settings | Native blue/sidebar-focused and neutral terminal/modal-focus selection observed; Settings opens separately and remains readable. A Cmd-Tab attempt was made, but the observation returned an active review window and subsequent actions reported intervening UI changes. This does not establish a complete away/return cycle; stop interacting with the user-controlled window and leave that subcase BLOCKED for manual confirmation. `phase1-inactive.jpg` is an attempted capture and is visibly active, not evidence of an inactive pass. No custom selection colors or focus observers were introduced. |
| Final presentation captures | `phase1-home.jpg` and `phase1-session.jpg` show the unchanged default width (1100 points), with an actual captured outer height of 640 points due to display placement. `phase1-session-min.jpg` is a narrow 820 × 640 capture, not the minimum-height evidence; use the two 820 × 572 captures above for that check. |

### W03 — Window and modal lifecycle

| Subcase | Result / observation |
| --- | --- |
| Main-session Cmd-W | PASS — returns Home; the simulated Shell remains in the catalogue and running |
| Close button | PASS in demo — app inventory reports the review process still running after close; bringing the window back retains the same simulated session catalogue. This is not real PTY survival evidence. |
| Settings-focused Cmd-W while route is session | Existing limitation reproduced — Settings stays open, underlying route becomes Home; closing Settings exposes Home. No key-monitor fix was made. |
| Sheet-focused Cmd-W while route is session | Existing limitation reproduced — sheet stays open and underlying route becomes Home; Escape then reveals Home |
| Quit Cancel / confirmed Quit | PASS in demo — existing warning shows live count; Cancel retains sessions; confirmed Quit terminates only the review instance before a new screenshot run |
| Demo identity | PASS — banner present on Home, session and long-title captures |
| Real PTY lifetime / automatic terminal focus | NOT RUN as native acceptance here — required controlled real-Shell evidence remains for phase 4 and integrated phase 6. The automated Host suite passed, but does not replace those UI cases. |

### Remaining evidence boundaries

- macOS 14 runtime: BLOCKED — no older-OS runtime available. The target remains macOS 14; SDK availability and macOS 26 builds pass.
- English/dark mode/VoiceOver speech, provider-specific status/notification delivery and integrated terminal/profile acceptance: NOT RUN in this batch; remain assigned to later phases. AX labels were inspected, which is not a claim of a VoiceOver speech test.
- Launch-after-Cancel race: NOT RUN as above; preserved existing limitation, not silently fixed.
- Existing historical Phase 2 provider/notification failures remain unresolved. No UI evidence changes their classification.

### Independent review and environment restoration

A fresh-context read-only review compared the owned source diff with the exact baseline and found no Critical, Important or Minor code findings. It confirmed the unchanged identity, model/action, modal, scene, key observer and Host boundaries. Runtime recommendations were checked above; unavailable macOS 14 and real-PTY evidence remain explicitly open.

The demo preference file did not exist before this test. The file created by the two simulated Shell launches was moved into scratch as `test-demo-preferences.json` before the final fresh demo run, restoring the initial absence. No installed-app preferences, Terminal profile, shell files, provider trust or notification permissions were reset. The final review app is left open with the standard demo seeds for inspection.

No staging, commit, push, installation or release action was performed. HEAD remains `3118150012485e92c4e424c0bbad838a09585aa9`.


## Decisions

- Reuse the reviewed feature checkout and preserve existing edits with a file snapshot; no fresh checkout omits the reviewed local changes.
- Follow the approved presentation-only verification approach: existing suites plus recorded native before/after cases; no new UI testing framework or artificial red tests.
- Existing application and settings are not reset. A local review artifact may use a distinct bundle identifier solely to keep UI automation and launches away from the installed app; app source and packaging scripts remain unchanged.
- Start-then-Cancel latency, macOS 14 runtime, and any unobservable native interaction remain explicitly pending/blocked rather than assumed passes.
