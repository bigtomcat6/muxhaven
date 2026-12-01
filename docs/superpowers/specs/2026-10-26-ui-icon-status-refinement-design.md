# MuxHaven UI Icon and Status Refinement

- **Date:** 2026-10-26 (Australia/Sydney).
- **Status:** Design for review. Each section was approved interactively on 2026-10-26: harness marks, status icons, session page, Home, dialogs, Settings and terminology. This written specification has not yet been approved.
- **Authorization:** Documentation only. No application implementation, dependency change, asset import, commit or release is authorized by this document.
- **Baseline:** `main` at `78429d8` (clean tree). Observations describe that source. The installed app the user was running is older than this source and was used only as a visual reference.
- **Depends on:** [UI information architecture](2026-10-20-ui-information-architecture-design.md), [macOS native UI refinement](2026-10-23-macos-native-ui-refinement-design.md), [fixed sidebar acceptance](../reports/2026-10-25-fixed-sidebar-acceptance.md), [main-window Settings acceptance](../reports/2026-10-25-inline-settings-acceptance.md).
- **Document language:** English, following repository instructions; product labels are given in English and Simplified Chinese.

## 1. Intent

Keep the macOS 26 visual language and make the main window quieter and more consistent. The main changes are:

- Replace repeated status text with one icon vocabulary.
- Identify each session's harness at a glance.
- Remove duplicated information.
- Give every surface of the same kind one presentation.

The user's direction from the review:

1. Preserve native macOS 26 design language; keep the interface as lean as possible.
2. Custom-drawn components are acceptable when they are cheap to render. System components are not required for their own sake.
3. Where practical, show status with icons or animated icons instead of text.
4. Sidebar session rows show the running harness's icon at the leading edge and the status at the trailing edge.
5. Harness icons are the official marks, rendered monochrome. Color is reserved for status.
6. Settings remains a page in the main window, not a separate window.

### 1.1 Success criteria

- One status has one presentation across the sidebar, Home, toolbar and popover.
- Each action has one primary entry point per surface. The process state "Running" is never shown for a healthy live process.
- A user can identify the harness, the status and any action required of them without reading a path or opening the terminal.
- Animation is limited to states that need attention or show progress. It stops when the window cannot be seen and when Reduce Motion is on.
- Simplified Chinese copy uses one term per concept. A MuxHaven session and a harness conversation are never given the same name.
- Light/dark appearance, Increase Contrast, keyboard navigation and VoiceOver remain usable.

## 2. Scope and relationship to existing decisions

### 2.1 Included

- Harness marks and the status icon vocabulary.
- Sidebar session rows.
- Window title, subtitle and toolbar; session page chrome.
- Home groups, rows and notices.
- A shared notice bar.
- Launch sheet, recovery form and OpenCode configuration editor.
- Settings page order and copy.
- Simplified Chinese terminology.

### 2.2 Excluded

- Host, PTY, ingress, adapters, status inference, notification policy and read-state rules.
- Sidebar region structure (see 2.4) and project header behavior, including drag/drop.
- Information-architecture changes to Home (the "attention overview" option was declined).
- First-prompt support (`AppModel.firstPromptSupported` stays `false`).
- Packaging, signing and release.

### 2.3 Amendments to the 2026-10-23 native refinement design

| 2026-10-23 provision | This design |
| --- | --- |
| Home becomes one native inset `List` | Home keeps custom group surfaces, restyled (section 7) |
| Harness choice uses `Picker(.radioGroup)` | Harness choice uses mark tiles (section 9.1) |
| Agent and process states use text labels and capsules of differing prominence | Agent state uses the icon vocabulary; process state appears only when exceptional (section 4.2) |
| Session status strip below the toolbar | Strip removed; status moves to the toolbar with a details popover (section 6) |

All other 2026-10-23 provisions that remain unimplemented stay as written there. This document neither approves nor withdraws them.

### 2.4 Preserved user decisions

- **Sidebar regions:** the fixed top region (Home, New session), the separately scrolling project list and the fixed Settings footer stay as accepted on 2026-10-25.
- **Settings route:** Settings is the `AppModel.Route.settings` page in the main window's detail column.
  - Command-comma and the app menu open that route and reopen the main window if needed.
  - Command-W returns Home.
  - No `Settings` scene or separate settings window is reintroduced.

