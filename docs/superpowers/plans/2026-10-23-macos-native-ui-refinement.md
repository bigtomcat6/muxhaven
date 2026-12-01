# MuxHaven macOS Native UI Refinement Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Deliver the approved compact native-list direction using macOS-native controls while preserving existing session, launch, attention, grouping, and terminal behavior.

**Architecture:** Keep the existing Window, NavigationSplitView, AppModel, and Host boundaries. Refine the Mac view layer in independently reviewable stages: shared chrome, shared status presentation, list surfaces, terminal-page chrome, and the launch form. New details and unread accessories read existing model data; they do not introduce another status model or persistence format.

**Tech Stack:** Swift 6 language mode, SwiftPM tools 6.2, SwiftUI/AppKit, existing SwiftTerm renderer and swift-testing suites; macOS 14 deployment baseline and macOS 26 native appearance. No new dependency or UI-test framework.

**Spec:** [Revised native UI refinement design](../specs/2026-10-23-macos-native-ui-refinement-design.md), including its source/API review in section 17.

**Status and authority:** On 2026-10-23 the user authorized execution of phases 0 and 1 only, explicitly without commits. Phase 0 is recorded and phase 1 is implemented with passing builds/tests and native checks; the complete W02 away/return activation subcase remains open; see the [acceptance record](../reports/2026-10-23-macos-native-ui-refinement-acceptance.md) for individual observations and open evidence. Phases 2–6 remain unstarted. Checkmarks record completed work and recorded limitations, not macOS 14, provider, real-PTY UI, or release acceptance. No staging, commit, installation or publishing is authorized by this checkpoint.

**Baseline:** Working tree at HEAD `3118150`, with pre-existing tracked and untracked changes. Refresh this baseline before execution; do not treat HEAD alone as the inspected source. [Phase 2 acceptance run 1](../reports/2026-10-22-phase-2-acceptance.md) is historical evidence with unresolved cases, not proof that the current tree passes.

**Plan review:** Reviewed against the revised design and current source on 2026-10-23. Section 6 records the corrections, requirement-level coverage, and remaining execution evidence. This is a static plan review, not an application acceptance result.

## Global Constraints

- Preserve macOS 14 and Swift tools 6.2; use availability guards for macOS 26-only APIs.
- Retain the default window size of 1100 × 720 points and minimum size of 820 × 520 points; sidebar minimum 200, ideal 240, maximum 320 points.
- Ordinary rows target roughly 32–36 points at default text size, excluding section spacing; readable native metrics and exceptional/pinned content take precedence over that target.
- No application state-machine, Host ownership, PTY lifetime, ingress, adapter, notification-policy, or preference-schema changes.
- `TerminalSessionID` and `HarnessSessionID` remain separate identities; the client consumes Host presentation data, not raw PTY output.
- `AppModel.firstPromptSupported` stays `false`; no first-prompt field, new launch templates, shell wrappers, remote control, authentication, or search/filter features.
- Preserve current group/order/read-state rules and shortcuts; preserve native dialogs, menu defaults, demo identity, and the in-process lifetime explanation.
- Preserve existing terminal profile, transparency, resize, attachment, and first-responder paths. No terminal glass/background-extension overlay.
- Use semantic system text, colors, SF Symbols, and native controls. Do not use macOS-unavailable `listRowSpacing` or `listSectionSpacing`.
- Code, comments, documentation, and any later commit messages are English; product labels/help/accessibility text cover English and Simplified Chinese through the existing resource path.
- Never infer success, approval subtype, last heartbeat, failure cause, or an exit code from silence, a title, or absent data.
- Preserve concurrent changes. Do not stage, commit, reset, or discard unrelated work; checkpoint commits require separate authorization.
- Existing restrictions on real harness execution and user configuration remain in force. Use demo data and controlled shell checks; provider-specific acceptance uses user-run sessions/captures under the existing project process.

## Review Focus

1. **RF1 — Identity changes during observation:** titles, timers, reordering, and disappearance while details are open must retain the correct session target and must not recreate its terminal attachment. Cases D03, L03, T01; phases 2–4.
2. **RF2 — Competing native List controls:** row activation, status buttons, disclosure, context menus, and drag/drop must not trigger one another or lose drop destinations. Cases L01–L04; phase 3.
3. **RF3 — Window and modal focus:** Settings, sheets, popovers, main-window reactivation, and Cmd-W must preserve the actual read/focus/lifetime rules, including the existing command-scope limitation. Cases W02–W03, T02–T03; phases 1, 4, 6.
4. **RF4 — Incomplete or historical status:** nil timestamps/codes, stale requests, ended Agents, live Shells, and lost monitoring must remain truthful and distinguishable. Cases D01–D02, S01; phase 2.
5. **RF5 — Launch interaction races/context:** lookup pending, unavailable remembered tools, repeated Start, cancellation after Start, and directory changes under a workspace override must retain existing behavior. Cases N01–N03; phase 5.

---

## 1. Phase order and completion gates

| Phase | Deliverable | Scope | Evidence required before proceeding |
| --- | --- | --- | --- |
| 0 | Reproducible baseline and acceptance record | Read-only source/toolchain audit; report only | Exact working-tree state, baseline build/test output, current UI captures and known limitations |
| 1 | Native window identity and global toolbar | ContentView, Home header, small shared toolbar | W01–W03; no lost New primary action, shortcuts, or dialog routing |
| 2 | Shared compact status/details and attention accessory | SessionVisuals, new status-details view, copy, demo fixtures | D01–D03/S01, current-row L01 and existing-terminal T01/T02 smoke checks |
| 3 | Native Home list and refined sidebar | HomeView and SidebarView | L01–L06; accepted density plus correct selection, collapse, drag/drop, preview lifetime |
| 4 | Compact terminal-page chrome | SessionPageView, integration with phase 1/2 | T01–T03 on a real local Shell; terminal attachment/focus/palette remain correct |
| 5 | Native launch form and existing-dialog audit | LaunchPanel, conditional narrow native-radio bridge | N01–N04; preserve availability, validation, directory/workspace behavior and cancellation limitation |
| 6 | Integrated native acceptance and handoff | Relevant UI fixes only; acceptance report | Required builds/tests, macOS 26 and macOS 14 evidence, accessibility/localization, lifecycle and notification checks |

Follow this order. Each phase leaves a functioning application; avoid keeping two competing navigation/action paths. A new regression in a phase's owned surface stops work that depends on it. Known baseline limitations and unavailable secondary environments remain explicitly open and do not prevent independent, locally verifiable work; they prevent claiming the affected gate or final acceptance is complete. Build failures or an inability to exercise the changed surface block its implementation gate. This UI plan does not absorb unrelated Phase 2 adapter/Host fixes.

