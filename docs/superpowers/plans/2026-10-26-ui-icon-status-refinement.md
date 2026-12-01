# UI Icon and Status Refinement Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Replace MuxHaven's text status capsules with one monochrome-harness-mark plus status-icon vocabulary. Remove duplicated chrome, and make the sidebar, toolbar, Home, sheets, Settings and Simplified Chinese copy consistent.

**Architecture:**
- **Pure mapping:** `StatusIndicatorSpec` maps `(StatusLabel, TerminalProcessState)` to symbol, tint and motion. It is unit-tested and is the only place status presentation is decided.
- **Shared views:** `StatusIndicator` and `HarnessMark` render that mapping everywhere. Animation is gated by a window-visibility value the model already observes alongside `windowIsKey`.
- **Copy and toolbar state:** window title/subtitle copy and read-only toolbar state move into `AppModel`, so the toolbar is one deterministic `ToolbarContent`.

**Tech Stack:** Swift 6, SwiftUI/AppKit on macOS 26, Swift Testing (`import Testing`) in `Tests/MuxHavenMacTests`.

**Spec:** [`docs/superpowers/specs/2026-10-26-ui-icon-status-refinement-design.md`](../specs/2026-10-26-ui-icon-status-refinement-design.md). Section numbers below (§) refer to it.

## Global Constraints

- **Language and platform:** Swift 6 language mode, SwiftPM tools 6.2, `platforms: [.macOS(.v26)]`. No availability guards are needed for macOS 26 APIs.
- **Dependencies:** no new package dependency, vendored binary or build-script change. Harness marks are SwiftUI `Shape`s in code.
- **Untouched modules:** `MuxHavenCore`, `MuxHavenHost`, `MuxHavenIngress`, `Apps/MuxHavenHook` and `Apps/MuxHavenHostService` are not modified.
- **Status mapping:** status presentation maps existing `StatusLabel`/`TerminalProcessState` 1:1. It never infers Completed from silence, stream loss or a missing busy entry.
- **Harness marks:** always monochrome `.secondary`; color is reserved for status (§4.1).
- **Motion:** continuous motion only for Working, Retrying and Waiting. It is inactive when the window is not visible, Reduce Motion is on, or the state is stale (§4.3).
- **Elapsed time:** minute precision, refreshed by `TimelineView(.periodic(from: .now, by: 60))`. No `Text(_:style: .relative)` remains in the app.
- **Settings:** stays `AppModel.Route.settings` in the main window. No `Settings` scene; Command-comma routes there; Command-W returns Home (§2.4).
- **Sidebar regions:** the three fixed sidebar regions are unchanged (§2.4).
- **Language of code:** identifiers, comments and docs in English. Every new user-facing string gets an English key and a zh-Hans translation.
- **Terminology:** zh-Hans calls a MuxHaven session 会话 and a harness conversation 对话. 终端 appears only where the English key says "terminal" (§11).
- **Checks after every task:** `swift test`, `swift build`, `swift build --product MuxHavenMac`. Never claim a pass without the run output.
- **Manual UI checks:** use a separate local demo bundle (`MUXHAVEN_DEMO=1`). Never replace, quit or drive the user's installed app.
- **Branch and merge:** work on `feat/ui-icon-status-refinement`. The final merge to `main` is a squash merge (`git merge --squash`, then one commit), or GitHub "Squash and merge".

## Review Focus

1. **Launch-time bounce storm:** opening the app or Home with many already-completed sessions must not bounce every icon. Bounce only on a transition observed after the indicator appeared. Pinned by `entryBounceOnlyOnObservedTransition` (Task 1).
2. **Many animated rows and occlusion:** ten Working sessions must not keep animating while the window is miniaturized or covered. Pinned by `motionStopsWhenWindowHiddenReduceMotionOrStale` (Task 1); manual CPU check in Task 12.
3. **Stale states:** stale Waiting must not count as needing attention in group summaries, and must not breathe. Pinned by `groupSummaryCountsLiveFreshWaitingAndWorking` (Task 8) and `staleStatesKeepSymbolButNeverAnimate` (Task 1).
4. **Take-control flash:** the normal connect-then-control sequence must not flash Take control. Read-only must still appear when another window takes control. Pinned by `readOnlyAppearsOnlyAfterItPersists` (Task 6).
5. **Long names:** long or CJK session and project names must truncate in rows, subtitles and the popover without pushing the status icon out of view. Manual check listed in Tasks 4, 6 and 8; ended subtitles pinned by `sessionSubtitleAppendsEndedProcessLabel` (Task 5).

---

### Task 1: Status indicator mapping

**Files:**
- Create: `Apps/MuxHavenMac/Views/StatusIndicatorSpec.swift`
- Test: `Tests/MuxHavenMacTests/StatusIndicatorSpecTests.swift`

**Interfaces:**
- Produces:

```swift
struct StatusIndicatorSpec: Equatable {
    enum Kind: Equatable { case working, retrying, waiting, completed, failed, cancelled, idle,
                                monitoringLost, completionOnly, failedToStart, interrupted }
    enum Tint: Equatable { case blue, orange, green, red, secondary }
    enum Motion: Equatable { case none, variableColor, rotate, breathe, bounceOnEntry }
    let kind: Kind
    let symbol: String
    let tint: Tint
    let motion: Motion
    let isStale: Bool
    let since: Date?
    var showsElapsed: Bool                      // working, retrying, waiting
    static func make(label: StatusLabel, process: TerminalProcessState) -> StatusIndicatorSpec?
    func animates(windowVisible: Bool, reduceMotion: Bool) -> Bool
    static func bouncesOnEntry(previous: Kind?, current: StatusIndicatorSpec) -> Bool
    static func elapsedMinutes(since: Date, now: Date) -> Int
}
```

- [ ] **Step 1: Write the failing tests** in `StatusIndicatorSpecTests` (`@MainActor struct`, `import AppKit`, `import Testing`, `@testable import MuxHavenMac`). Cases:

| Test | Assertions |
| --- | --- |
| `everyAgentStateMapsToItsSymbolTintAndMotion` | With `process: .running`, each row of the §4.2 table: `.working(since: d)` → `progress.indicator`/blue/variableColor, `since == d`; `.retrying` → `arrow.clockwise`/blue/rotate; `.waiting(since:stale:false)` → `hand.raised.fill`/orange/breathe; `.completed(stale:false)` → `checkmark.circle.fill`/green/bounceOnEntry; `.failed` → `xmark.circle.fill`/red/bounceOnEntry; `.cancelled` → `stop.circle`/secondary/none; `.idle` → `moon.zzz`; `.monitoringLost` → `eye.slash`; `.completionOnly` → `circle.dashed` |
| `noIndicatorWithoutMonitoringOrAfterHarnessExit` | `.notMonitored` and `.exited` return `nil` |
| `processExceptionsTakePrecedence` | `.working` with `.failedToStart(reason: "x")` → kind `.failedToStart`, `exclamationmark.triangle.fill`, red, none; `.completed` with `.interrupted` → `.interrupted`, `arrow.counterclockwise.circle`, orange, none |
| `endedProcessShowsNoIndicator` | `.completed(stale: false)` with `.exited(code: 0)` → `nil` |
| `liveTransitionalProcessesKeepAgentIndicator` | `.working` with `.starting` and with `.terminating` → kind `.working` |
| `staleStatesKeepSymbolButNeverAnimate` | `.waiting(since: nil, stale: true)` → `isStale`, symbol `hand.raised.fill`, `animates(windowVisible: true, reduceMotion: false) == false` |
| `motionStopsWhenWindowHiddenReduceMotionOrStale` | Working `animates(true, false) == true`; `(false, false) == false`; `(true, true) == false`; Idle `(true, false) == false` |
| `entryBounceOnlyOnObservedTransition` | `bouncesOnEntry(previous: nil, current: completed) == false`; previous `.working` → completed `true`; previous `.completed` → completed `false`; previous `.working` → stale completed `false`; previous `.working` → idle `false` |
| `elapsedMinutesFloorAndClamp` | 299 s → 4; 59 s → 0; since in the future → 0 |
| `everyIndicatorSymbolExistsOnThisSystem` | For every non-nil spec above, `NSImage(systemSymbolName: spec.symbol, accessibilityDescription: nil) != nil` |

- [ ] **Step 2: Run, expect a compile failure** (type not defined): `swift test --filter StatusIndicatorSpecTests`

- [ ] **Step 3: Implement `StatusIndicatorSpec` in `Views/StatusIndicatorSpec.swift`.**
  - Process precedence (§4.2): `failedToStart` and `interrupted` first; any other non-live process (`!process.isLive`) → `nil`; then the agent label.
  - `animates` is true only for continuous motions (`variableColor`, `rotate`, `breathe`), when `!isStale && windowVisible && !reduceMotion`.
  - `bouncesOnEntry` is true only when `current.motion == .bounceOnEntry`, `!current.isStale`, and `previous` is non-nil and differs from `current.kind`.
  - `elapsedMinutes` is `max(0, Int(now.timeIntervalSince(since) / 60))`.

- [ ] **Step 4: Run `swift test --filter StatusIndicatorSpecTests`, expect PASS.** If only `everyIndicatorSymbolExistsOnThisSystem` fails for `progress.indicator`:
  - change Working to `arrow.triangle.2.circlepath` with `.rotate` (§13.3);
  - update the first test row;
  - record the substitution in the commit message.

- [ ] **Step 5: Commit** — `git add` both files; `git commit -m "feat(ui): map status labels to indicator specs"`.

### Task 2: Localization guard and terminology

**Files:**
- Modify: `Apps/MuxHavenMac/Resources/zh-Hans.lproj/Localizable.strings` (lines 127–165, values only)
- Test: `Tests/MuxHavenMacTests/LocalizationTests.swift`

**Interfaces:**
- Produces: a guard that every later task's new `String(localized:)` key has a zh-Hans entry.