## 3. Audit findings and resolution

| # | Finding | Resolution |
| --- | --- | --- |
| 1 | Sidebar is three stacked `List`s with fixed 80/48-point heights | Structure preserved (2.4); revisit only if larger text clips |
| 2 | "New session" sidebar row duplicates toolbar New and ⌘N | Kept by default; see open item 13.1 |
| 3 | Project headers use a custom disclosure | Preserved (2.2) |
| 4 | Home subtitle is always "MuxHaven"; session subtitle is empty | Subtitles carry a summary or location (6.1, 7.1) |
| 5 | More menu uses `ellipsis.circle` plus a menu indicator inside a glass toolbar button | `ellipsis`, indicator hidden (6.2) |
| 6 | Session status strip duplicates location; working and running capsules are both blue | Strip removed (6) |
| 7 | Demo, connection, retention, read-only and ended notices use different styles | One notice bar for global notices (8); session notices move to the toolbar (6.3) |
| 8 | Home cards draw a border at rest | Fill only; border only as a drag target (7.2) |
| 9 | Home group header has four crowded trailing controls with an 11-point target | Static summary; actions revealed on hover (7.2) |
| 10 | Every Home row repeats "Running"; all agents share `sparkles` | Process label only when exceptional; harness marks (4) |
| 11 | Empty Home and recovery box use ad hoc styles | `ContentUnavailableView`; notice bar (7) |
| 12 | Status drawn as dots, capsules and dashed capsules | One icon vocabulary (4.2) |
| 13 | Launch harness rows imitate radio buttons; recovery and editor forms are bare stacks | Mark tiles; grouped forms (9) |
| 14 | Settings places the destructive Host update before Shell integration; duplicate help text | Reordered; one footer per section (10) |
| 15 | Simplified Chinese mixes 会话 and 终端 for one concept | Terminology table (11) |

## 4. Visual vocabulary

### 4.1 Harness marks

| Harness | Mark | Source |
| --- | --- | --- |
| Shell | SF Symbol `terminal` | System |
| Claude Code | Clawd, the Claude Code pixel crab | Prerequisite 13.2 |
| Codex | The Codex mark | Prerequisite 13.2 |
| OpenCode | The OpenCode mark | Prerequisite 13.2 |

- **Which harness:** the mark shows `TerminalSession.currentHarness`. It follows a harness started inside a shell and returns to the launch kind when that harness ends.
- **Rendering:** always monochrome in the `.secondary` hierarchical style. It is dimmed with the row when the process has ended. It never takes a brand color or a status color.
- **Implementation:** vector marks become SwiftUI `Shape`s built from the official path data. Clawd becomes a `Shape` built from its pixel grid, sized to an integer multiple of the grid so edges stay sharp. There is no runtime SVG parsing, no new dependency and no build-script change.
- **Fallback:** a missing mark falls back to its SF Symbol: `terminal` for Shell, `sparkles` for the others.
- **One shared view:** a single `HarnessMark(kind:size:)` view replaces `HarnessKind.symbolName` in the sidebar, Home, the launch sheet and the popover. Every use carries an accessibility label with the harness name.

### 4.2 Status indicator

A pure mapping from `(StatusLabel, TerminalProcessState)` to an indicator. Indicators reuse existing data only and never infer an outcome. In particular, silence, a lost stream or a missing busy entry never becomes Completed.

Precedence:
1. `failedToStart` and `interrupted` process states replace the agent indicator.
2. Any other non-live process shows no indicator.
3. Otherwise the agent indicator applies.

| State | Glyph | Tint | Motion |
| --- | --- | --- | --- |
| Working | bundled Lucide `loader-circle.svg` | secondary | continuous rotation |
| Retrying | `arrow.clockwise` | blue | continuous slow rotation |
| Waiting for you | `hand.raised.fill` | orange | continuous breathe |
| Completed | `checkmark.circle.fill` | green | one bounce when entered |
| Failed | `xmark.circle.fill` | red | one bounce when entered |
| Cancelled | `stop.circle` | secondary | none |
| Idle | `moon.zzz` | secondary | none |
| Monitoring lost | `eye.slash` | secondary | none |
| Completion only | `circle.dashed` | secondary | none |
| Not monitored, harness exited | none | — | — |
| Process failed to start | `exclamationmark.triangle.fill` | red | none |
| Process interrupted (restorable) | `arrow.counterclockwise.circle` | orange | none |