The phase order is also an evidence dependency: phase 2 requires phase 1 toolbar integration; phase 3 requires the shared controls from phase 2; phase 4 requires native window identity and status controls; phase 5 reuses the established sheet/focus path; phase 6 checks the combined result. A phase-2 shared StatusBadge change already affects the session page, so terminal smoke checks start there rather than waiting for phase 4. The only intentional transitional duplication is the session content identity between phases 1 and 4; it is removed before integrated acceptance.

## 2. File ownership and interfaces

All paths below are relative to the repository root containing `Package.swift`. Tasks name symbols rather than fixed line numbers because the tree already contains concurrent edits.

| File | Planned responsibility |
| --- | --- |
| `Apps/MuxHavenMac/ContentView.swift` | Title/subtitle and shared toolbar attachment; preserve existing alerts, sheet, DemoBanner and window bridges |
| `Apps/MuxHavenMac/Views/MainWindowToolbar.swift` — new | `MainWindowToolbar: ToolbarContent`, initialized with `model: AppModel`; New primary-action Menu and nonzero Needs you action |
| `Apps/MuxHavenMac/Views/SessionVisuals.swift` | Keep `StatusBadge(activity:)`, `ProcessLabel(state:)`, `StatusDot(session:)` and shared actions; refine visual emphasis and add `SessionAttentionIndicator(model:terminalID:)` |
| `Apps/MuxHavenMac/Views/SessionStatusView.swift` — new | `SessionStatusControl(model:terminalID:)` and private `SessionStatusDetails(model:terminalID:)`, both SwiftUI Views; shared status trigger/popover, resolved by stable ID |
| `Apps/MuxHavenMac/Views/HomeView.swift` | Native inset List, group disclosure, session rows, inline exception reason, pinned previews and ContentUnavailableView |
| `Apps/MuxHavenMac/Views/SidebarView.swift` | Existing sidebar List with truthful attention accessory, selection/accessibility and preserved drop surfaces |
| `Apps/MuxHavenMac/Views/SessionPageView.swift` | Status strip with phase 2 control; remove duplicate identity after phase 1 title is available |
| `Apps/MuxHavenMac/Views/LaunchPanel.swift` | Radio-group Picker in existing Form; retain state, asynchronous lookup, validation, context and Start/Cancel paths |
| `Apps/MuxHavenMac/Views/NativeHarnessPicker.swift` — conditional only | Narrow AppKit radio bridge only if native SwiftUI Picker fails unavailable-option semantics on a supported OS |
| `Apps/MuxHavenMac/Strings.swift` | New subject-specific copy and accessible descriptions using existing resource-bundle resolution |
| `Apps/MuxHavenMac/Resources/en.lproj/Localizable.strings`, `Apps/MuxHavenMac/Resources/zh-Hans.lproj/Localizable.strings` | Add matching localized keys together with each owning UI task |
| `Apps/MuxHavenMac/Demo/DemoTerminalHost.swift` | Extend existing synthetic seed cases for visual verification only; retain DemoBanner, fake-process behavior, and separate demo preferences |
| `docs/superpowers/reports/2026-10-23-macos-native-ui-refinement-acceptance.md` — created during execution | Per-case environment, result, evidence, existing limitation/regression classification and remaining checks |

**Read-only integration boundaries:** `Apps/MuxHavenMac/MuxHavenMacApp.swift`, `Apps/MuxHavenMac/AppDelegate.swift`, `Apps/MuxHavenMac/AppModel.swift`, `Apps/MuxHavenMac/AppModel+Organization.swift`, `Apps/MuxHavenMac/AppModel+Attention.swift`, `Apps/MuxHavenMac/Notifications/AttentionNotifier.swift`, `Apps/MuxHavenMac/Views/FolderPicker.swift`, `Apps/MuxHavenMac/Views/SettingsView.swift`, and `Apps/MuxHavenMac/Terminal/TerminalAttachmentView.swift` are inspected and exercised, not scheduled for semantic changes. Settings/FolderPicker already provide the native controls this design needs. A directly observed layout/accessibility issue may justify a narrowly reviewed UI adjustment; it does not authorize altering their behavior.

`Package.swift`, dependency pins, Core/Host/Ingress production sources, adapters, hook, and packaging scripts have no planned modifications. No new model/service layer is needed. New view types remain internal to the existing executable target; source discovery requires no manifest change.

## 3. Verification protocol

### 3.1 Automated checks

Run all commands from the repository root. These are future execution instructions, not commands run during plan preparation.

At baseline and after each coherent phase containing Swift changes, run the repository-required checks:

```sh
swift test
swift build
swift build --product MuxHavenMac
git diff --check
```

PASS requires exit status 0 and inspection of the output: no failed tests/build errors and no whitespace errors. Preserve logs in a local execution scratch location; summarize counts and the actual revision in the acceptance report. Do not reuse historical test counts. Include new untracked files in the final whitespace/diff review because ordinary `git diff` omits them.

Use the relevant existing suite while diagnosing a failure, then run the required phase checks after the fix. Existing coverage includes:

| Suite/file under `Packages/MuxHavenCore/Tests/MuxHavenCoreTests/` | What it protects | Owning phase |
| --- | --- | --- |
| `StatusPresentationTests.swift` | `endedKeepsOnlyAnOutcome`, `lostMonitoringWins`, `codexBeforeCompletionIsCompletionOnly`, stale labels | 2 |
| `NeedsYouTests.swift` | Waiting/stale behavior, unread outcomes/hints, ended history, oldest reason and freeze helper | 2, 3 |
| `SessionGroupingTests.swift` | Assignment, pinned/creation order, ended separation, empty workspaces | 3 |
| `WorkspaceOperationsTests.swift` | Claim, delete/move destinations | 3, 5 |
| `LaunchRequestTests.swift` | Empty/relative directory, missing tool, unsupported first prompt | 5 |
| `PreferencesTests.swift` | Existing persistence fields, defaults and round-trip behavior; native restart behavior still needs L06/N04 | 3, 5 |
| `NotificationPolicyTests.swift` | Visibility, mute, burst combination, deduplication | 6 |

For example, `swift test --filter StatusPresentationTests` must select that suite and pass, not merely report zero selected tests. These suites protect current data contracts; they do not test new SwiftUI views or prove native focus/drop behavior.

There is currently no Mac-app unit/UI-test target. Do not add a framework or move UI policy into Core just to test layout. For presentation-only changes, use a recorded before/after native case. If implementation reveals an approved behavioral change, define a focused regression in the owning existing test suite before changing it; a new Core/Host contract or unresolved behavior outside this plan requires separate review. Do not write tests that only mirror view composition or weaken existing assertions to match the redesign.

