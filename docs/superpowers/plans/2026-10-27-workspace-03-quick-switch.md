# Quick Switch Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans for native execution, or superpowers:subagent-driven-development if the user selects delegation. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Find and open a loaded session or a small set of existing actions through one keyboard-first panel.

**Architecture:** Put deterministic matching in Core, project current catalogue/group state in AppModel, and present a native Mac panel. Selection reuses current navigation/control/read semantics. No transcript indexing or generic command framework is added.

**Tech Stack:** Swift 6, Foundation, SwiftUI/AppKit, Swift Testing, current PreferencesStore.

**Spec:** [Workspace design §§2,5,8](../specs/2026-10-27-workspace-improvements-design.md); [master](2026-10-27-workspace-improvements.md).

**Status:** Draft for review; no code or runtime acceptance yet.

## Global Constraints

- SwiftPM tools 6.2, Swift 6 language mode, macOS 26+, Apple Silicon.
- Core stays Foundation-only; Host stays free of SwiftUI/AppKit.
- No new third-party dependencies. Use system Git through explicit argv, not shell command interpolation.
- Preserve existing sessions, global harness/shell configuration, notify chains, ingress permissions, generation checks and bounded streams.
- Source identifiers, comments and committed documentation are English. User-facing copy uses Strings and both en/zh-Hans localizations.
- Opening/searching/cancelling cannot send input, change route/control or mark a session read.

## Review Focus

- Chinese/Unicode, mixed-case and multiple search tokens rank consistently without wall-clock ties: Q1.
- Missing/deleted results and stale selection cannot navigate to another session or mutate read state: Q2.
- Legacy preferences and record replacement cannot lose or duplicate recent-session history: Q2.
- Enter/Escape/arrow keys during IME composition do not leak into a terminal or commit unexpectedly: Q3.
- Working/Needs you filters reuse actual status policy rather than guessing provider activity: Q2.

## Task Q1: pure matching and filters

**Files:** Create `Packages/MuxHavenCore/Sources/MuxHavenCore/Navigation/QuickSwitch.swift` and `Packages/MuxHavenCore/Tests/MuxHavenCoreTests/QuickSwitchTests.swift`.

**Interfaces:** `QuickSwitchFilter` cases all/needsYou/working/ended. `QuickSwitchCandidate` is Equatable/Sendable with `id: TerminalSessionID`, `recordID: UUID`, `fields: [String]`, `needsYou: Bool`, `working: Bool`, `ended: Bool`. `QuickSwitchMatcher.results(candidates: [QuickSwitchCandidate], query: String, filter: QuickSwitchFilter, recentIDs: [UUID], limit: Int = 50) -> [TerminalSessionID]`. A shared `matchTier(fields: [String], query: String) -> Int?` returns 0 exact, 1 prefix, 2 substring, 3 ordered-subsequence, nil no match; for multiple tokens use the worst matched token tier, requiring every token to match a field.

- [ ] Add `exactPrefixSubstringSubsequenceOrder`, `allTokensMustMatch`, `chineseAndDiacriticsAreSearchable`, `filtersUseProvidedTruth`, `recentThenUUIDBreaksTies`, `emptyQueryUsesRecents`, and `queryAndResultsAreBounded`. Use fixed UUIDs and assert `results == [exactID, prefixID, substringID, subsequenceID]`, `results.count <= 50`, and a false working flag never passes .working. Queries beyond 256 Unicode scalars equal their clamped form; IDs cannot be duplicated.
- [ ] Observe RED: `swift test --filter QuickSwitchTests`.
- [ ] Implement the deterministic matcher using Foundation folding, bounded input/results and stable ties. No filesystem, timers, actors or provider parsing belongs here.
- [ ] Observe GREEN; commit `feat(navigation): add deterministic session matching`.

## Task Q2: projection, recency and selection ownership

**Files:** Create `Apps/MuxHavenMac/QuickSwitchModel.swift`, `Apps/MuxHavenMac/AppModel+QuickSwitch.swift`, `Tests/MuxHavenMacTests/QuickSwitchModelTests.swift`; modify `AppModel.swift`, `Packages/MuxHavenCore/Sources/MuxHavenCore/Preferences.swift`, and `Packages/MuxHavenCore/Tests/MuxHavenCoreTests/PreferencesTests.swift`.