- **Stale states:** waiting, completed, failed and cancelled render at 55% opacity, never animate and keep their stale meaning in the accessibility label.
- **Accessibility label:** every indicator's label is the existing localized status text, plus elapsed time where applicable.
- **Help text:** active status name and an absolute start time, for example "Working · since 14:32" / 「工作中 · 开始于 14:32」. Finished states include the final duration when known. It needs no timer.
- **Elapsed time:** shown only where specified (6.2, 7.3). It uses minute precision ("4 min" / 「4 分」). Active elapsed time is refreshed by a 60-second `TimelineView`, never per second; a finished turn's known duration uses static text.
- **Retired views:** `StatusDot`, `StatusBadge` and `ProcessLabel` are replaced by one `StatusIndicator` view built on the mapping.

### 4.3 Motion and resource budget

- **What animates:** continuous effects only for Working, Retrying and Waiting. Native Core Animation layers animate cached glyph images without per-frame SwiftUI state updates. Compatible glyphs share immutable rasters and a continuous animation epoch; individual completion/failure bounces retain their own transition timing. No per-row `ProgressView`, `Timer` or custom animation loop is added.
- **When animation stops:** effects are inactive, not merely hidden, when:
  - the main window is miniaturized or not visible (`NSWindow.occlusionState` lacks `.visible`);
  - the application is hidden;
  - the native glyph view is detached, hidden or clipped out of its scroll view;
  - Reduce Motion is on;
  - the state is stale.
- **How visibility is known:** the existing window-visibility environment is combined with native view, scroll and window notifications, including a toolbar's separate hosting tree.
- **Static summaries:** group-header and toolbar summary icons never animate. Only the row or toolbar indicator for the state itself may.
- **Pinned previews:** keep their one-second Host poll while Home is visible. They suspend while the window is not visible.
- **Removed redraw sources:** the session status strip's material layer and the per-second relative-time text.

## 5. Sidebar session row

Leading to trailing:

1. Harness mark, 16 points, in the existing icon column.
2. Display name: primary when live, secondary when ended.
3. Pin glyph when pinned.
4. Status indicator.

- **Hidden in the row:** elapsed time and status text appear only in the help text and accessibility label.
- **Unchanged:** selection, single-click opening, the context menu, drag and drop, and the row height.
- **Retired:** the existing dot column.

## 6. Window toolbar and session page

### 6.1 Title and subtitle

| Route | Title | Subtitle |
| --- | --- | --- |
| Home | Home / 首页 | Summary, for example "3 running · 1 needs you" / 「3 个运行中 · 1 个需要你」; zero parts omitted; empty when both are zero |
| Session | Display name | Group · branch; ended sessions append the process label, for example 「Quant · main · 已结束（退出码 0）」. Window titles cannot be recolored, so the subtitle carries the ended state |
| Settings | Settings / 设置 | Empty |

### 6.2 Toolbar

On a session page, the toolbar holds two glass groups, separated by `ToolbarSpacer` on macOS 26.

**Session group:**
- **Take control** (`lock`), only while the live session is read-only. It opens the existing confirmation dialog; the semantics are unchanged.
- **Restore…** (`arrow.counterclockwise`), only for an ended session. It sets the existing `recoveryTarget`. Its help text carries the retained-screen explanation.
- **Status button,** only while a status indicator exists: the indicator, plus elapsed minutes for Working, Retrying and Waiting. Completed, Failed and Cancelled retain the final turn duration when an execution start was observed; this value stops advancing. Clicking opens the status popover (6.4).
- **More:** `Menu` with an `ellipsis` label, `menuIndicator(.hidden)`, and the existing `SessionActions`.

**Global group** (also on Home and Settings):
- **Needs you:** `hand.raised.fill` plus count, orange, shown when the count is above zero. It opens the oldest session needing you (⌘J); the help text and accessibility label are unchanged.
- **New:** the existing split control, primary action opening the launch sheet.

### 6.3 Session content

- **Removed:** `SessionContextBar`, the read-only banner and the retained-screen banner. Their information moves to the toolbar, the help text and the popover.
- **Terminal placement:** the terminal fills the detail column below the toolbar and never extends beneath it.
- **Ended session:** the retained screen renders at 60% opacity.
- **Screen unavailable:** the existing overlay (message and Reconnect) is unchanged.
- **Connecting flicker:** during attachment, read-only is briefly reported while connecting. Show Take control only after the read-only state has persisted for 300 ms, to avoid a flash on every attach. This must not delay input once control is granted.