### 3.2 Native execution and evidence

- Demo launch for UI-only review after a successful build: `MUXHAVEN_DEMO=1 swift run --skip-build MuxHavenMac`. Record the path/revision; DemoBanner must remain visible. Demo proves layout and simulated interactions, not real provider reporting, PTY lifetime, or notifications.
- Use the existing `DemoTerminalHost.seed(around:) -> [TerminalSessionID: Entry]` to add synthetic status fixtures in phase 2, keeping its signature and fake Host boundary. No hidden production scenario switch or new settings screen.
- Real-terminal checks use controlled local Shell sessions in an execution scratch directory, never the user's long-running work. Real provider sessions remain user-operated under existing project rules.
- A bare executable has no notification bundle identity. For notification/lifecycle acceptance use the existing `scripts/build-app.sh` without `--install`, then the resulting `build/MuxHaven.app` in a coordinated local test session. This assembles a local bundle; it is not release/install acceptance. Do not replace a running user's application or terminate active work to obtain a screenshot.
- Capture the application window, case ID, language, appearance, OS/SDK, source state, result, and relevant focus/route conditions. Use synthetic titles and output; do not put sensitive transcripts in evidence.
- Use PASS / FAIL / BLOCKED / NOT RUN. An observed pre-existing limitation is recorded with the actual result and its baseline reference, not hidden by a visual pass.
- Split each composite case into individual observations in the report (for example V03 permission, mute, burst, and click routing). PASS applies only when every required observation has evidence. Attach a source fingerprint/owned diff to screenshots from a dirty tree; HEAD alone cannot identify the tested code. If a case needs a control introduced later, record its baseline as not yet available, not as a baseline defect; record its first implementation result in its owning phase.
- Require macOS 26 native execution and macOS 14 minimum-version execution. If macOS 14 is unavailable, record compatibility as BLOCKED; compiling a macOS 14 deployment target on 26 is only API/build evidence.
- Native acceptance is manual evidence under the existing V0.x process. New UI changes invalidate the affected cases, not every unrelated provider check.
- Run latency-dependent launch cases in the demo app, which still uses existing lookup/validation but does not execute a harness. Use an observable asynchronous lookup interval while the main thread remains responsive. Pausing the whole process in a debugger does not prove that Cancel can be clicked during a live operation. Do not add production timing flags, change task ownership, or add a launch coordinator for test convenience. If timing cannot be reproduced, record NOT RUN/BLOCKED. Provider trust prompts and actual provider execution remain user-operated.
- Separate form validation from Host launch failures: `LaunchRequest.validated` checks empty/relative paths and tool availability; the real Host validates the actual directory. Demo creation does not prove that a missing absolute directory fails. Use a controlled real Shell for that negative case and verify no session is adopted.
- Preserve the user's test environment: record initial language/appearance/profile and app preferences before a test changes them, restore only values changed by the test, and never reset provider trust, notification permissions, user shell files or the entire preferences store for a clean screenshot. Profile comparisons use user-operated existing profiles or separately controlled fixtures, not an unannounced global Terminal preference change.

### 3.3 Fixture and transition evidence

Phase 2 extends seed data only. It does not change demo tick/input/attachment behavior, bypass `ReadState.observe`, fabricate notification success, or directly write unread flags. Use the same fixture definitions before/after a UI change; changing fixture data is not evidence of a UI regression or fix.

| Fixture/evidence family | Required inputs and observation |
| --- | --- |
| Agent labels | No activity; idle with and without `.started` capability; working; retrying; waiting; completed; failed; cancelled; lost/disconnected. Verify all StatusLabel outcomes, not just the most prominent colors. |
| Historical/optional data | Fresh/stale waiting and stale completed/failed/cancelled; absent `since`; ended non-outcome; ended retained outcome with live Shell; ended retained outcome plus monitoring loss; previous Agent differs from launch tool; nil/zero/nonzero exit code; each non-running process state. |
| Unread versus attention | Initial completed/failed and positive attention sequence become unread through ordinary catalogue observation; opening the corresponding session clears read state only under the existing window/route guard. Fresh wait may remain in Needs you afterward. A newer hint requires a genuinely newer sequence; reusing one snapshot cannot demonstrate a new transition. |
| Group/order | Use distinct timestamps and at least two attention groups to show newest-attention group ranking versus oldest-needing-you action. Include pinned/live/ended records and an empty workspace. A repeated Cmd-J on an unresolved oldest wait can select the same session; it is not a carousel. |
| Lifecycle transitions | Existing rename, move, end and forget operations exercise stable targets; existing demo ticker can supply catalogue refreshes. If arbitrary activity/title transition injection is unavailable, record that subcase as blocked or use an observable user-run source; do not claim static seed rows prove dynamic updates. |

Synthetic visual states validate presentation only. System notification delivery requires the bundled-app observation in V03, and actual terminal attachment/input requires T01–T03. If a new test harness becomes necessary to supply a missing transition, specify it separately before expanding this UI plan.

## 4. Phased tasks

### Phase 0 / Task 0: Establish baseline and scope boundaries

**Files:** Read the revised spec, `AGENTS.md`, source files in section 2, existing Core tests and historical acceptance report. Create the new acceptance report named in section 2. No application edits.

**Interfaces:** Consumes existing working-tree source and the spec's sections 15/17. Produces the acceptance case register and baseline evidence used by every later phase.

- [x] Record `git status --short`, `git rev-parse HEAD`, `swift --version`, `xcodebuild -version`, and `sw_vers`. Record existing dirty/untracked paths and preserve their contents. If execution needs another checkout, it must include the reviewed local changes intentionally; a fresh remote-default worktree is not an equivalent baseline.
- [x] Create the acceptance report with all case IDs from this plan, initially NOT RUN, and separate baseline results from post-change results.
- [x] Run the four commands in section 3.1; classify baseline failures before touching UI. Do not use a broad dependency/toolchain upgrade to make this plan pass.
- [x] Capture Home/sidebar, a session, launch form and Settings at 1100 × 720 and the minimum window size; record baseline New primary action, Cmd-W scope, read-state transitions and Start-then-Cancel behavior where reproducible.
- [x] Record old Phase 2 failures/blockers as historical open evidence, not newly reproduced failures. Note missing local environments/provider evidence explicitly.
- [x] Review the baseline record and source exclusions. Proceed only with a reproducible baseline and no unidentified destructive prerequisite.

**Exit criterion:** The executor can distinguish a new UI regression from existing behavior. No app file has changed in this phase. Do not mark uncertain baseline checks successful.

### Phase 1 / Task 1: Native window identity and global toolbar