**Interfaces:** `QuickSwitchAction` initially has newSession/newShell/settings/nextNeedsYou; phases 4/5 extend this explicit enum. `AppModel.openQuickSwitch()` creates a presentation generation, `commitQuickSwitchSelection(_ id: TerminalSessionID)` validates it still exists before navigating. Preferences adds `recentSessionRecords: [UUID] = []`, newest-first, unique, capped at 20. Use SessionRecordID.rawValue when available, else TerminalSessionID.rawValue. Recency updates only on committed session navigation and survives recovery replacing a terminal lifetime.

- [ ] Write tests for old preferences missing the new key, deduplication/cap, save failure and corrupt values following existing decode policy. Project names/branches/groups/harness from existing models; derive Needs you through `NeedsYou.since`, working from observed status/capabilities, ended from process state. Add `searchDoesNotMarkRead`, `disappearedResultDoesNotNavigate`, `recoveredRecordKeepsRecency`, `cancelledPanelDoesNotChangeControl`, and `loadMoreUsesExistingPagination`. Assert route, attention sequence and host input-call count stay unchanged until commit; input-call count remains zero for navigation too. A failed recency save retains navigation but surfaces a nonblocking persistence warning.
- [ ] Observe RED: `swift test --filter 'QuickSwitchModelTests|PreferencesTests'`.
- [ ] Implement generation-safe projection and selection using existing route/read logic, bounded preferences and existing save-error reporting conventions. All filter views share one candidate projection. Search only loaded records, and expose Load more history when `moreHistory` is true. Actions appear only in All, match the query, and count toward the panel's total 50-result bound.
- [ ] Observe GREEN with the same filter plus `RetainedWorkbenchTests|SessionControlTests|NeedsYouTests`; commit `feat(mac): connect quick switch to retained sessions`.

## Task Q3: native keyboard/IME panel and acceptance

**Files:** Create `Apps/MuxHavenMac/Views/QuickSwitchPanel.swift`, `Tests/MuxHavenMacTests/QuickSwitchPanelTests.swift`; modify `MuxHavenMacApp.swift`, `ContentView.swift`, `Strings.swift` and both localization files; update native source inventory and create `docs/superpowers/reports/2026-10-27-workspace-03-quick-switch-acceptance.md` after execution.

**Interfaces:** Bind ⌘⇧P in the app commands. The panel owns query, filter and highlighted result; it calls Q2 only on commit. Save/restore the previous responder and coordinate launch, recovery and quick-switch sheets so only one owns keyboard focus; G4 adds Changes to the same rule. Settings is an existing route, not a sheet. Ignore quick-switch opening while another sheet is active; dismiss quick switch before an action presents another sheet, without dismissing/submitting an active recovery. Use existing presentation state, not a generic modal registry. Use native text input; composition state controls whether Return commits the result.

- [ ] Write failing panel tests: opening does not send ⌘⇧P/characters to PTY; Escape restores the prior route/responder; Enter with marked text stays in text composition; Enter without composition selects the highlighted current result; deleting the selected row does not pick an unrelated row. With launch or recovery already presented, ⌘⇧P leaves its target/responder unchanged, opens no second sheet and makes zero create/recover/input calls. Action-driven handoff dismisses quick switch before opening the next sheet. G4 extends these tests for Changes. Verify actions run once, VoiceOver labels include project/branch/status and both locales resolve all keys.
- [ ] Observe RED: `swift test --filter 'QuickSwitchPanelTests|LocalizationTests'`.
- [ ] Implement native presentation, keyboard selection, clear empty/changed state and focus restoration. Avoid global key interception or synthetic terminal keystrokes.
- [ ] Observe focused GREEN, then full `swift test`, `swift build`, `swift build --product MuxHavenMac` and affected native-inventory checks. Manually exercise Apple Pinyin/Sogou composition, VoiceOver, Escape/Return, 1,000 synthetic loaded records, retained pagination and Host reconnect. Use phase 2 trace to check no material session-switch latency regression.
- [ ] Record automated versus physical acceptance; commit `feat(mac): add keyboard-first quick switch panel` and scoped evidence.