### 6.4 Status popover

A read-only popover anchored to the status button, using `LabeledContent` rows:

| Row | Content |
| --- | --- |
| Status | Full status text and elapsed time |
| Harness | Mark and name |
| Configuration | OpenCode configuration name; the path is selectable text. Shown only when the session has an OpenCode configuration or runs OpenCode |
| Directory | Working directory, selectable |
| Process | Existing process label |

The popover has no actions.

## 7. Home

### 7.1 Page

- **Notices:**
  - Recovery candidates appear as one info notice bar (section 8): "N interrupted sessions can be restored" / 「有 N 个中断的会话可以恢复」.
  - The bar's Review / 查看 button opens the first candidate, matching the existing restore prompt.
  - Each session page still offers Restore… for its own record.
- **Load earlier sessions** moves below the last group.
- **Empty Home** uses `ContentUnavailableView` with the existing title, body, New session… and New shell actions.

### 7.2 Group

- **Surface:** quiet fill with no stroke at rest. A 2-point accent stroke appears only while the group is the session-drag target.
- **Header, leading:** group symbol, title, muted mark, and the branch when all sessions share one.
- **Header, trailing (always visible):** static summary icons with counts. Waiting uses `hand.raised.fill`, orange; Working, which includes Retrying, uses `progress.indicator`, blue. A count of zero hides its icon.
- **Header, trailing (on hover):** New session here (`plus`) and More (`ellipsis`). They remain in the accessibility tree and are reachable by keyboard when not hovered. The context menu still offers the same actions.
- **Collapse chevron:** always visible at the trailing edge.

### 7.3 Row

- **Ordinary row, one line:** harness mark, display name, the current title (secondary) when it differs, the branch only when branches differ within the group, then the status indicator.
  - Working, Retrying and Waiting add elapsed minutes after the indicator. Completed, Failed and Cancelled retain the final turn duration when known.
  - `ProcessLabel` is no longer shown; process state appears only through the exceptional indicators in 4.2.
- **Waiting row:** adds a second line in orange with the sanitized attention text, and only when that text is non-empty.
- **Pinned row:** keeps its three-line read-only preview.
- **Ended sessions:** remain in the collapsed Ended (N) disclosure, rendered dimmed.

## 8. Notice bar

One `NoticeBar(kind:symbol:text:action:)` component for global notices:

- An inset rounded rectangle with a 10-point radius, 12-point horizontal margins, a tinted fill and tinted text.
- **Kinds:**
  - `.warning` uses an orange tint: connection problem and retention warning, with the existing Background service settings action.
  - `.info` uses an accent tint: Demo host and recovery candidates.
- **Placement:** it replaces `DemoBanner` and the yellow connection banner in `ContentView`, and appears at the top of the detail column.
- **Session-specific states** (read-only, ended) do not use it; they live in the toolbar (6.2).

## 9. Sheets

### 9.1 Launch sheet

- **Harness tiles:** four equal tiles with a 20-point mark and the name. The selected tile has a 1.5-point accent stroke and an accent wash.
  - **Missing:** 45% opacity, disabled, with a Not found / 未找到 caption.
  - **Still being looked for:** a small progress indicator in the tile.
  - **Discovery failed:** an `arrow.clockwise` caption reading Retry discovery / 可重试探测.
  - Tiles are buttons with the selected trait and remain keyboard focusable.
- **Install commands:** below the tiles, one selectable caption line per missing harness, using the existing install commands.
- **Directory:** a monospaced field followed by a Recent menu (`clock.arrow.circlepath`) and an icon-only Browse button (`folder`, help text Browse…).
- **OpenCode configuration** (only when OpenCode is selected):
  - A single menu control showing the selection, containing OpenCode default, saved references, the unavailable selected reference when applicable, a divider, then Add configuration….
  - The path moves to help text.
  - The unavailable warning and Reselect file… appear only when the selected file is unreadable.
- **Unchanged:** workspace picker, footer, error presentation, cancellation and launch behavior.

### 9.2 Recovery form

A grouped `Form` with the existing fields and validation:

- **Header:** title, session name, last confirmed time.
- **Resume earlier OpenCode toggle,** when currently offered.
- **OpenCode section:**
  - Open a new OpenCode conversation toggle.
  - Conversation ID (monospaced; disabled for a new conversation).
  - Directory.
  - Footer: the resume confirmation help.
- **Configuration section:**
  - A menu control with OpenCode default, saved references and Other file… (opens the existing file picker).
  - The selected path is shown as selectable caption text.
- **OpenCode storage paths:** a disclosure, collapsed by default, containing HOME and the three XDG fields.
- **Shell variant:** the existing help text and the selectable directory.
- **Buttons, error text and busy behavior** are unchanged.

### 9.3 OpenCode configuration editor

- A grouped `Form`: a Name field, and a File row with the selectable path (middle truncation) and Choose…, which appears only when adding.
- Footer: the existing configuration help.
- Buttons and validation are unchanged. When renaming, the File row is read-only.

## 10. Settings

Settings stays the main-window page described in 2.4. Its sections, in order:

1. **General / 通用:** the Shell integration toggle. One footer combines the existing help and restart sentences.
2. **OpenCode configurations / OpenCode 配置:**
   - Rows show the name, the path as caption and the unavailable warning when unreadable.
   - Each row's menu uses an `ellipsis` label.
   - Add configuration… is the last row.
   - Footer: the existing configuration help.
3. **Background service / 后台服务** (hidden in demo mode, as now): Update Background Host…, progress and result message. The footer holds the existing update help. The destructive confirmation is unchanged.

## 11. Copy and terminology

- **Two concepts, two terms:**
  - A MuxHaven `TerminalSessionID` lifetime is 会话 everywhere in Simplified Chinese.
  - A harness-owned `HarnessSessionID` (the English "conversation") is 对话.
- **English** strings already follow this split and change only where new strings are added.

| Key (English) | Current zh-Hans | New zh-Hans |
| --- | --- | --- |
| Restore session… | 恢复终端… | 恢复会话… |
| Restore interrupted sessions? | 是否恢复中断的终端？ | 恢复中断的会话？ |
| Saved sessions are ready to review… | 终端列表已保留。恢复前请逐个确认会话和配置，也可以稍后从终端页面恢复。 | 会话记录已保留。恢复前请逐个确认对话和配置，也可以稍后从会话页面恢复。 |
| Review sessions | 查看待恢复终端 | 查看待恢复会话 |
| Load earlier sessions | 加载更早的终端 | 加载更早的会话 |
| Could not save session details. Please retry. | 无法保存终端信息，请重试。 | 无法保存会话信息，请重试。 |
| Keep tasks running in the background… | …所有终端列表记录都会保留。 | …所有会话记录都会保留。 |
| Some tasks could not be ended… | …终端记录已保留。 | …会话记录已保留。 |
| This terminal has ended… | 此终端已结束。列表记录已保留，旧屏幕内容可能已不再可用。 | 此会话已结束，记录已保留，旧屏幕内容可能已不可用。 |
| Applies to new sessions… | 对新建终端生效；运行中的终端保持原设置。 | 对新会话生效；运行中的会话保持原设置。 |
| Last confirmed conversation | 最后确认的会话 | 最后确认的对话 |
| Restore the last confirmed OpenCode conversation | 恢复最后确认的 OpenCode 会话 | 恢复最后确认的 OpenCode 对话 |
| Open a new OpenCode TUI (no conversation history) | 打开新的 OpenCode TUI（不恢复会话历史） | 开启新的 OpenCode 对话（不恢复历史） |
| Confirm the Session ID… | 请确认会话 ID… | 请确认对话 ID… |
| Enter a valid OpenCode Session ID… | 请输入有效的 OpenCode 会话 ID… | 请输入有效的 OpenCode 对话 ID… |
| Recovery failed… | 恢复失败。请检查原会话、目录和配置后重试。 | 恢复失败。请检查原对话、目录和配置后重试。 |

- **Conversation ID label:** the recovery field label becomes a localized "Conversation ID" / 「对话 ID」 in place of the hard-coded "Session ID". Its help text reads "The OpenCode session ID used with opencode -s".
- **Strings left as 终端:** "End All Terminals and Update" / 「结束所有终端并更新」 keeps 终端, because it refers to Host terminals in every client, not to rows.
- **New strings** (English and Simplified Chinese):
  - the Home summary subtitle;
  - status help with start time;
  - elapsed minutes;
  - the recovery notice and its Review action;
  - Other file…;
  - Conversation ID and its help.