**Files:** Create `Apps/MuxHavenMac/Views/MainWindowToolbar.swift`; modify `Apps/MuxHavenMac/ContentView.swift`, `Apps/MuxHavenMac/Views/HomeView.swift`, and localization files only as needed. Inspect `Apps/MuxHavenMac/MuxHavenMacApp.swift` and `Apps/MuxHavenMac/AppDelegate.swift` without changing scene/command/quit ownership.

**Interfaces:** `MainWindowToolbar(model: AppModel)` conforms to `ToolbarContent`. It consumes `sessionsNeedingYou`, `openNextNeedingYou()`, `showLaunchPanel(group:)`, `newShell() async`, `newShellInFolder() async`, and `workspaceNamePrompt`. It creates no observable state or window scene. ContentView owns route-specific title/subtitle composition from the current display name/group/branch.

- [x] Record W01–W03 source/action baseline and observed native paths before moving controls; the acceptance report explicitly lists baseline combinations not interactively repeated.
- [x] Implement the shared toolbar with nonzero Needs you and `Menu` with a primary action for New. The menu retains instant Shell, Shell in a chosen folder and New workspace; body click opens the existing panel. Retain existing menu commands and shortcuts as defined by the app scene.
- [x] Attach the toolbar and `navigationTitle`/`navigationSubtitle` to the existing split-view/detail structure. Home uses Home/MuxHaven; a session uses its current name and available group/branch. Truncation must leave full identity accessible.
- [x] Remove Home's duplicated title/action header in the same change. Retain the sidebar New action and empty-state actions. Keep all ContentView alerts, sheet, DemoBanner, key observer, translucency bridge and `showWindow` initialization.
- [x] Start with automatic system toolbar grouping. Add `ToolbarSpacer` only if observed group separation needs it, guarded for macOS 26; the older-system branch preserves all commands. Do not customize traffic lights or remove the system sidebar toggle.
- [ ] Run section 3.1 checks and W01–W03; capture the native toolbar in both routes and at minimum width. Builds/tests, W01/W03 and W02 geometry/title/AX checks pass; W02 alternate-app activation cycle awaits manual confirmation. Captures are saved.
- [x] Review only phase-owned diffs and record the checkpoint. Do not stage/commit without authorization.

| Case | Procedure and expected result |
| --- | --- |
| W01 | Click New body and menu indicator independently; use all menu actions and Cmd-N/T/Shift-Cmd-T/0/J, Control-Cmd-S and Cmd-comma. Each invokes its existing path exactly once. At zero attention no empty toolbar group remains; nonzero action opens the oldest needing session, including reselecting an unresolved oldest wait. |
| W02 | Resize to 820 × 520, vary sidebar 200–320, switch Home/session, activate another app, return, and show Settings. Title truncation and overflow preserve reachable commands and readable active/inactive selection; sidebar toggle remains usable. |
| W03 | On a controlled session, use Cmd-W and the close button separately; main-session Cmd-W returns Home and close keeps the app alive. Exercise Cmd-W while Settings/sheet is focused and record the existing monitor limitation without silently correcting it. |

**Exit criterion:** Native chrome replaces the Home header without changing routes, actions, dialogs, or window lifetime. Session's duplicate content identity is removed in phase 4, after its shared status control is ready.

### Phase 2 / Task 2: Shared status, native details and attention presentation

**Files:** Modify `Apps/MuxHavenMac/Views/SessionVisuals.swift`, `Apps/MuxHavenMac/Views/HomeView.swift`, localization files and `Apps/MuxHavenMac/Demo/DemoTerminalHost.swift`; create `Apps/MuxHavenMac/Views/SessionStatusView.swift`; integrate `SessionStatusControl` into the current Home rows for early native verification. Read Core status/read types without modifying them.

**Interfaces:** Preserve `StatusBadge(activity: HarnessActivity?)`, `ProcessLabel(state: TerminalProcessState)`, and `StatusDot(session: TerminalSession)`. New `SessionStatusControl(model: AppModel, terminalID: TerminalSessionID)` is a View with local popover-presentation state. Its private `SessionStatusDetails(model:terminalID:)` resolves the latest record from the model. New `SessionAttentionIndicator(model: AppModel, terminalID: TerminalSessionID)` is a read-only View used by Home and sidebar; it distinguishes a current attention need from actual unread data. No control calls `store.markRead`, mutates the route, or caches a second status model.

- [ ] Extend only the existing demo seed data with the complete fixture families in section 3.3. Use synthetic content and existing `TerminalStatus` fields/capabilities; seed positive attention sequences and let existing model observation create unread state. Do not change the demo Host's tick/attachment/input behavior or simulate provider support it lacks.
- [ ] Record D01–D03/S01 with those cases and run the existing status/read suites. Missing status detail is a recorded UI gap, not an excuse to expect unrelated Core tests to fail.
- [ ] Refine StatusBadge/ProcessLabel to compact semantic text and minimal markers. Keep StatusLabel precedence, textual stale qualification, optional state-age timing, and existing StatusDot semantics. `ProcessLabel(state:)` must still render every supplied process state; Home's caller decides whether routine `.running` is redundant. Show it inline when needed to distinguish an ended Agent from its still-live terminal. Do not hide `.running` globally or hide starting/terminating/exited/failed-to-start states. Details and the session strip always expose actual process state.
- [ ] Implement the native status button and anchored `.popover`, using `LabeledContent`, selectable Text and help where suitable. Display current/previous Agent source, status, relevant monitoring capability, process, eligible attention/title, launch directory, group and known branch. Explain completion-only/unmonitored/lost capability using existing data rather than exposing an unexplained raw bit set. Missing information is omitted or neutrally explained; no raw diagnostic exposure. When integrating into the existing Home row, make navigation and details sibling buttons immediately; do not temporarily nest the status button inside the existing navigation Button while awaiting phase 3.
- [ ] Resolve the popover by session ID on updates. Dismiss if the ID disappears, return focus to an existing trigger on dismissal, and retain the existing key-window/snapshot read policy. A Home details click must not open the terminal.
- [ ] Implement the attention accessory from existing read data/`needsYouSince`. An unread outcome requires current Agent state completed/failed and non-nil `read.unreadSince`; an unread hint requires `status.attentionSequence > read.readAttentionSequence` and non-nil `read.attentionNoticedAt`. These conditions can retain ended history as NeedsYou does. A fresh wait alone receives an attention indication, not Unread. Use a standard Label/Text first; `.badge` is optional only if its sidebar meaning and accessibility remain truthful. Do not invent a count of 1 or use a stale stored timestamp without its current-state guard.
- [ ] Add corresponding English/Chinese copy in the same change. Preserve resource-bundle loading and parameter types. Use the spec's Agent/terminal/last-known distinctions, including a nil-code terminal-ended label.
- [ ] Run section 3.1 checks, D01–D03/S01, and L01's row-body/status-button observations on the current Home row. Smoke-test the existing session page with a controlled Shell: typing, title/status redraw, resize and Home/back must preserve input/attachment as specified by T01/T02. The new session popover part of T03 remains for phase 4. Record the checkpoint diff.