- [ ] **Step 1: Write the failing tests.**
  - **How to read files:** load the zh-Hans file with `NSDictionary(contentsOf:)` from `URL(fileURLWithPath: #filePath)` → `../../Apps/MuxHavenMac/Resources/zh-Hans.lproj/Localizable.strings`. Read `Strings.swift` as text from the same root.
  - `everyLiteralStringsKeyHasASimplifiedChineseEntry`: extract keys matching `String\(localized: "((?:[^"\\]|\\.)*)"` from `Strings.swift`, skipping keys containing `\(`. Expect each key present in zh-Hans.
  - `terminalWordOnlyWhereTheKeySaysTerminal`: for every entry whose value contains `终端`, expect the key to contain `erminal`. This passes for the Host-update strings and fails today for `Restore session…` and friends.
  - `sessionAndConversationTermsMatchSpec`: expect the exact new values of every row in §11's table. Copy them verbatim from the spec. Include `Last confirmed conversation` → `最后确认的对话` and `Open a new OpenCode TUI (no conversation history)` → `开启新的 OpenCode 对话（不恢复历史）`.

- [ ] **Step 2: Run `swift test --filter LocalizationTests`.** Expect FAIL on the last two tests.

- [ ] **Step 3: Replace the zh-Hans values** listed in §11's table. Do not change keys or English.

- [ ] **Step 4: Run `swift test --filter LocalizationTests`, expect PASS.**

- [ ] **Step 5: Commit** — `git commit -m "fix(l10n): use 会话 and 对话 consistently in Simplified Chinese"`.

### Task 3: Window visibility, `StatusIndicator` and `HarnessMark` views

**Files:**
- Modify: `Apps/MuxHavenMac/AppModel.swift` (state block near `windowIsKey`, lines 24–27; delete `HarnessKind.symbolName` at line 465)
- Modify: `Apps/MuxHavenMac/ContentView.swift` (`WindowKeyObserver`, lines 222–260)
- Create: `Apps/MuxHavenMac/Views/StatusIndicator.swift`, `Apps/MuxHavenMac/Views/HarnessMark.swift`
- Modify: `Apps/MuxHavenMac/Strings.swift`, both `Localizable.strings`
- Modify: every `HarnessKind.symbolName` caller:
  - `LaunchPanel.swift:194` and `HomeView.swift:168` switch to `HarnessMark`;
  - `SessionOrderDrop.swift:70` switches to `HarnessMark.fallbackSymbol(for:)`, because `ItemDragPreview` takes a symbol name. `GroupKey.symbolName` stays.
- Test: `Tests/MuxHavenMacTests/StatusIndicatorSpecTests.swift` (add one test)

**Interfaces:**
- Consumes: `StatusIndicatorSpec` (Task 1).
- Produces:
  - `AppModel.windowIsVisible: Bool` (default `true`).
  - `EnvironmentValues.windowIsVisible: Bool` (`@Entry`, default `true`), set from `model.windowIsVisible` on the `NavigationSplitView`.
  - `struct StatusIndicator: View { init(spec: StatusIndicatorSpec, showsElapsed: Bool = false) }`
  - `struct HarnessMark: View { init(kind: HarnessKind, size: CGFloat = 16) }` and `static func fallbackSymbol(for: HarnessKind) -> String`.
  - `Strings.statusText(_ kind: StatusIndicatorSpec.Kind) -> String`, `Strings.statusSince(_ status: String, _ time: Date) -> String`, `Strings.elapsedMinutes(_ minutes: Int) -> String`.

- [ ] **Step 1: Write the failing test** `harnessFallbackSymbols`: `.shell` → `terminal`; `.claudeCode`, `.codexCLI`, `.opencode` → `sparkles`.

- [ ] **Step 2: Run `swift test --filter StatusIndicatorSpecTests`, expect a compile failure.**

- [ ] **Step 3: Window visibility.**
  - Rename `WindowKeyObserver` to `WindowStateObserver(onChange: (_ isKey: Bool, _ isVisible: Bool) -> Void)`.
  - Also observe `NSWindow.didChangeOcclusionStateNotification`, `didMiniaturizeNotification` and `didDeminiaturizeNotification`.
  - Visible means `window.occlusionState.contains(.visible) && !window.isMiniaturized`.
  - `ContentView` assigns both values to the model and sets `.environment(\.windowIsVisible, model.windowIsVisible)`.

- [ ] **Step 4: `HarnessMark`.** An `Image(systemName: fallbackSymbol(for:))` at `size`, `.foregroundStyle(.secondary)`, with `accessibilityLabel(kind.displayName)`. Task 13 adds the official shapes behind the same initializer. Replace the two `symbolName` call sites, then delete `symbolName`.

- [ ] **Step 5: `StatusIndicator`.**
  - **Symbol and tint:** an `Image(systemName: spec.symbol)` tinted from `spec.tint`: blue `.blue`, orange `.orange`, green `.green`, red `.red`, secondary `.secondary`. Stale states get opacity 0.55.
  - **Continuous effects:**
    - variableColor → `.symbolEffect(.variableColor.iterative, isActive:)`;
    - rotate → `.symbolEffect(.rotate, isActive:)`;
    - breathe → `.symbolEffect(.breathe, isActive:)`;
    - `isActive` is `spec.animates(windowVisible:reduceMotion:)`, reading `@Environment(\.windowIsVisible)` and `@Environment(\.accessibilityReduceMotion)`.
  - **Entry bounce:** keep `@State private var previousKind: StatusIndicatorSpec.Kind?` and `@State private var bounce = 0`. In `.onChange(of: spec.kind, initial: true)`, increment `bounce` when `bouncesOnEntry(previous:current:)` and Reduce Motion is off, then store the kind. Apply `.symbolEffect(.bounce, value: bounce)`.
  - **Elapsed text:** when `showsElapsed && spec.showsElapsed && spec.since != nil`, append `Text(Strings.elapsedMinutes(...))` inside `TimelineView(.periodic(from: .now, by: 60))`.
  - **Help and accessibility:** `.help(Strings.statusSince(statusText, since))` when `since` exists, otherwise the status text. The accessibility label is the status text plus the elapsed text.