- **Reused strings:** the existing Retry discovery, Not found and Browse… strings are reused rather than duplicated.

## 12. Accessibility

- **Labels:** every icon-only control has an accessibility label and help text. Status indicators expose the full status text.
- **Hover-revealed controls** remain in the accessibility tree and keyboard order.
- **Color is never the only signal:** each status also differs in symbol shape, and the label carries the meaning.
- **Increase Contrast and Reduce Transparency:** notice bars and tiles keep legible text. Tinted fills fall back to opaque system colors.
- **Reduce Motion** disables every continuous and one-shot symbol effect.

## 13. Prerequisites and open items

1. **Sidebar "New session" row:** kept by default because it belongs to the user-approved fixed top region. Removing it needs an explicit user decision.
2. **Mark assets and trademarks:** required before implementing 4.1.
   - Official sources for the Clawd, Codex and OpenCode marks: supplied by the user, or downloaded only after the user approves each file's name, source and size.
   - The user confirms each owner's trademark terms. The repository's Apache 2.0 license does not cover third-party marks; add a NOTICE entry if those terms require one.
   - Until both are settled, the fallback symbols in 4.1 apply.
3. **Glyph availability:** verify on macOS 26 that the SF Symbols in 4.2 resolve and the bundled Lucide SVG decodes. Ship the Lucide license and provenance notices with the asset. See the 2026-10-27 animation and loading-ring reports for implementation and verification evidence.

## 14. Source impact

| Area | Files |
| --- | --- |
| Marks and indicators | New `Views/HarnessMark.swift`, new status mapping and `StatusIndicator` in `Views/SessionVisuals.swift`; remove `StatusDot`, `StatusBadge`, `ProcessLabel`; retire `HarnessKind.symbolName` in `AppModel.swift` |
| Notice bar | New `Views/NoticeBar.swift`; `ContentView.swift` |
| Sidebar | `Views/SidebarView.swift` |
| Toolbar and session | `Views/MainWindowToolbar.swift`, `Views/SessionPageView.swift`, new status popover view; delete `Views/SessionContextBar.swift`; title/subtitle in `ContentView.swift` |
| Home | `Views/HomeView.swift` |
| Sheets | `Views/LaunchPanel.swift`, `Views/RecoveryForm.swift`, `Views/OpenCodeConfigurationPicker.swift` |
| Settings | `Views/SettingsView.swift`, `Views/OpenCodeConfigurationSettings.swift` |
| Window visibility | `AppModel.swift`, `ContentView.swift` (occlusion observation next to `WindowKeyObserver`) |
| Copy | `Strings.swift`, `Resources/en.lproj/Localizable.strings`, `Resources/zh-Hans.lproj/Localizable.strings` |
| Tests | `Tests/MuxHavenMacTests` |

Nothing changes in `MuxHavenCore`, `MuxHavenHost`, `MuxHavenIngress`, the hook or the Host service.

## 15. Verification

**Automated, test-first, in `Tests/MuxHavenMacTests`:**
- The indicator mapping for every `StatusLabel` and process state, including precedence, stale handling and the no-indicator cases.
- The motion predicate, which is false when the window is not visible, Reduce Motion is on or the state is stale.
- Home summary and group-summary counts, with zero parts omitted.
- Every new or changed string key existing in both localizations.
- Run `swift test`, `swift build` and `swift build --product MuxHavenMac`.

**Manual, on macOS 26:**
- Use a local demo review bundle (`MUXHAVEN_DEMO=1`); never replace the user's running app.
- Check light and dark appearance, Increase Contrast, Reduce Motion and VoiceOver.
- Surfaces to check:
  - sidebar rows for every indicator;
  - the toolbar in live, read-only and ended states;
  - the status popover;
  - Home hover controls by mouse and keyboard;
  - notice bars;
  - launch tiles for found, missing and failed discovery;
  - the recovery form for OpenCode and shell;
  - the configuration editor;
  - Settings reached by sidebar, menu and Command-comma, staying in the main window, with Command-W returning Home.
- Confirm animations stop when the window is miniaturized or fully covered.
- Confirm Take control does not flash during a normal attach.