| Case | Procedure and expected result |
| --- | --- |
| D01 | Inspect every fixture above, including ended outcome plus monitoring lost and launch Shell with a retained OpenCode result. Label precedence matches StatusLabel; historical producer is not mislabeled Shell; no invented success, approval subtype, heartbeat, numeric exit code or live timer. |
| D02 | Open details for long Chinese/English title/path/reason, absent reason and stale/ended activity. Full existing sanitized data is readable/copyable and accessible; stale text is qualified, ended attention is not revived as a current request. |
| D03 | While details are open, update title/status, move or forget the target using existing model operations, and dismiss with Escape. The target remains the same ID or the popover closes; Home route/read state is not explicitly changed. On a session route later, existing key/snapshot read clearing still applies. |
| S01 | Compare Needs you before/after viewing fresh wait, unread completion/failure, unread hint and ended history. Fresh waiting can still need attention after reading; a new indicator never changes the model count or notification policy. |

**Exit criterion:** Shared views expose existing state correctly and the popover is usable natively. Demo state coverage is not claimed as real adapter/notification acceptance.

### Phase 3 / Task 3: Native Home collection and sidebar refinement

**Files:** Modify `Apps/MuxHavenMac/Views/HomeView.swift`, `Apps/MuxHavenMac/Views/SidebarView.swift`, and localized copy for active-terminal counts/reasons/help. Reuse phase 2 views and existing shared menu actions.

**Interfaces:** Retain `HomeView(model:)` and `SidebarView(model:)`. Replace private GroupCard with `HomeGroupSection(model: AppModel, section: GroupSection): View`. Its `expanded` binding maps directly to `model.collapsedGroups`; its Ended disclosure is local UI state. Keep `SessionRow(model:session:showBranch:)` and `PreviewLines(model:terminalID:)` responsibilities inside HomeView.swift. Consume unchanged `model.sections`, `drop(_:on:)`, `move`, group/session actions and UUID drag payloads.

- [ ] Record L01–L06 on the existing collection. Note sidebar versus Home hover behavior separately.
- [ ] Replace the Home card ScrollView with one `.inset` List. Use native Section boundaries and explicit DisclosureGroup for each Home group without duplicate headers; keep each session individually identifiable as a List row. Keep the existing sidebar `.sidebar` List and Section expansion.
- [ ] Keep automatic native scroll-edge/background behavior, quiet separators and system metrics. Do not introduce zebra striping, card borders, custom fading overlays, global `scrollContentBackground(.hidden)`, or mirrored terminal backgrounds. Keep normal rows compact; exceptional reasons may wrap to two lines at minimum width rather than clipping or shrinking the font. Preserve existing Home/help lifetime explanations without adding a permanent terminal footer.
- [ ] Compose group header disclosure, icon/name, mute, unambiguous branch, active-terminal count when nonzero, New here and More. Preserve `runningCount` semantics (starting/running/terminating), group ranking, pinned/creation order and separate ended order; do not add sorting or hover-freeze state.
- [ ] Compose each Home row with sibling primary navigation and status buttons, suitable native styles and stable IDs. Apply the spec's normal one-line density and exception second lines; show eligible unread hints even when the Agent state would otherwise be compact. Derive the description from `session.attentionText`, otherwise the sanitized terminal title, suppressing duplication of the display name; neutral exception explanations must not present a title as a verified failure cause. Do not nest buttons or replace keyboard activation with a tap gesture.
- [ ] Preserve context menus, String UUID dragging and all supported drop surfaces: header, among rows, empty workspace, collapsed group header. Keep Move to as the keyboard alternative. Do not introduce arbitrary `onMove` reordering or accept external command/path text.
- [ ] Reuse pinned previews with at most three lines and the existing approximately one-second polling. Ensure collapse/removal cancels their tasks; observe offscreen List lifetime instead of assuming virtualization cancels tasks. Do not attach a second terminal for preview rendering.
- [ ] Replace the empty Home composition with ContentUnavailableView and both existing New session/instant Shell actions. An empty workspace remains a group/drop target.
- [ ] Add the phase 2 accessory to sidebar rows, retain pins, native selected/inactive contrast and full accessible names. Keep Home/session route tags; exclude the New action from selection with native selection control if required. Preserve sidebar-only hover freezing and flat live-then-ended sidebar rows.
- [ ] Verify L06 persistence through the existing preferences path, without adding Home Ended-state persistence, automatic session restoration, or a migration. Restore only test-owned preference changes afterward.
- [ ] Run section 3.1 checks and L01–L06, including a manual physical drag if automation cannot generate a valid native drag. Record any blocked native case rather than treating synthetic pointer motion as sufficient.
- [ ] Review the phase diff and density captures against the accepted direction; record a checkpoint without automatic staging/commit.

| Case | Procedure and expected result |
| --- | --- |
| L01 | Click row body, status, group disclosure, New here and More independently, then repeat with keyboard. Only the intended action fires; navigation is single-click; opening details does not also navigate; New is not a sidebar route. |
| L02 | Collapse a group in each surface; Home/sidebar outer state agrees. Home Ended disclosure is separate and initially collapsed; sidebar ended rows remain flat. Collapsing does not stop sessions or change membership/read state. |
| L03 | Compare two groups with distinct attention timestamps, pinned/live/ended creation order, and empty workspace placement; distinguish newest-attention group ranking from oldest-session Cmd-J. Observe updates over sidebar versus Home where a real transition is available. Sidebar freeze matches baseline, Home adds no new freeze; selection/menus/popover stay attached to IDs. Static seeds alone do not pass the update subcase. |
| L04 | Drag a known session onto each supported surface and use Move to; drop unrelated text/path as a negative case. Only valid sessions change group, no launch or arbitrary reordering occurs. Verify ended-only workspace delete and claim/release defaults through existing menus. |
| L05 | At 1100 × 720 and 820 × 520 in both languages, review normal/exception/stale/pinned rows, empty Home/workspace and long branch/title. Ordinary rows stay near the target density; one/two-line reasons remain legible. Pin/unpin, collapse/remove and scroll out/back: previews stay at three sanitized nonempty lines, failed/empty reads remain blank, and polling does not duplicate. Use task/Host-call observations for cancellation claims; screenshots alone cannot prove them. |
| L06 | With test-owned groups/preferences, save outer collapse, mute, workspace name/claim and recent/last launch choices, then quit/reopen the same test instance. Existing persisted values survive; Home Ended expansion remains local and terminal sessions are not restored by this UI change. Use recreated sessions/retained group keys to verify collapse where needed. Do not mistake regenerated demo IDs or seed data for restored real sessions. |