- [ ] **Step 6: Strings** (English key → zh-Hans):

| English key | zh-Hans |
| --- | --- |
| `"%@ · since %@"` | `"%1$@ · 开始于 %2$@"` |
| `"%lld min"` | `"%lld 分"` |
| `"<1 min"` | `"<1 分"` |

  - `elapsedMinutes(0)` returns the `<1 min` string.
  - `statusSince` formats the time with `Date.FormatStyle(date: .omitted, time: .shortened)`.
  - `statusText` reuses the existing status strings plus `failedToStart` and `processLabel(.interrupted)`.

- [ ] **Step 7: Run the full checks** (`swift test`, `swift build`, `swift build --product MuxHavenMac`). Expect PASS, including `LocalizationTests`.

- [ ] **Step 8: Commit** — `git commit -m "feat(ui): add status indicator and harness mark views gated by window visibility"`.

### Task 4: Sidebar session row

**Files:**
- Modify: `Apps/MuxHavenMac/Views/SidebarView.swift` (`row(_:)`, lines 107–123)

**Interfaces:**
- Consumes: `HarnessMark`, `StatusIndicator`, `StatusIndicatorSpec.make` (Tasks 1, 3).

- [ ] **Step 1: Rebuild `row(_:)` per §5.**
  - Leading: `HarnessMark(kind: session.currentHarness)` in the existing icon column (`iconColumnWidth + iconSpacing - statusSpacing` frame). It gets opacity 0.5 when `!session.process.isLive`.
  - Then the name, with `.lineLimit(1)` and `.truncationMode(.tail)`.
  - Then `Spacer(minLength: 4)`, the pin glyph when pinned, and `StatusIndicator(spec:)` when `make(label:process:)` is non-nil. Use no elapsed text.
  - Combine the accessibility label: name, harness name, status text.
  - Keep `onTapGesture`, `contextMenu` and the drag source unchanged.

- [ ] **Step 2: Run the full checks.** Existing `SessionOrderTests` and `ProjectOrderTests` must pass.

- [ ] **Step 3: Manual (demo bundle).** Check:
  - every indicator kind renders;
  - a 60-character CJK name truncates while the status icon stays visible;
  - selection, click, drag and context menu behave as before.

- [ ] **Step 4: Commit** — `git commit -m "feat(ui): show harness mark and status icon in sidebar rows"`.

### Task 5: Window title and subtitle

**Files:**
- Create: `Apps/MuxHavenMac/AppModel+Window.swift`
- Modify: `Apps/MuxHavenMac/ContentView.swift` (remove `windowTitle`/`windowSubtitle`, lines 145–159; call the model)
- Modify: `Strings.swift`, both `Localizable.strings`
- Test: `Tests/MuxHavenMacTests/WindowSubtitleTests.swift`

**Interfaces:**
- Produces:
  - `AppModel.windowTitle(for route: Route) -> String`
  - `AppModel.windowSubtitle(for route: Route) -> String`
  - `Strings.homeSummary(running: Int, needingYou: Int) -> String`

- [ ] **Step 1: Write the failing tests.** Reuse the `SessionOrderTests` fixture shape: demo host, temporary `PreferencesStore`, workspaces "A"/"B".

| Test | Assertions |
| --- | --- |
| `homeSummaryOmitsZeroParts` | `(2, 1)` → `"2 running · 1 needs you"`; `(2, 0)` → `"2 running"`; `(0, 1)` → `"1 needs you"`; `(0, 0)` → `""` |
| `homeSubtitleCountsRunningSessions` | With four running records and none needing you, `windowSubtitle(for: .home) == "4 running"` |
| `sessionSubtitleIsGroupAndBranch` | A running record in workspace A without a head → `"A"` |
| `sessionSubtitleAppendsEndedProcessLabel` | Record with `.exited(code: 0)` → `"A · Ended (exit code 0)"` |
| `settingsHasNoSubtitle` | `.settings` → `""`; title `"Settings"` |

- [ ] **Step 2: Run `swift test --filter WindowSubtitleTests`, expect a compile failure.**

- [ ] **Step 3: Implement.**
  - **Home summary:** running is the sum of `sections.map(\.runningCount)`; needing is `sessionsNeedingYou.count`. Parts are joined with `" · "`.
  - **Session subtitle:** group title and branch joined with `" · "`. When the process is not live, append `Strings.processLabel(session.process)`.
  - **New strings:** `"%lld running"` exists already. Add `"%lld needs you"` → `"%lld 个需要你"`. The Home example in §6.1 uses 「3 个运行中 · 1 个需要你」.