**Exit criterion:** Native List provides the approved density with working row controls and drop targets. If native composition loses a required interaction, fix the view composition before continuing; do not change model semantics to accommodate it.

### Phase 4 / Task 4: Compact session strip and terminal integration

**Files:** Modify `Apps/MuxHavenMac/Views/SessionPageView.swift`; inspect `Apps/MuxHavenMac/ContentView.swift` and `Apps/MuxHavenMac/Terminal/TerminalAttachmentView.swift` integration without changing Host/renderer identity or focus APIs.

**Interfaces:** Retain `SessionPageView(model: AppModel, terminalID: TerminalSessionID)`. Use `SessionStatusControl(model:terminalID:)` from phase 2 and existing `ProcessLabel`/`SessionActions`. Preserve `TerminalAttachmentView(host:terminalID:profile:)`, `.id(ProfileKey(profile))`, and ContentView's `.id(terminalID)` route boundary.

- [ ] Record T01–T03 with a controlled local Shell before altering the session header; distinguish actual terminal input from demo echo.
- [ ] Remove the duplicate content title/group/branch now supplied by phase 1. Keep a compact strip for tool, Agent status/details, actual process state and More; terminal fills remaining space.
- [ ] Preserve the existing terminal view subtree, profile recreation rule and window bridges. No changing `.id` based on title, timer, state, popover or count; no extra interactive terminal, glass layer, padding trick that sends tiny grids, or SwiftUI focus substitute for the AppKit first responder.
- [ ] Verify native popover/launch-sheet dismissal restores appropriate focus, and preserve Cmd-W returning Home in the main-session context. Record the existing Settings/modal command-scope limitation without fixing AppDelegate in this phase.
- [ ] Run section 3.1 checks, T01–T03 and the relevant real-terminal resize/connection suites if diagnosing a regression; record the checkpoint.

| Case | Procedure and expected result |
| --- | --- |
| T01 | In a controlled Shell, type and paste distinct harmless markers, exercise supported terminal mouse/selection input, rename and change the title through existing Shell output, open/dismiss details, switch Home/back and resize. In a demo/user-observed Agent session separately, observe status/timer refreshes; a plain unmonitored Shell cannot prove Agent-timer behavior. Cosmetic updates do not remount the attachment or lose/reorder input; route/profile changes retain existing boundaries. Use debugger/local attachment observations where UI evidence alone is insufficient. |
| T02 | Resize/minimize/restore, resize sidebar, switch between opaque/translucent existing Terminal profiles and return from Settings. No new hidden/tiny resize, palette overwrite, duplicated attachment, input-order change or missing backdrop. |
| T03 | Open/dismiss launch sheet and details via mouse/Escape, reactivate main window and use Cmd-W. Focus reaches the appropriate existing trigger/terminal; no keys leak to a dismissed form. Read clearing follows the key-main-window plus session-route guard, not a new focus/occlusion policy. |

**Exit criterion:** The terminal gains space without a lifecycle, palette, focus or input regression. Demo-only execution cannot satisfy this phase's terminal gate.

### Phase 5 / Task 5: Native launch form, menus and Settings audit

**Files:** Modify `Apps/MuxHavenMac/Views/LaunchPanel.swift` and associated localized help if required. Read `Apps/MuxHavenMac/Views/FolderPicker.swift`, `Apps/MuxHavenMac/Views/SettingsView.swift`, `Apps/MuxHavenMac/AppModel+Organization.swift` and existing dialogs/actions. Conditional new `Apps/MuxHavenMac/Views/NativeHarnessPicker.swift` only after the native SwiftUI attempt fails N01.

**Interfaces:** Keep `LaunchPanel(model: AppModel, context: LaunchPanelContext)` and existing local `harness`, `directory`, `workspace`, `found`, `problem`, `launching` state. Preserve `choose(_:workspace:)`, `browse() async`, `locateHarnesses() async`, and `start()` behavior. Picker binds the existing `HarnessKind`; do not add a new provider-availability model. If needed, the fallback interface is `NativeHarnessPicker(selection: Binding<HarnessKind>, availability: [HarnessKind: Bool]): NSViewRepresentable` using AppKit radio buttons and the same binding/disabled semantics.

- [ ] Record N01–N04 and run existing LaunchRequestTests; availability/lookup behavior is additionally covered by the existing `HarnessLocatorTests` when diagnosis requires it.
- [ ] Replace manually drawn radio circles with `Picker(...).pickerStyle(.radioGroup)`, keeping all four choices and installation/lookup explanations. Pending options stay selectable; only known-missing options disable selection. Keep an unavailable remembered choice without automatically switching provider. Preserve user-selection error clearing through the selection binding/action, not an availability-change observer. Check reselecting the same enabled choice after an error; if native Picker does not deliver that action, record the difference and resolve it within the native control choice instead of silently retaining a stale error.
- [ ] Test unavailable-option behavior with mouse and keyboard on macOS 26 and 14. If native SwiftUI cannot maintain it, document the failure and use the narrow AppKit native-radio fallback above; do not keep drawn circles or silently relax the disabled rule. Do not implement both paths without evidence of need.
- [ ] Keep the grouped Form, approximately 520-point starting width, directory TextField, recent Menu, Browse NSOpenPanel and conditional workspace Picker. Allow height/scroll adaptation when help/errors would clip; preserve default/cancel buttons and their validation paths.
- [ ] Preserve group/current-session/last-directory prefill precedence, tilde expansion, workspace overrides, missing/invalid errors, the current panel's Start guard and terminal route/focus on success. Keep first prompt hidden. Only Start is disabled by `launching` today: do not disable the entire form, Cancel or otherwise available choices, add a cross-panel/global launch lock, auto-switch providers or change lookup/cache, task ownership or cancellation semantics. Edits and dismiss/reopen during a pending request are baseline behaviors to observe, not new guarantees to invent or fix here.
- [ ] Audit existing native alerts, destructive roles, menu claim Toggles, end/forget eligibility and workspace deletion destinations; retain them. Confirm Settings grouped Form/Toggle and restart explanation remain usable. Instant Shell errors still use the existing alert, not the launch sheet.
- [ ] Run section 3.1 checks, N01–N04, native field/radio keyboard checks and localization/resource lint; record the checkpoint.

| Case | Procedure and expected result |
| --- | --- |
| N01 | With lookup pending, select a tool and press Start; with a tool missing, try mouse/keyboard selection and reopen a remembered unavailable choice. Select/reselect an enabled choice after an error and observe error clearing. Preserve lookup/validation, disabled choices, selectable installation-command text and help; no automatic provider replacement or first-prompt field. |
| N02 | Open from populated/empty workspace and session; choose recent workspace, ordinary recent directory and Browse; cancel Browse; test spaces/Chinese/tilde and empty/relative input. Workspace override changes only on explicit workspace choice; Browse stays directory-only/single-selection with native folder creation and cancellation as a no-op. Separately use real Shell with a nonexistent absolute directory to verify Host launch-error routing and no adopted placeholder; demo success cannot pass that negative case. |
| N03 | Press Start repeatedly, edit available fields/choice while pending, then dismiss/reopen; use Return/Escape. Compare request/result behavior to baseline, including a late old-task completion affecting the current panel/route. Duplicate starts are guarded within the original panel only. No new global lock, form disabling or cancellation guarantee. Record existing races; do not repair them as styling. Verify successful Shell launch opens its terminal with working keyboard focus. |
| N04 | Exercise rename, End, Forget, claim with default Don't move, release, delete empty and ended-only workspaces, Settings integration/restart and instant-Shell failure. Existing defaults/destinations/errors and remembered choice persist; no new permission prompt, preference section or hidden command. Integration remains effective only after restart; actual provider monitoring is a separate user-run subcase, not proved by demo data. |

**Exit criterion:** The panel uses real native choice controls without changing discovery, validation or launch semantics. A current lifecycle limitation remains documented; repairing it is outside this UI task.

### Phase 6 / Task 6: Integrated acceptance and review handoff

**Files:** Update the acceptance report. Fix only directly demonstrated UI regressions in the owning phase's files, then rerun its relevant cases and required build/test checks. No packaging/adapter/Host expansion.

**Interfaces:** Consumes all phase case results and the spec's section 15 matrix. Produces a source-bound acceptance record with remaining blockers and a reviewable final diff; no release or installation claim.

- [ ] Run final section 3.1 commands on the final source state. Do not repeat unchanged successful checks solely to accumulate evidence; repeat after changes/failures as necessary.
- [ ] Run `plutil -lint` on each `Localizable.strings` file and inspect matching new keys/format arguments. Exercise both languages; successful lint does not prove translated text fits.
- [ ] Execute V01–V05 below, carrying forward unchanged phase evidence where appropriate and rerunning affected cases after fixes.
- [ ] Compare the final diff with phase 0, including untracked files. Confirm no unintended changes to Core/Host/Ingress, manifest/dependencies, AppDelegate monitor, notifications policy, preference schema, first-prompt capability or terminal identity. Do not absorb unrelated dirty files into this work.
- [ ] Complete the report: actual OS/build/source state, command outcomes, per-case screenshots/observations, known limitations, BLOCKED/NOT RUN items and user-run checks. Keep original Phase 2 report historical; link new evidence rather than rewriting old failures as passes.
- [ ] Deliver the reviewable diff and acceptance report. Keep staging/commit, installation, release and any separately scoped behavioral fixes outside this task unless explicitly authorized later.

| Case | Procedure and expected result |
| --- | --- |
| V01 — Native appearance/compatibility | macOS 26 light/dark, active/inactive; macOS 14 fallback; both window sizes and sidebar extremes. Native toolbar/list/radio/popover behavior works without duplicate chrome, unsupported APIs or terminal overlays. |
| V02 — Accessibility/localization | Keyboard-only traversal, VoiceOver, English/Chinese, Increase Contrast, Reduce Transparency, Reduce Motion. Name/state/unread/pin/mute/disclosure/missing-tool controls are labeled and operable; selected text stays legible; timer/preview updates do not repeatedly announce whole lists. |
| V03 — Notifications/Dock/read | In the bundled local app, record existing permission state and observe fresh wait/outcome/hint, mute/unmute, burst, single/combined click and closed-main-window reopening as separate subcases. Include a now-unavailable notification target and oldest-attention fallback. A bare-executable subcase confirms missing-bundle handling and Dock updates without calling it notification delivery. Fresh-consent timing/options need source inspection plus a legitimately available unconsented environment; never reset permissions for the test. Preserve counts and no toolbar-triggered prompt. Unobservable delivery is BLOCKED; screen sharing may prevent banner verification. |
| V04 — Lifetime/terminal/settings | Controlled real Shell: close/reopen, main-session Cmd-W, Cancel quit, confirmed Quit, end/forget, profile refresh, integration setting/restart. Closing does not end processes; explicit quit keeps its native warning/shutdown. Do not use active user work to exercise Quit. |
| V05 — Scope and existing limitations | Recheck Start-then-Cancel/reopen and Cmd-W with Settings/sheet/popover; compare against baseline. Preserve original limitations in the report, identify new regressions separately, and separately review behavioral corrections. Confirm DemoBanner on Home and session routes after all chrome changes. Do not claim UI work resolves outstanding provider acceptance failures. |

**Exit criterion:** Required cases have current, reviewable evidence. Missing older-OS, physical interaction, notification or real-provider evidence remains explicitly blocked/pending; a completed code diff alone is not full acceptance. Human daily-use acceptance and release gates remain separate.

## 5. Requirements coverage and checkpoint policy

| Revised design sections | Plan owner |
| --- | --- |
| 1–2: accepted direction, scope, prototype boundaries | Global constraints; phases 0 and 6 |
| 3–4: native mapping, window/title/toolbar and lifetime | Phases 1, 5, 6; read-only AppDelegate boundary |
| 5–6: sidebar, Home density, controls, drops and previews | Phase 3, supported by phase 2 |
| 7: state precedence and read-only details | Phase 2; D01–D03/S01 |
| 8: terminal boundary/focus | Phase 4; T01–T03 |
| 9: attention/read/shortcuts/notifications | Phases 1–4 and 6; S01/W01/T03/V03 |
| 10: launch, menus/dialogs and Settings | Phase 5; N01–N04 |
| 11–12: adaptation/accessibility/localization | Every owning UI phase, integrated V01/V02 and resource lint |
| 13: API availability/compatibility | Phase 1/3/5 checks and V01; no deployment-target increase |
| 14–16: source scope, acceptance and authorization | Sections 2–3, phases 0/6 and plan status |
| 17: audit corrections and existing limitations | RF1–RF5, phase 0 baseline, N03/W03/T03/V05 |

### 5.1 Design acceptance coverage

This maps every acceptance row in design section 15 to an owning phase and concrete cases. Coverage means the requirement has work and evidence assigned; it does not mean the evidence has been collected.