- [ ] **Step 4: Run `swift test --filter WindowSubtitleTests`, then the full checks; expect PASS.**

- [ ] **Step 5: Commit** — `git commit -m "feat(ui): carry home summary and session location in window subtitles"`.

### Task 6: Session toolbar, status popover and session page

**Files:**
- Modify: `Apps/MuxHavenMac/Views/MainWindowToolbar.swift`, `Apps/MuxHavenMac/Views/SessionPageView.swift`, `Apps/MuxHavenMac/ContentView.swift` (confirmation dialog)
- Create: `Apps/MuxHavenMac/Views/SessionStatusPopover.swift`
- Create: `Apps/MuxHavenMac/AppModel+SessionControl.swift`
- Delete: `Apps/MuxHavenMac/Views/SessionContextBar.swift`
- Test: `Tests/MuxHavenMacTests/SessionControlTests.swift`

**Interfaces:**
- Consumes: `StatusIndicator`, `HarnessMark` (Task 3); `windowSubtitle` (Task 5).
- Produces:
  - `AppModel.readOnlySessions: Set<TerminalSessionID>`
  - `AppModel.reportControl(_ id: TerminalSessionID, controlling: Bool) async`, which waits 300 ms before inserting and removes at once
  - `AppModel.takeControlTarget: TerminalSessionID?`
  - `AppModel.takeControl(_ id: TerminalSessionID) async`, which calls `host.takeControl` and sets `launchError = Strings.operationFailed` on failure

- [ ] **Step 1: Write the failing tests** (`@MainActor`, demo host):

| Test | Assertions |
| --- | --- |
| `readOnlyAppearsOnlyAfterItPersists` | Start `reportControl(id, controlling: false)` in a task. Call `reportControl(id, controlling: true)` 100 ms later. After 400 ms, `readOnlySessions` is empty |
| `readOnlyAppearsAfterThreeHundredMilliseconds` | `await reportControl(id, controlling: false)` → `readOnlySessions == [id]` |
| `regainingControlClearsImmediately` | After the previous case, `await reportControl(id, controlling: true)` → empty |

- [ ] **Step 2: Run `swift test --filter SessionControlTests`, expect a compile failure.**

- [ ] **Step 3: Implement `reportControl`.**
  - Keep a per-session generation counter. A `controlling: false` report sleeps 300 ms and inserts only if its generation is still current.
  - A `controlling: true` report bumps the generation and removes the session.
  - `SessionPageView` calls it from `onControl` (inside a `Task`). It also calls it with `controlling: true` in `onDisappear`, so leaving the page clears the state.

- [ ] **Step 4: Session group in `MainWindowToolbar`** for `.session(id)`, in this order:
  1. Take control: `Label(Strings.takeControl, systemImage: "lock")`, only if `readOnlySessions.contains(id) && session.process.isLive`. It sets `takeControlTarget`.
  2. Restore…: `Label(Strings.restoreSession, systemImage: "arrow.counterclockwise")`, only if `!session.process.isLive`. It sets `recoveryTarget` and uses `.help(Strings.retainedScreenHelp)`.
  3. `SessionStatusButton(model:session:)`: a small `View` holding `@State showing`. Its label is `StatusIndicator(spec:showsElapsed: true)` and it presents `SessionStatusPopover`. Omit it when the spec is `nil`.
  4. More: `Menu { SessionActions } label: { Label(Strings.more, systemImage: "ellipsis") }` with `.menuIndicator(.hidden)`.

  Then `ToolbarSpacer(.fixed)`, then the global group.

- [ ] **Step 5: Global group.**
  - Needs you becomes `Label(Strings.needsYou(count), systemImage: "hand.raised.fill").labelStyle(.titleAndIcon)`, tinted orange. Keep the help text and accessibility label.
  - New stays unchanged.
  - Move the take-control confirmation dialog from `SessionPageView` to `ContentView`, bound to `takeControlTarget`. It keeps the `Strings.takeControlHelp` title; its action calls `model.takeControl`.

- [ ] **Step 6: `SessionStatusPopover(model:session:)`.** `LabeledContent` rows per §6.4:
  - status text plus elapsed;
  - `HarnessMark` plus harness name;
  - the configuration name with selectable path, when `session.openCodeConfiguration != nil || session.currentHarness == .opencode`;
  - the selectable working directory;
  - `Strings.processLabel`.
  Width 300, padding 14. No buttons.

- [ ] **Step 7: `SessionPageView`.**
  - Remove `SessionContextBar`, the `Divider` and both banners.
  - Ended sessions render the terminal with `.opacity(0.6)`.
  - Keep the unavailable overlay and Reconnect.
  - Delete `SessionContextBar.swift`.

- [ ] **Step 8: Run the full checks, expect PASS.**

- [ ] **Step 9: Manual (demo bundle).**
  - Live: the status button opens the popover.
  - A second window taking control shows Take control in the first after about 300 ms.
  - A normal attach shows no flash.
  - Ended: Restore… opens the recovery sheet.
  - A long title truncates.

- [ ] **Step 10: Commit** — `git commit -m "feat(ui): move session status and control into the toolbar"`.

### Task 7: Notice bar

**Files:**
- Create: `Apps/MuxHavenMac/Views/NoticeBar.swift`
- Modify: `Apps/MuxHavenMac/ContentView.swift` (lines 18–26 and `DemoBanner`, lines 263–271)
- Modify: `Strings.swift`, both `Localizable.strings`

**Interfaces:**
- Produces: `struct NoticeBar: View { enum Kind { case warning, info }; init(_ kind: Kind, symbol: String, text: String, actionTitle: String? = nil, action: (() -> Void)? = nil) }`.

- [ ] **Step 1: Implement `NoticeBar`** per §8.
  - Inset `RoundedRectangle(cornerRadius: 10)` with horizontal padding 12.
  - Fill: `.orange.opacity(0.12)` or `Color.accentColor.opacity(0.12)`. Text: `.orange` or `.accentColor`.
  - With Reduce Transparency or Increase Contrast, use opaque `Color(nsColor: .controlBackgroundColor)` and primary text.
  - The action is a `.bordered` small control-size button.

- [ ] **Step 2: Replace the existing banners in `ContentView`.**
  - Demo uses `.info` with `theatermasks`.
  - The connection problem or retention warning uses `.warning` with `exclamationmark.triangle` and the existing Background service settings action.
  - Delete `DemoBanner`.

- [ ] **Step 3: Add strings for the recovery notice used in Task 8:**

| Function | English key | zh-Hans |
| --- | --- | --- |
| `Strings.recoveryNotice(_ count: Int)` | `"%lld interrupted sessions can be restored"` | `"有 %lld 个中断的会话可以恢复"` |
| `Strings.review` | `"Review"` | `"查看"` |

- [ ] **Step 4: Run the full checks, expect PASS.** Manual: demo notice, plus Light/Dark and Increase Contrast.

- [ ] **Step 5: Commit** — `git commit -m "feat(ui): unify global notices in one notice bar"`.

### Task 8: Home

**Files:**
- Modify: `Apps/MuxHavenMac/Views/HomeView.swift`
- Modify: `Apps/MuxHavenMac/Views/StatusIndicatorSpec.swift` (add summary)
- Test: `Tests/MuxHavenMacTests/StatusIndicatorSpecTests.swift`

**Interfaces:**
- Consumes: Tasks 1, 3 and 7.
- Produces: `StatusIndicatorSpec.summary(_ specs: [StatusIndicatorSpec?]) -> (waiting: Int, working: Int)`.

- [ ] **Step 1: Write the failing test** `groupSummaryCountsLiveFreshWaitingAndWorking`. Build specs with `make` for:
  - fresh waiting, stale waiting, working, retrying, completed (all with `.running`);
  - working with `.exited(code: 0)`.
  Expect `waiting == 1, working == 2`.

- [ ] **Step 2: Run, expect a compile failure; implement:** `nil` and stale specs are skipped, and `.retrying` counts as working. Run again and expect PASS.

- [ ] **Step 3: Page (§7.1).**
  - Recovery candidates become `NoticeBar(.info, symbol: "arrow.counterclockwise", text: Strings.recoveryNotice(count), actionTitle: Strings.review)`. The action sets `recoveryTarget = recoveryCandidates.first`.
  - Move Load earlier sessions below the last group.
  - Replace `EmptyHomeView` with `ContentUnavailableView(Strings.emptyTitle, systemImage: "terminal", description: Text(Strings.emptyBody))` and the two existing actions.

- [ ] **Step 4: `GroupCard` (§7.2).**
  - Background `RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .controlBackgroundColor))`, no stroke at rest. A 2-point accent stroke only while `model.sessionDrag?.group == section.key`.
  - Header trailing:
    - static summary icons from `summary`: `hand.raised.fill` orange with the count; `progress.indicator` (or the Task 1 substitute) blue with the count;
    - then New session here and More, with opacity bound to `@State hovering`, `.onHover`, and `.accessibilityHidden(false)`;
    - then the chevron.
  - Remove the "N running" text.

- [ ] **Step 5: `SessionRow` (§7.3).**
  - Leading `HarnessMark(kind: session.currentHarness)` replaces the pin/harness image; the pin glyph moves after the name.
  - Trailing `StatusIndicator(spec:showsElapsed: true)`. Remove `StatusBadge` and `ProcessLabel`.
  - When the spec kind is `.waiting` and `session.attentionText` is non-empty, add a second line in `.orange` at `.callout`, with `lineLimit(1)` and a leading inset matching the name column.

- [ ] **Step 6: `PreviewLines`.** Change its `.task(id:)` to `.task(id: PreviewKey(terminalID, windowIsVisible))`, and return without polling when not visible.

- [ ] **Step 7: Delete `StatusBadge` and `ProcessLabel`** from `SessionVisuals.swift`, along with `StatusDot` (unused since Task 4). Run the full checks and expect PASS.

- [ ] **Step 8: Manual.**
  - Hover reveals + and ···, and keyboard Tab reaches them without hover.
  - The waiting second line appears only with attention text.
  - Pinned preview updates while visible and stops when the window is miniaturized.
  - Empty Home shows the unavailable view.