| Design section 15 area | Owner and cases | Evidence boundary |
| --- | --- | --- |
| Native appearance | Phases 1/3/6: W02, L05, V01 | Real native windows, both appearances and activation states |
| Compatibility | Phases 1/5/6: W01, N01, V01 | macOS 14 execution distinct from a deployment-target build |
| Window geometry | Phases 1/3/4: W02, L05, T02 | Both sizes, sidebar extremes and terminal space |
| Density | Phase 3: L05 | All fixture families, ordinary and exceptional rows |
| Long content | Phases 2/3: D02, L05 | Both languages, nil data, truncation/details and wrapping |
| Grouping | Phase 3: L02–L04, L06 | Ordering, shared collapse, membership/mute and existing persistence |
| Row actions | Phases 2/3: L01, L04, D03 | Actual button/menu/disclosure hit testing and native drops |
| Attention | Phases 2/3/6: S01, L03, W01, V03 | Count versus unread, ended/stale reasons and oldest-first action |
| Read state | Phases 2/4/6: D03, S01, T03, V03 | Key-window/route/snapshot guard, with sheets/popovers present |
| Status distinction | Phases 2/4: D01, T01 | Agent/process/monitoring labels and historical producer |
| Launch | Phase 5: N01–N03 | Pending/missing/error/success; real Shell for actual Host failure |
| Capability scope | Phase 5: N01 and source diff | First prompt stays disabled; no provider enablement |
| Menus/dialogs | Phases 3/5: L04, N04 | Existing action availability, defaults and destinations |
| Terminal behavior | Phases 2/4/6: early smoke, T01–T03, V04 | Real Shell, input/paste/mouse, resize, profile and focus |
| Accessibility | Phases 1–6: L01, N01, V02 | Keyboard, VoiceOver and system accessibility settings |
| Settings | Phases 5/6: N04, V04 | Existing Toggle/restart boundary; user-run provider subcase |
| Native disclosure | Phase 3: L01–L02 | Sidebar Section versus Home DisclosureGroup, local Ended state |
| Native radio choices | Phase 5: N01 | Pending/disabled/remembered choice and selection actions on both OS versions |
| Launch context | Phase 5: N02 | Directory precedence, workspace overrides, Browse constraints/cancel |
| Launch dismissal | Phases 5/6: N03, V05 | Pending cancel/reopen compared with actual baseline, not a new cancellation guarantee |
| Window lifecycle | Phases 1/6: W03, V03–V04 | Close versus quit, Cancel quit, notification reopening |
| Cmd-W scope | Phases 1/4/6: W03, T03, V05 | Main window/Settings/sheet/popover; existing limitation recorded |
| List drop routing | Phase 3: L04 | Header/rows/empty/collapsed surfaces and rejected external text |
| Incomplete status data | Phase 2: D01–D02 | Nil code/time/reason, no invented approval or heartbeat |
| Terminal identity | Phases 2/4: early smoke, T01 | Attachment observations distinguish cosmetic updates from route/profile recreation |
| Notification and Dock | Phase 6: V03 | Source/policy tests, bare executable, bundle delivery, permission and click subcases are distinct |
| Demo identity | All UI phases, final V05 | Banner present on Home and session; simulated output remains labeled |

### 5.2 Checkpoints and handoff

Each phase ends with an inspectable checkpoint: owned files, verification results and remaining issues. If a change fails its gate, revise or revert only that phase's owned changes against its saved checkpoint; never reset the entire dirty tree. If commits are later requested, use small phase-scoped commits after verification and stage exact owned paths, not `git add .`.

This plan has been statically checked against the revised specification and current source structure. No implementation phase, app build/test, native acceptance case, commit, installation or release was executed while preparing it. The next artifact to review is this plan; execution remains deferred by the user's instruction.

## 6. Plan review record — 2026-10-23

The seven phases remain appropriate: they follow shared-control dependencies and keep model/Host semantics outside UI work. The review corrected the following execution ambiguities instead of changing the approved design or application code.

| Finding | Plan correction | Basis |
| --- | --- | --- |
| Phase 2's Home integration was not explicit in its file list; phase-local paths could be read as repository-root files | Add HomeView and expand app paths; keep the section 2 ownership map authoritative | Existing Home row implementation and new status-trigger integration |
| Shared status changes could affect the terminal before its designated phase | Add current-row and real-Shell smoke checks to phase 2; reserve new session-popover tests for phase 4 | Shared StatusBadge/ProcessLabel used by Home and SessionPageView |
| Blanket stage gates could conflate known limitations, missing environments and new regressions | Block dependent work on new relevant regressions; retain explicit pending compatibility/notification acceptance while independent work proceeds | Design sections 15/17 and historical Phase 2 blockers |
| Static demo seeds were insufficient proof of transition/cancellation/notification behavior | Enumerate complete fixtures, distinguish static versus dynamic evidence, remove whole-process pause as a Cancel-interaction proof, separate real Host errors | DemoTerminalHost, LaunchRequest, LocalTerminalHost/HostedTerminal and AppModel |
| Shared process presentation could accidentally hide meaningful Running state everywhere | Keep ProcessLabel total; let Home omit only redundant routine Running, preserving Agent-exit/live-terminal distinction and all other process states | Design sections 6/7/8 |
| Native radio conversion could change in-flight editing, error clearing or cross-panel behavior | Preserve per-panel Start guard and editable controls; exercise reselect, pending edits and cancel/reopen; no global lock or cancellation fix | LaunchPanel's existing state/actions and AppModel.launch |
| Persistence, all shortcuts, preview failure/lifetime and some native details had weak explicit coverage | Add L06 and strengthen W01/L05/D01–D02; explicitly cover monitoring capability, folder-panel constraints and automatic native backgrounds | Design sections 3–13; Preferences, FolderPicker and preview task path |
| Large composite cases could imply a pass from only one successful subcase | Require per-observation evidence, source-bound captures and a mapping for every design acceptance row; distinguish missing-bundle and bundled notification evidence | Design section 15; AttentionNotifier and AppModel+Attention |

Static review outcome: every section and all 27 acceptance areas in the revised design have an assigned task/case. No planned step requires changing the existing Core/Host/read/order/notification/launch contracts. New details and accessories are presentation additions explicitly allowed by the design. Native-control behavioral equivalence remains something to demonstrate during execution, especially disabled radio selection, List drop/hit testing, focus, and terminal attachment lifetime; it cannot be guaranteed by this document review.

Launch dismissal/cancellation and application-wide Cmd-W scope remain the previously recorded limitations. Additional races observed during pending edits or panel reopening must be documented against baseline and reviewed separately, not automatically repaired by this plan. All implementation and acceptance checkboxes remain unchecked.