- [ ] **Step 9: Commit** — `git commit -m "feat(ui): restyle home groups and rows with status icons"`.

### Task 9: Launch sheet

**Files:**
- Modify: `Apps/MuxHavenMac/Views/LaunchPanel.swift` (replace `HarnessChoice`, directory row)
- Modify: `Apps/MuxHavenMac/Views/OpenCodeConfigurationPicker.swift` (`OpenCodeConfigurationPicker` only)

**Interfaces:**
- Consumes: `HarnessMark` (Task 3).

- [ ] **Step 1: `HarnessTile`** replaces `HarnessChoice` with the same inputs: `kind`, `resolution`, `selected`, `select`.
  - Layout: `VStack` of `HarnessMark(kind:size: 20)` and `kind.displayName`, `.frame(maxWidth: .infinity)`, padding 10, `RoundedRectangle(cornerRadius: 10)`.
  - Selected: a 1.5-point accent stroke and an 8% accent fill.
  - `.missing`: opacity 0.45, `.disabled`, with a "Not found" caption.
  - `nil`: a `ProgressView().controlSize(.mini)` overlay at the top trailing corner.
  - `.failed`: an `arrow.clockwise` caption showing `Strings.discoveryRetry`.
  - Keep the `isSelected` trait and the accessibility label.
  - Arrange the four tiles in an `HStack(spacing: 8)` in place of the harness `Section`.

- [ ] **Step 2: Install commands.** Below the tiles, one selectable `.caption.monospaced()` line per `.missing` kind: `"\(kind.displayName) · \(Strings.installWith(command))"`.

- [ ] **Step 3: Directory row.** Replace the Browse… text button with `Button { browse } label: { Image(systemName: "folder") }`, `.help(Strings.browse)`, `.accessibilityLabel(Strings.browse)`.

- [ ] **Step 4: Configuration picker** (§9.1).
  - The body becomes one `Menu`:
    - `Picker(selection: selectedID)` with `.pickerStyle(.inline)` and the existing entries;
    - `Divider()`;
    - `Button(Strings.addConfiguration) { adding = true }`.
  - The label is the selection name, or `Strings.openCodeDefault`. `.help(selection?.path ?? "")`.
  - Show the unavailable warning and Reselect file… only when the selected file is unreadable.
  - Remove the always-visible path, Add button and help text.

- [ ] **Step 5: Run the full checks.** Existing `LaunchCancellationTests` and `OpenCodeConfigurationModelTests` must pass.

- [ ] **Step 6: Manual.** Check found, missing and still-looking tiles; Return starts; Esc cancels; adding a configuration from the menu selects it.

- [ ] **Step 7: Commit** — `git commit -m "feat(ui): choose harnesses with mark tiles in the launch sheet"`.

### Task 10: Recovery form and configuration editor

**Files:**
- Modify: `Apps/MuxHavenMac/Views/RecoveryForm.swift` (body only; `restore()` unchanged)
- Modify: `Apps/MuxHavenMac/Views/OpenCodeConfigurationPicker.swift` (`OpenCodeConfigurationEditor` body)
- Modify: `Strings.swift`, both `Localizable.strings`

- [ ] **Step 1: Strings:**

| English key | zh-Hans |
| --- | --- |
| `"Conversation ID"` | `"对话 ID"` |
| `"The OpenCode session ID used with opencode -s"` | `"即 opencode -s 使用的 session ID"` |
| `"Other file…"` | `"其他文件…"` |

  The recovery field uses `Strings.conversationID` with `.help(Strings.conversationIDHelp)`. Keep the `recovery-session-id` accessibility identifier.

- [ ] **Step 2: `RecoveryForm` becomes a `Form` with `.formStyle(.grouped)`**, sections per §9.2:
  - **Header:** title, name, observed time.
  - **OpenCode section:** toggle, Conversation ID (monospaced), Directory; the footer is `Strings.resumeConfirmationHelp`.
  - **Configuration section:** a `Menu` with OpenCode default, saved references, `Divider`, and Other file… (the existing `chooseFile`). Below it, the selected `configurationPath` as selectable caption, or `Strings.openCodeDefault` when empty.
  - **Storage paths:** a `DisclosureGroup(Strings.storageContext)` with the four existing fields.
  - **Shell variant:** keep the existing text.
  - **Buttons:** keep them in an `HStack` below the form, with the existing shortcuts and disabled rules. Frame width 570.

- [ ] **Step 3: `OpenCodeConfigurationEditor` becomes a grouped `Form`.**
  - Name field.
  - A `LabeledContent(Strings.configurationFile)` row with the selectable path (`.truncationMode(.middle)`) and Choose… when `existing == nil`. Reuse `Strings.choose` and add `"File"` → `"文件"` as `configurationFile`.
  - The footer is `Strings.configurationHelp`.
  - Buttons and validation are unchanged.

- [ ] **Step 4: Run the full checks**, including `OpenCodeConfigurationModelTests`. Manual: restore an OpenCode and a shell record in the demo; add and rename a configuration; cancel leaves preferences unchanged.

- [ ] **Step 5: Commit** — `git commit -m "feat(ui): present recovery and configuration editing as grouped forms"`.

### Task 11: Settings

**Files:**
- Modify: `Apps/MuxHavenMac/Views/SettingsView.swift`, `Apps/MuxHavenMac/Views/OpenCodeConfigurationSettings.swift`
- Modify: `Strings.swift`, both `Localizable.strings`

- [ ] **Step 1: Reorder the sections** (§10).
  1. General: `Section(Strings.general)` with the Shell integration toggle. Its footer combines `shellIntegrationHelp + " " + appliesAfterRestart`, and the in-section help `Text` is removed.
  2. `OpenCodeConfigurationSettings`.
  3. Background service: `Section(Strings.backgroundService)`, hidden in demo, with the existing button, progress, message and footer.

  New strings: `"General"` → `"通用"`, `"Background service"` → `"后台服务"`.

- [ ] **Step 2: Configuration rows.**
  - The row menu label is `Image(systemName: "ellipsis")` with `.menuIndicator(.hidden)`.
  - Add configuration… becomes the section's last row.
  - `configurationHelp` moves to the section footer.

- [ ] **Step 3: Run the full checks.** Manual:
  - the sidebar Settings row, the app menu and Command-comma all show Settings in the main window;
  - Command-W returns Home;
  - with the main window closed, Command-comma reopens it on Settings;
  - no separate window opens.

- [ ] **Step 4: Commit** — `git commit -m "feat(ui): order settings from common to destructive"`.

### Task 12: Acceptance and cleanup

**Files:**
- Modify: any file still referencing removed views (expected none)
- Create: `docs/superpowers/reports/2026-10-XX-ui-icon-status-refinement-acceptance.md` (use the actual date)

- [ ] **Step 1: Search for leftovers.**
  - `rg -n "StatusDot|StatusBadge|ProcessLabel|SessionContextBar|DemoBanner|Harness\.symbolName|kind\.symbolName|style: \.relative|ellipsis\.circle" Apps/MuxHavenMac` must return no matches. `GroupKey.symbolName` remains by design.
  - `rg -n "Settings \{|Settings\(\)" Apps/MuxHavenMac/MuxHavenMacApp.swift` must find no `Settings` scene.

- [ ] **Step 2: Full checks.** `swift test`, `swift build`, `swift build --product MuxHavenMac` and `git diff --check`; record the counts and times.

- [ ] **Step 3: Manual acceptance on macOS 26 with a separate demo bundle** (§15).
  - Light/Dark, Increase Contrast, Reduce Motion and VoiceOver labels for every surface.
  - With about ten working demo sessions:
    - Activity Monitor CPU for MuxHavenMac while visible versus miniaturized: animations must stop when miniaturized or fully covered;
    - no bounce storm on launch.
  - Take control: no flash on attach; appears when another window takes control.

- [ ] **Step 4: Write the acceptance report.** Record commands, results, manual observations and what was not verified (for example, real providers).

- [ ] **Step 5: Commit** — `git commit -m "docs: record UI icon and status refinement acceptance"`.

### Task 13 (gated by §13.2): Official harness marks

**Follow-up:** implemented under the [harness mark completion plan](2026-10-26-harness-marks.md). Its design records official source provenance and corrects the original grid-divisibility requirement.

Start only after the user has supplied the Clawd, Codex and OpenCode artwork (or approved each download by file name, source and size) and confirmed the trademark terms.

**Files:**
- Create: `Apps/MuxHavenMac/Views/HarnessMarkShapes.swift`
- Modify: `Apps/MuxHavenMac/Views/HarnessMark.swift`
- Modify: `NOTICE` (create if the owners' terms require attribution)
- Test: `Tests/MuxHavenMacTests/StatusIndicatorSpecTests.swift`

**Interfaces:**
- Produces: `enum HarnessMarkShapes { static func shape(for: HarnessKind) -> AnyShape? }` (`nil` for `.shell`); `ClawdShape: Shape` built from a `[[Bool]]` pixel grid.

- [x] **Step 1: Write the failing tests.**
  - `markShapesExistForEveryAgent`: non-nil for `.claudeCode`, `.codexCLI`, `.opencode`; nil for `.shell`.
  - `clawdRendersOnWholePixels`: the grid's column count divides the 16- and 20-point render sizes used by `HarnessMark` into integral cell sizes.

- [x] **Step 2: Implement.**
  - Translate each official SVG path into `Path` commands inside a unit-square `Shape`. Use a script kept outside the repository; commit only the resulting Swift.
  - Build `ClawdShape` from the agreed grid.
  - `HarnessMark` draws `shape.fill(.secondary)` at `size`, keeping the fallback symbol when the shape is `nil`.

- [x] **Step 3: Run the full checks.** Manual: the marks are legible at 16 points in the sidebar and 20 points in tiles, in Light/Dark, and monochrome only.

- [x] **Step 4: Commit** — `git commit -m "feat(ui): draw official harness marks"`.

## Integration

After Task 12 (and Task 13 if unblocked):
1. Open a PR from `feat/ui-icon-status-refinement` describing implemented versus manually verified items.
2. Merge with "Squash and merge".
3. Do not replace the user's installed app; installation remains their decision.
