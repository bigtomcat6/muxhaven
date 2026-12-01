# MuxHaven macOS Native UI Refinement

- **Date:** 2026-10-23 (Australia/Sydney).
- **Status:** Detailed design for review. The user approved the native-list direction and the density rule: ordinary sessions use one compact line; waiting or exceptional states may expand. This written specification has not yet been approved.
- **Authorization:** Documentation only. No application implementation, deployment-target change, dependency change, commit, or release is authorized by this document.
- **Baseline:** Existing UI, the interactive design discussions, and the working tree inspected on this date. HEAD was `3118150`; the tree contained existing uncommitted changes. Source observations below describe that working tree, not a claim about a clean revision or an installed binary.
- **Depends on:** [UI information architecture](2026-10-20-ui-information-architecture-design.md), [Phase 2 preview design](2026-10-21-phase-2-v0-1-preview-design.md), and [local Host lifecycle](2026-10-16-local-host-lifecycle-design.md).
- **Document language:** English, following repository instructions; proposed product labels include English and Simplified Chinese.
- **Review revision:** Source/API consistency review on 2026-10-23; corrections and remaining native-runtime checks are recorded in section 17. This is still a design draft, not an implemented or runtime-validated UI.

## 1. Intent and approved direction

MuxHaven is a native Mac workspace for a small number of foreground terminal sessions and additional background sessions. Users need to identify which session needs attention, understand why, and reach its terminal without losing context.

The user likes the existing application's visual character. Preserve its light gray sidebar, quiet content surfaces, system typography, compact density, project grouping, and single-terminal detail area. Improve hierarchy and control consistency without introducing a different visual identity.

The approved direction is:

1. Prefer actual SwiftUI/AppKit controls and their macOS 26 appearance.
2. Use one vertical, project-grouped Home list rather than a card grid.
3. Keep ordinary session rows compact. Show an additional explanation for waiting and exceptional states.
4. Give Agent state visual priority over routine terminal-process state, while keeping their meanings separate.
5. Retain existing group ownership, session ordering, shortcuts, lifecycle boundaries, and attention rules.

The minimalist-ui guidance informs restraint, spacing, and limited semantic color. Native platform behavior takes precedence over its web-specific button shapes, fonts, card borders, icon libraries, and entrance animations.

### 1.1 Success criteria

- A user can distinguish the session name, Agent status, and actionable reason without reading a full path or opening a terminal.
- Main-window controls look and behave like controls from a macOS 26 app, including inactive-window and keyboard-focus states.
- Ordinary sessions remain as compact as the accepted refinement preview; space is spent on meaningful exceptions and pinned previews.
- Closing a view, collapsing a group, opening a menu, or inspecting status cannot end a process, acknowledge an approval, or fabricate a successful outcome.
- Light/dark appearance, reduced transparency, increased contrast, keyboard navigation, and VoiceOver remain usable.

## 2. Scope and relationship to existing decisions

### 2.1 Included

- Main-window title and toolbar composition.
- Sidebar row hierarchy and native disclosure/selection behavior.
- Home list, project headers, session rows, pinned previews, and ended records.
- Agent/process status presentation and a read-only status-details popover.
- Session-page chrome surrounding the existing terminal renderer.
- Native controls in the existing launch sheet, dialogs, menus, and Settings scene.
- Layout adaptation, accessibility, localization, compatibility, and future acceptance criteria.

### 2.2 Excluded

- Changes to Host ownership, PTY lifetime, terminal emulation, ingress, adapters, notifications policy, or status inference.
- Split terminals, multiple main windows, a menu bar extra, remote control, authentication, new launch templates, or new shell wrappers.
- A new theme system, user-configurable density, a preferences redesign, search/filter features, or a permanent inspector column.
- Enabling the first-prompt capability. `AppModel.firstPromptSupported` is currently `false`.
- Changes to installation, signing, packaging, deployment target, or release acceptance.

### 2.3 Proposed amendments

This document supplements the information architecture. Only the following visual provisions are proposed to replace earlier descriptions after this written design is approved:

| Existing provision | Refined design |
| --- | --- |
| Home uses project cards | One inset native list, grouped by project/workspace, with lightweight section boundaries |
| Home header contains page title and actions | Page identity and global actions move into the native window toolbar |
| Session header repeats name, group, and branch in content | Window title/subtitle carry identity; a compact content strip carries status and session actions |
| Agent/process states use several similarly prominent capsules | Agent state is primary; routine process state is secondary; exceptional process state remains visible |
| Custom radio-like harness rows | Native radio-group Picker inside the existing sheet/Form |

All other grouping, persistence, notification, lifecycle, and deferred-scope decisions remain authoritative. Working-tree behavior that is newer than the older UI specification must be preserved; in particular, sections 7 and 9 below record current status and attention semantics. This design does not independently resolve unrelated differences between older documents and code.

Distinguish preservation from proposed presentation: the current sidebar does not yet render unread/attention accessories, and the read-only status popover is new. These are proposed views of existing data, not existing implemented controls. Relocating global actions into the toolbar, changing row composition, and adding those presentations do not authorize changing the underlying model.

### 2.4 Preview boundaries

The conversation previews approved layout and density, not pixel-perfect system rendering. Their HTML chrome, sample terminal output, sample availability flags, and simulated interactions are not implementation requirements.

- The actual app uses native window controls and SF Symbols, not the preview's text substitutes.
- The prototype's status dialog becomes an anchored native popover.
- The prototype's sample task names do not authorize automatic renaming of real sessions.
- Prototype density/scenario controls are review aids, not new app settings.
- The prototype may keep unread markers for comparison and simulate cycling between sessions. Production must retain actual read-state rules and the existing oldest-needing-you action.
- Narrow browser previews are not a proposed iPhone layout or a reduction of the Mac window minimum size.

## 3. Native component contract

“Native” means using the system control and its interaction/accessibility semantics. Constructing an `HStack` of text and symbols is a native SwiftUI composition, but does not make it a built-in status widget. The terminal renderer is an explicit exception.

| Surface | Required component or API | macOS 26 treatment | Scope / fallback |
| --- | --- | --- | --- |
| Main window | Existing SwiftUI `Window` scene | System title bar, traffic lights, window geometry and inactive state | Preserve one main window |
| Navigation shell | `NavigationSplitView` | System sidebar material and navigation behavior | Existing macOS 14+ baseline |
| Sidebar | `List(selection:)`, `.listStyle(.sidebar)`, `Section` | Native selection, disclosure, keyboard behavior, and scroll treatment | Retain existing route tags and collapse bindings |
| Title/subtitle | `navigationTitle`, `navigationSubtitle` | Native window identity rather than an in-content title replica | Keep project/branch information available when truncated |
| Global actions | `.toolbar`, `ToolbarItem` / `ToolbarItemGroup`, `Button`, `Menu(content:label:primaryAction:)` | Let the system draw toolbar control backgrounds and overflow | Preserve New's primary click and separate menu indicator |
| Toolbar group spacing | `ToolbarSpacer` only if distinct groups need it | macOS 26-specific API | Availability guard; use ordinary toolbar items/groups below 26 |
| Home collection | `List`, `.listStyle(.inset)`, `Section` | Native list structure, scrolling, separators, focus and context menus | Use the macOS inset style, not iOS-only inset-grouped styling |
| Section/ended disclosure | Sidebar: existing `Section(isExpanded:)`; Home: explicit native `DisclosureGroup` in the inset list | System disclosure control, without assuming sidebar-only affordances in an inset list | Only outer group collapse is shared; Home's ended disclosure stays local |
| Session activation | Native `Button`/list action with a composed row label | Native activation and accessibility | Preserve single-click opening; no required double click |
| Session/group actions | `Menu` and `.contextMenu` with existing shared actions | System menu layout, disabled state, keyboard navigation | No HTML-like custom floating menu |
| Status details | `.popover`, native `Text`, `LabeledContent` where appropriate | Native anchored popover | Read-only information; not a permanent inspector |
| Launch panel | `.sheet` containing `Form` and `Section`, `.formStyle(.grouped)` | System sheet presentation and controls | Reuse current launch context and lifecycle |
| Harness choice | `Picker` with `.pickerStyle(.radioGroup)` | Actual radio controls, keyboard selection and accessibility | Keep unavailable options visible and disabled |
| Directory input | Native `TextField`; `Menu` for recent locations | System field focus, selection, editing, menu behavior | Preserve existing validation and abbreviation rules |
| Directory chooser | Existing AppKit `NSOpenPanel` through `FolderPicker` | Real system directory sheet | Directory-only, single selection; cancellation is a no-op |
| Workspace choice | Native `Picker` with menu style | System pop-up selection | Show only when existing workspace context requires it |
| Launch progress/error | `ProgressView`, `Label`, semantic error text | Native progress indicator; readable inline error | No custom spinner or success inference |
| Rename/end/delete prompts | Existing `.alert` / `.confirmationDialog` and button roles | System dialogs and keyboard conventions | Preserve exact destructive-action scope and defaults |
| Application quit | Existing AppKit `NSAlert` in `AppDelegate` | Native application-termination confirmation | Preserve live-session warning, Cancel, asynchronous shutdown, and existing default button |
| Notifications / Dock | Existing `UNUserNotificationCenter`, `NSApp.dockTile.badgeLabel` | System notification presentation and Dock badge | Retain permission timing/options, mute, click routing and badge policy; no new prompt |
| Attention/unread accessory | Native `Label`/`Text`; system `.badge` where it preserves the required sidebar meaning | Native layout and accessibility instead of a painted count capsule | Attention is not automatically an unread result; no invented numeric count |
| Scroll boundary | Native List/toolbar scroll-edge behavior | Prefer automatic macOS 26 scroll-edge treatment | No custom gradient overlay and no effect added over terminal text |
| Non-navigation sidebar controls | Native button plus `.selectionDisabled(true)` where needed | Prevent action rows from accidentally changing List selection | macOS 14+ API; verify action still works with keyboard |
| Copyable details | `LabeledContent`, `Text.textSelection(.enabled)`, `.help` | Native labels, copy selection and tooltips | Only existing sanitized data; no custom clipboard menu is needed |
| Settings | Existing `Settings` scene, grouped `Form`, `Toggle` | Native Settings controls | Retain present shell-integration scope |
| Empty Home | `ContentUnavailableView` with native action buttons | Platform empty-state composition | Available within the macOS 14 baseline |
| Status indicators | Small SwiftUI shapes / SF Symbols plus `Text` | Semantic colors and system text | App-specific composition; no claim of a built-in Agent-state control |
| Pinned preview | Read-only `Text` with monospaced system font | Plain native text on a quiet semantic surface | Never a second interactive terminal |
| Terminal | Existing `TerminalAttachmentView: NSViewRepresentable` and display-only SwiftTerm view | Preserve terminal profile and Host palette | Not a system terminal control; do not replace it for cosmetic uniformity |

Use standard controls first; an AppKit bridge is appropriate only for behavior the app already needs and SwiftUI cannot provide correctly. No private APIs or new UI dependency are proposed.

The native List does not guarantee correct semantics for every combination of nested controls, drop targets, and disclosure. These combinations require the concrete checks in sections 6.4 and 15. Do not interpret “native” as permission to change single-click opening, group membership, or keyboard behavior to match a different control's defaults.

## 4. Window, title bar, and toolbar

### 4.1 Window structure

Retain the existing default size of 1100 × 720 points and minimum size of 820 × 520 points. Retain sidebar sizing at minimum 200, ideal 240, maximum 320 points unless native layout verification reveals an actual clipping issue. These values describe the current baseline, not new fixed pixel requirements.

The left column remains persistent and resizable. The detail column contains Home or one session. The app's system sidebar toggle and existing `SidebarCommands` remain the authoritative visibility controls.

Use the automatic native toolbar/window style initially. Do not force a custom title-bar height, paint behind traffic lights, remove the system sidebar toggle to draw a substitute, or turn off system grouping merely to match a browser picture.

### 4.2 Toolbar content

| Context | Title | Subtitle | Actions |
| --- | --- | --- | --- |
| Home | Home / 首页 | MuxHaven | Needs you when count > 0; New session |
| Session | Existing display name | Group and branch, when known | Same global actions; session-specific More remains in the status strip |

The New action opens the existing launch panel. Preserve the existing `Menu` primary-action pattern: clicking the body opens the panel, while the native menu indicator exposes instant Shell, Shell in a chosen folder, and New workspace. Do not turn it into a menu-only action requiring an extra click to create a session. The sidebar New entry is retained as a convenient existing entry point, not a separate workflow.

Needs you is a normal toolbar action with a count. Use restrained semantic emphasis when nonzero. Hide the complete toolbar item at zero; do not leave an empty glass group. Its accessible label communicates the count and action. Shortcut hints belong in menus/help; the real toolbar need not permanently print every shortcut as the prototype does.

On narrower windows, let native toolbar overflow work. Keep New and Needs you reachable from their existing menus and shortcuts. A long title must truncate before it displaces controls. Full identity is available through help/accessibility and session details.

### 4.3 Window closing, quitting, and demo identity

Keep `NSWindow.allowsAutomaticWindowTabbing = false`. A native redesign must not enable tabbed windows, create another main-window scene, or replace the app-owned model/Host on each view appearance.

Closing the main window with its close button is distinct from quitting: `applicationShouldTerminateAfterLastWindowClosed` returns false, so the app and in-process terminals continue. Notification activation can reopen the main window through `showWindow`. Explicit application termination uses the existing `NSAlert` when live sessions exist, then the existing asynchronous end-all/Host shutdown path. Preserve Cancel and existing button defaults; do not replace this with an unconfirmed standard Quit action.

Cmd-W's intended main-session action remains Home. The current implementation is an application-wide local key monitor keyed only on `.session`, not on the focused window or presented sheet. Its behavior while Settings, a sheet, or the new popover is active must be recorded as a pre-existing command-scope limitation, not assumed to be standard per-window handling. This document does not silently authorize changing that monitor. Any required correction needs a separately reviewed behavioral change.

Retain `DemoBanner` whenever `model.isDemo` is true on both Home and session routes. Native `Label` and semantic warning styling are sufficient. Do not hide the demo identity to make the window resemble production.

## 5. Sidebar

- Retain Home, New session, then the current project/workspace groups.
- Preserve folder/stack SF Symbols, group mute indication, disclosure, route selection, context menus, and drag targets.
- Session rows contain the status marker, existing display name, and a compact attention/unread indication when applicable. Pin information remains available without replacing the status meaning.
- Derive a new attention accessory from existing `needsYouSince`/read data. Use “Unread” only for an actual unread outcome or unread hint; a fresh input wait can still need attention after being viewed. A status marker alone is not an unread flag. Do not synthesize the count `1` merely to get a native badge appearance.
- Use the system selection background and foreground treatment, including inactive-window selection. Do not hard-code the browser preview's gray selected row.
- Retain `StatusDot` semantics: a non-live terminal process or an outlined `StatusLabel` uses the neutral dashed marker; otherwise the live terminal's marker follows the Agent label. An ended Agent with a retained outcome can still have a colored marker when its terminal remains live. Every marker also has a textual accessibility description.
- Avoid wrapping ordinary sidebar names into multiple lines. Truncate at the end and expose the complete sanitized name via help and accessibility.
- Home and sidebar bind disclosure to the same existing `collapsedGroups` state. Collapsing a group neither moves nor stops its sessions.
- Preserve the manual project ordering amendment below. New status UI must not re-sort individual sessions or cause rows to move under the pointer.

User amendment (2026-10-25): persisted manual project order now replaces the activity/attention ranking and hover-freeze policy described by the original refinement. Sidebar and Home consume the same stable `model.sections` order. New projects append; project-header drag/drop changes only group positions and uses a distinct data type from session UUID drags. See UI information architecture §4.5. Stable identity must keep actions and popovers attached to the correct session during updates.

Sidebar groups currently show live session IDs followed directly by ended IDs. Keep that compact structure. Only Home has the inner “Ended (N)” disclosure; it is separate from the outer group collapse shared with the sidebar. The sidebar New action must remain an action, not become a selectable route.

Keyboard selection opens the selected route through the existing binding. Merely focusing a disclosure, New action, or context menu must not select an unrelated session.

## 6. Home list and density

### 6.1 Collection layout

Replace repeated bordered project cards with a single inset `List`. Each project/workspace has a lightweight native section header. Avoid zebra striping as an extra visual layer. Use native separators and system insets; do not draw a border around every group or row.

Use an explicit native `DisclosureGroup` for Home group expansion, with the group label, New, and More controls arranged without nesting buttons inside a button. `Section(isExpanded:)` is retained in the sidebar, where the sidebar style supplies the disclosure affordance; do not assume an inset List automatically displays the same control. Session content remains identifiable List rows, not one large stack treated as a single row. Keep section boundaries lightweight without duplicating the title in both a Section header and a DisclosureGroup label.

The section header contains disclosure, kind icon, group name, optional unambiguous branch information, a low-emphasis count, New here, and More. Counts must be labeled: “2 sessions” is not interchangeable with “2 running terminals.” Use current group data and its actual meaning.

Preserve the current header count's source, `GroupSection.runningCount`, which is derived from `process.isLive` and includes starting and terminating processes. It is not the number of Agents working. Prefer the explicit copy “N active terminals” / “N 个活动终端”; keep the count hidden at zero and do not silently substitute a total or an Agent-state count. A common branch may be shown when the known branch set across live and ended records has one value; mixed branches remain per-session metadata. Do not infer a repository-level branch from the first row.

Except for the manual project ordering amendment, session ordering, workspace claiming, session drag-and-drop destinations, per-group mute, and all existing menu actions are unchanged. Preserve the native empty-workspace drop target and the collapsed ended-record subsection. No context-menu operation is removed because it was absent from the small prototype menu.

The original activity/attention group ranking is retained only to establish an initial order for previously unseen groups; the 2026-10-25 amendment then preserves those positions. Cmd-J still chooses the oldest-needing-you session independently. Within a group, live sessions are pinned-first and then in creation order; ended records retain their separate creation order. Empty workspaces keep their saved position.

### 6.2 Row anatomy

An ordinary row has three visual regions:

```text
status marker | session name   tool / branch / optional description | Agent state + age/unread
                actionable or exceptional reason, when needed
                pinned terminal preview, only for pinned sessions
```

The name is primary, normal-to-medium system weight. Tool, branch, ordinary description, and elapsed metadata are secondary. Agent state stays readable at the trailing edge. Do not make every name bold or give every state a filled capsule.

Use the existing display-name precedence: custom name, sanitized terminal title, then launch harness name. Do not generate task names, remove host/path components from stored titles, or rename sessions automatically. Visual truncation is permitted; the complete sanitized title remains available in help and details.

Use the implemented description path exactly: `session.attentionText` (nonempty sanitized attention from a non-ended activity), otherwise the sanitized terminal title. Suppress a description identical to the display name. There is no first-prompt fallback in current Home or notification code, and this design adds none. A title is context, not evidence of the cause of a failure or an approval request. When no semantically supported reason is available, use a neutral state explanation rather than presenting a command/title as a verified reason. Do not resurrect attention text from an ended harness by bypassing the existing helper.

### 6.3 Expansion rules

| Situation | Default layout |
| --- | --- |
| Working, retrying, idle, cancelled, ordinary completed | One compact line; optional ordinary description fits inline |
| Waiting for input | Second line with the observed reason, or the neutral waiting explanation |
| Failed | Second line with available failure context; no fabricated exit reason |
| Monitoring lost | Second line explaining that Agent state cannot currently be confirmed |
| Agent exited but terminal still live | Explicit Agent-exited label and actual Starting/Running/Ending process explanation |
| Terminal starting, ending, ended, or failed to start | Explicit process label; retained Agent outcome, if present, remains separately labeled |
| Stale reported state | “Last known”/“Stale” qualification; no fresh or live-work implication |
| Unread attention hint on an otherwise compact state | Second line for the existing eligible hint, with a neutral attention accessory; do not change Agent status |
| Pinned session | The applicable row layout plus up to three existing terminal-preview lines |

The second line is one line by default, allowed to wrap to two at the minimum supported window width or when needed for localized actionable text. Longer sanitized content is accessible through details and the terminal. Never reduce text size solely to avoid wrapping.

The accepted density is a layout policy, not a fixed-height clipping rule. Begin with native list row metrics; use approximately 8–10 points of vertical content inset only where custom row composition needs it. A normal row should remain roughly 32–36 points tall at default system text size, excluding section spacing. These are visual verification targets, subordinate to readable text, native metrics, and accessibility.

There is no density preference in this scope. The “comfortable” option in the discussion preview was only a comparison aid.

### 6.4 Activation and competing controls

- A single click on the primary row area opens the session; keyboard activation uses native Button/list behavior.
- Clicking the status control opens details without opening the terminal or explicitly mutating read state; normal model/key-window updates still apply as described in section 9.
- Implement the primary action and status action as siblings; do not nest an interactive button inside another button.
- Give sibling buttons explicit appropriate native styles (for example borderless/plain row controls) and verify their hit testing inside List. The default automatic row treatment must not cause one click to invoke both navigation and details. Preserve native focus/accessibility rather than replacing activation with a tap gesture.
- Preserve context menus and dragging on the session row. Drag initiation must not accidentally open details or end a process.
- Home has no new multi-selection or double-click requirement.

Keep the existing native `draggable`/String transfer representation and `model.drop` validation of known session UUIDs. Drop anywhere supported by the current design: group header, among rows, or empty-workspace hint, including collapsed groups through their header. List can intercept drops differently from a ScrollView; verify the actual receiving surface rather than assuming the old outer-card modifier works unchanged. Do not substitute `onMove`, enable arbitrary row reordering, accept paths/commands as sessions, or create sessions on an external text drop. The existing Move to menu remains the keyboard alternative.

Use stable session/group IDs for list rows, disclosure state, menus, and popover targets. Never use the display name, row index, status text, elapsed time, or a changing count as identity. If a targeted session disappears, dismiss its popover and use the existing route-removal behavior; do not redirect an action to whatever occupies its old row.

### 6.5 Pinned previews and empty states

Pinned previews retain the existing last-three-nonempty-lines behavior, about-once-per-second refresh while visible, sanitization, read-only ownership, and no persistence. Use a quiet semantic text background and monospaced caption text. Do not add syntax coloring, terminal controls, a preview terminal attachment, or card chrome.

Moving this content into List must not multiply polling tasks during row reuse or create an interactive terminal behind a preview. Preserve cancellation when the preview is removed/collapsed and verify native List view lifetime in the future implementation; source inspection alone does not prove offscreen polling behavior. Failed/empty preview reads remain blank rather than manufacturing a terminal outcome.

Do not expand more rows simply because their processes are alive. No ongoing decorative animation is needed.

Empty Home uses `ContentUnavailableView` with a terminal SF Symbol, “Start your first session,” one short explanation, and New session. Retain its existing secondary instant-Shell action. An empty workspace stays as a normal section with its drop hint; it does not become a whole-window empty state.

## 7. Status semantics and visual hierarchy

### 7.1 Sources and precedence

Use `StatusLabel.label(for:)` and current model data; this view refinement must not introduce another state machine. Current source already maps an ended harness with a non-outcome state to `.exited` rather than continuing to show `.working`. Do not reintroduce the earlier contradictory presentation seen in an older running binary.

Preserve its precedence: no activity becomes Not monitored; an ended non-outcome activity becomes Agent exited; otherwise lost monitoring/disconnection takes precedence over the underlying Agent state. An idle activity without the started-event capability becomes Completion only. A retained result must not bypass monitoring-loss precedence merely because a details view can still read the raw outcome.

Agent activity, terminal process state, and monitoring capability are different facts:

| Input/presentation state | Primary label | Secondary information | Treatment |
| --- | --- | --- | --- |
| `.working` / `.retrying` | Working / Retrying with known age | Tool/branch | System blue text/marker; no permanent spinner |
| Fresh `.waiting` | Waiting for you | Actual request or neutral reason | System amber; expanded reason |
| `.completed` | Completed | Unread only when model says so | System green; no inference from quiet output |
| `.failed` | Failed | Actual available context; unread if applicable | System red; expanded reason |
| `.cancelled` / `.idle` | Cancelled / Idle | Optional context | Secondary/neutral |
| `.notMonitored` | Not monitored | Monitoring not attached | Neutral outlined/dashed marker |
| `.completionOnly` | Completion only | Only completion events are observable | Neutral; not “Idle” or “Working” |
| `.monitoringLost` | Monitoring lost | Current Agent state cannot be confirmed | Neutral explicit warning text; not success |
| `.exited` while terminal live | Agent exited | Actual process state: Starting, Running, or Ending | Neutral; `isLive` must not be translated blindly to Running |
| Ended harness with retained completed/failed/cancelled result | Retain the result selected by `StatusLabel` | Agent exited; separate terminal process state | Result is historical, not an active Agent |
| Any stale result allowed by the model | Last known: [result] | Stale qualification | Lower emphasis plus words, not opacity alone |
| Terminal starting/terminating/exited/failedToStart | Preserve known Agent label if meaningful | Exact process label; exit code only when supplied | Process label must remain immediately visible; no invented success or code |

For stale data, present available reported timestamps as historical information; do not invent a last-seen timestamp or a freshly running elapsed timer. Missing times are omitted, not replaced with zero.

`TerminalStatus.since` is when that Agent state began, not when monitoring was last heard from and not necessarily a turn duration. Label any historical timestamp accordingly. Follow the current stale-bearing `StatusLabel` cases; do not mark an arbitrary working state stale merely because its timer is old. `lastTurnDuration` is not a live timer and does not need a new dashboard field.

The catalogue exposes `waitingForInput` and optional sanitized attention text, but no typed approval-versus-question discriminator. Use the generic waiting label in this scope. Do not add a classifier, parse attention prose, or infer request type from the provider name. A more specific approval label is deferred until a separately approved data contract supports it.

### 7.2 Process-label placement

- Ordinary `.running` sessions on Home do not need a repeated blue “Running” process capsule. That process fact is available in status details.
- Only routine `.running` is de-emphasized this way. `.starting`, `.terminating`, `.exited`, and `.failedToStart` retain explicit process labels. For `.exited(code: nil)`, show “Terminal ended” with no numeric code. Preserve existing handling of start-failure reasons; do not expose a raw diagnostic string as new UI content.
- Ending, ended, launch-related, or Agent-exited/process-live distinctions are shown inline because they affect interpretation.
- The session page always offers the process state as secondary text in its compact status strip.
- Process exit code 0 is a process fact, not proof of successful Agent work.
- A failed launch remains a launch-sheet error and creates no placeholder session.

### 7.3 Read-only status popover

Anchor a native popover to the status control. Display the current Agent/tool, Agent state, monitoring capability when relevant, terminal process state, group, branch if known, and launch directory. Include the complete sanitized title or attention reason when the row truncates it.

The popover is not a new telemetry store. It reads existing data, handles disappearance of a session gracefully, and does not itself write read state, change grouping, control the terminal, request a new grant, or send an approval. Native key-window transitions and catalogue updates still exercise the existing model read policy; do not suppress them to maintain the prototype's fixed unread markers. Return focus to its trigger on dismissal when it still exists; Escape closes it. Do not force terminal focus from a Home details popover.

Distinguish the launch tool (`session.harness`) from the producer of a retained status (`activity.harness`). The existing row/helper `currentHarness` falls back to the launch tool after an activity ends. If these differ, details must label the latter as the previous Agent/status source rather than attributing its result to Shell. Display the immutable launch directory as such, not as the shell's current working directory.

The model does not expose whether a request is an approval, a new detailed failure cause, or a last-successful-heartbeat time. Omit unsupported fields. Use the same eligible attention helper as Home, so stale/ended request text is not presented as a newly actionable permission.

A long path can be selected/copied from native text. Expose the full name and reason to accessibility independently of pointer hover. Prefer native popover adaptation rather than a full-screen dimming overlay like the discussion prototype.

## 8. Session page and terminal boundary

Move session identity into native window title/subtitle. Keep only a compact status strip above the terminal: tool, Agent status/details trigger, secondary terminal-process state, and the existing More menu. Do not stack the old identity header underneath the new toolbar.

The terminal fills the remaining detail area. Its contents are not wrapped in a card or covered by a floating glass toolbar. Standard application chrome may use system materials; terminal colors, opacity, and text selection remain owned by the existing profile/presentation path.

Preserve all of the following:

- `TerminalHost` owns PTYs; views attach/detach without owning process lifetime.
- `TerminalSessionID` and `HarnessSessionID` remain separate identities.
- The client consumes Host presentation data, not raw PTY output.
- Hidden/tiny views do not resize the PTY; the existing maximum grid and margin behavior remain intact.
- Profile changes retain the existing view-recreation/resynchronization rules. Do not alter the Host palette to match app chrome.
- Preserve session identity and `TerminalAttachmentView.ProfileKey` as the existing recreation boundaries. Updating a title, timer, unread accessory, toolbar, or popover must not recreate the terminal view, acquire a new attachment, or overwrite its focus state.
- Newly created/opened sessions receive terminal keyboard focus through the existing focus path.
- Dismissing a sheet/popover restores appropriate focus; terminal keystrokes must not leak into a dismissed form or vice versa.
- Cmd-W returns to Home and does not end the terminal. End session remains a separate, confirmed operation.

A persistent instructional footer is not required in production merely because the prototype showed one. Keep the existing in-process lifetime limitation visible in an appropriate Home/help location without permanently consuming extra terminal rows.

Respect the custom `WindowTranslucency`/`WindowKeyObserver` bridges and `FocusTrackingTerminalView`. A SwiftUI focus modifier is appropriate for native form fields but does not replace AppKit first-responder reporting for the terminal. Preserve the distinction between a key main window, focused terminal, Settings window, and presented sheet.

## 9. Attention, read state, and shortcuts

Preserve `NeedsYou.since(activity:read:)` rather than recomputing the count from colors or visible labels. Current reasons include:

1. Waiting for input, not stale, with the harness not ended.
2. Unread completed or failed outcomes.
3. An unread structured attention hint, tracked by its attention sequence.

An exited harness may retain an unread outcome or hint. Merely being idle, unmonitored, disconnected, or a running terminal is not a new attention reason. Use current model precedence, including its oldest reason, rather than expanding this list in UI code.

The current `openNextNeedingYou()` opens the session that has needed attention longest. It is not a new round-robin carousel. Keep the toolbar, shortcut, Dock badge, and notifications aligned with the existing source of truth.

The current model calls `markShownSessionRead()` when the route changes, when `windowIsKey` changes, and after catalogue snapshots. Its guard is “main window key and route is this session”; it does not inspect text focus or whether a sheet/popover obscures content. Home previews/details do not switch the route and must not call `markRead` themselves. While a session route is already active, existing key-window/snapshot updates can still clear read state during or after a popover. Do not promise that opening any popover freezes unread state, and do not add an occlusion policy under the guise of styling. Group mute affects notifications, not attention counts.

Keep notifications and Dock presentation native through the current `AttentionNotifier`. Do not request permission at app launch or when a new toolbar appears. Preserve existing alert/sound/badge permission options, burst behavior, missing-bundle-identifier handling, and single/combined notification click routing. Clicking a single notification restores the main window and its known session; combined or unavailable targets follow the existing oldest-attention behavior.

| Shortcut | Preserved action |
| --- | --- |
| Cmd-0 | Home |
| Cmd-J | Open the oldest session needing the user |
| Cmd-N | Existing launch sheet |
| Cmd-T | Instant Shell using current directory-selection rules |
| Shift-Cmd-T | System folder chooser, then Shell |
| Cmd-W | Close session view and return Home; terminal continues |
| Control-Cmd-S | Native sidebar visibility |
| Cmd-comma | Existing Settings scene |

## 10. New-session sheet, dialogs, and Settings

### 10.1 Launch sheet

Retain the current approximately 520-point sheet width as a starting point, allowing height/scroll adaptation for errors, installation help, and localization. Avoid fixed-height content or disabling scrolling when it clips information on shorter windows.

Order the native form as follows:

1. Harness radio-group Picker: Shell, OpenCode, Claude Code, Codex.
2. Directory TextField, Recent locations Menu, and Browse button using the existing `NSOpenPanel`.
3. Workspace Picker, only when the current context has workspaces.
4. Inline validation/launch error and progress, then Cancel and Start buttons.

For harness lookup, preserve asynchronous discovery, current login-shell lookup, cache behavior, and refresh rules. Looking up, available, and not found are distinct states. An unavailable harness remains visible, disabled, and accompanied by its existing installation guidance. Native radio-group styling must not discard per-option availability information; if necessary, put explanatory text adjacent to the Picker rather than fabricating radio glyphs.

Current lookup-pending options are selectable; only `found == false` disables a choice. Start is disabled while `launching`, and pressing Start while the chosen tool is still unresolved performs the existing lookup/validation path. A previously remembered choice can remain selected when later found unavailable; do not silently replace it with Shell or another provider. Verify disabled-option behavior with mouse and keyboard in the native Picker rather than assuming a disabled child label is sufficient. If SwiftUI cannot preserve that contract on a supported OS, a narrow AppKit native radio-button bridge is preferable to drawn circles; this is a fallback to validate, not a new dependency or a claimed tested solution.

The first-prompt field stays hidden while the existing capability is false. Future capability enablement belongs to its own approved work; an attractive form mockup is not evidence that provider launch arguments are supported.

Retain directory prefill precedence, recent locations, manual path editing, `~` expansion, validation, and workspace overrides. The folder picker remains directory-only and cancellable. Do not replace it with a custom file browser.

The concrete precedence is the invoking group's newest session directory when available, otherwise an empty workspace's first verified claimed repository worktree (in saved claim order), otherwise the current session's launch directory, otherwise last launch directory/home. Empty-workspace claim fallback was amended on 2026-10-27: infer a main worktree only from a `.git` claim whose repository resolves back to that same common directory; skip unavailable or unresolvable claims rather than launch inside Git metadata. Recent workspace choices use the same group directory resolution. A workspace invocation still selects that workspace even when it is empty. Choosing a recent workspace sets both directory and workspace. Choosing an ordinary recent directory or using Browse preserves an already selected workspace; it must not implicitly reset the override to Automatic. Keep a cancelled native folder panel from altering either value.

Return invokes the existing Start validation path; Escape invokes Cancel. Prevent duplicate launches. A launch error stays inline with entered data intact and creates no session; a successful launch opens the existing session route with terminal focus. The current Cancel button clears `model.launchPanel` but does not cancel the unstructured Task started by `start()`. An already-started operation may still finish and adopt/open a session after dismissal. This is a pre-existing limitation, not an intended guarantee that Cancel stops a launch. Do not quietly add cancellation, disable Cancel, or change Host ownership in this visual refinement; any behavioral correction requires separate review. Include this case in later native acceptance.

### 10.2 Existing dialogs and menus

Use the current native rename, workspace-create/rename, move/claim, end-session, and delete-workspace dialogs. Keep their existing default and destructive roles. In particular, claiming a repository must not silently move existing sessions, and closing a sheet is not ending a session.

Retain Pin/Unpin, Rename, Move to, End session, and Forget where applicable. Keep group mute, workspace claiming, rename, deletion, and destination choices. Shared actions remain shared between Home, sidebar, and session page.

Instant Shell and Shell in a chosen folder retain their existing launch-error alert through `model.launchError`; the launch-sheet inline error is not a replacement for those paths. Cancelling the folder panel creates nothing.

Keep native menu `Toggle` items for repository/workspace claims, with their current checkmarks and binding semantics. Do not replace them with a new single-selection Picker that accidentally changes transfer/release behavior. Preserve end-versus-forget eligibility based on the actual process state and the existing workspace-delete destinations, including workspaces that contain only ended records.

### 10.3 Settings

The existing `Settings` scene, grouped Form, shell-integration Toggle, explanation, and restart requirement already fit this direction. Only native spacing/localization/accessibility corrections are in scope. Do not add appearance, density, remote connection, or Agent configuration sections.

Preserve the existing shell-integration capability and its restart boundary. A manually invoked tool can be monitored through the existing integration when enabled and supported; do not hard-code “manual launch is always unmonitored” from a mockup. The exclusion of new shell wrappers in section 2 does not remove existing integration.

## 11. Appearance, layout adaptation, and accessibility

### 11.1 Typography, symbols, and color

- Use system semantic font styles (`body`, `callout`, `caption`) and system monospaced text for terminal previews, paths, and command snippets where useful.
- Use SF Symbols for folders, workspaces, terminal, pin, mute, disclosure-related actions, and more menus. Use actual native disclosure controls rather than drawing their arrows.
- Use semantic foreground/background/separator colors and the user's system accent color for native selection/default actions. Do not commit the HTML preview's hex values as an app theme.
- Reserve blue, amber, green, and red for their existing state meanings. Color is accompanied by text, shape, or an accessible label.
- Do not introduce editorial serif headings, giant section titles, decorative gradients, heavy shadows, entrance cascades, or animated work dots.
- Let macOS manage glass on navigation/toolbars. Home content stays legible on quiet system surfaces; do not apply `.glassEffect()` to every list row or status indicator.

Let native scrolling containers choose their automatic scroll-edge treatment where content actually passes beneath system chrome. Do not add a custom fade/blur overlay. An explicit `scrollEdgeEffectStyle` is a macOS 26-only adjustment to consider only after an observed native rendering problem; it is not required here. Do not use `backgroundExtensionEffect()` around terminal text: it extends content by mirroring it and is not needed for this text workspace. Preserve the existing window-backdrop integration instead of globally hiding List/Form backgrounds with `scrollContentBackground(.hidden)`.

### 11.2 Width and text priority

At the existing minimum window size, preserve the native sidebar and a usable terminal/detail area. Within a Home row, priority is: session name and state, actionable reason, then tool/branch/ordinary description. Truncate optional metadata before essential state. Move exceptional information to its second line rather than shrinking text.

Use system default control sizing first; reserve small controls for local section actions. Section names and localized labels must not collide with New/More buttons. Long titles and paths use truncation/help, not horizontal scrolling of the entire window.

Do not translate the HTML spacing into unsupported platform modifiers: `listRowSpacing` and `listSectionSpacing` are unavailable on macOS in the inspected SDK. Use the native style's metrics first and supported row-content padding/insets only as needed. Do not force a fixed row height for two-line reasons or pinned previews.

### 11.3 Accessibility and focus

- Test VoiceOver names and values for session status, elapsed time, unread, pin, mute, disclosure, and unavailable harnesses.
- Ensure icon-only buttons have localized labels and help. Do not rely on color or hover as the only explanation.
- Keep native keyboard order, focus rings, menu traversal, radio selection, and default/cancel buttons.
- A selected sidebar row retains readable status contrast in active and inactive windows; selected-state text must follow system legibility rather than a fixed dark status color.
- Increase Contrast and Reduce Transparency must preserve clear boundaries. Reduce Motion removes nonessential app animation; normal system transitions remain system-managed.
- Do not animate group reordering or row height changes so that the user chases an action target.
- Refreshing a timer or preview must not reset selection, interrupt text selection, or announce an entire list repeatedly.

## 12. Localization and copy

Reuse existing keys where their meanings match. Proposed wording below clarifies subjects; it does not create new states. Final text must fit both English and Simplified Chinese without abbreviating away the distinction between Agent and terminal.

| Meaning | English | Simplified Chinese |
| --- | --- | --- |
| Attention action | Needs you (N) | 需要你（N） |
| Generic input wait | Waiting for you | 等待你处理 |
| Active work | Working | 工作中 |
| Limited monitoring | Completion only | 仅监控完成 |
| No monitoring | Not monitored | 未监控 |
| Monitoring lost | Monitoring lost | 监控中断 |
| Harness exited | Agent exited | Agent 已退出 |
| Live terminal process | Terminal process: Running | 终端进程：运行中 |
| Starting terminal process | Terminal process: Starting | 终端进程：启动中 |
| Terminating terminal process | Terminal process: Ending | 终端进程：正在结束 |
| Terminal exited | Terminal ended (exit code N) | 终端已结束（退出码 N） |
| Terminal exited with unknown code | Terminal ended | 终端已结束 |
| Process failed to start | Terminal failed to start | 终端启动失败 |
| Group live-process count | N active terminals | N 个活动终端 |
| Historical stale result | Last known: [state] | 上次状态：[状态] |
| Unread result | Unread | 未读 |
| No observed reason | Waiting for your input | 等待你的输入 |
| Unknown active state | Current Agent state cannot be confirmed | 无法确认 Agent 当前状态 |

“Waiting for approval” is deferred: current structured data does not identify that subtype. Use the generic waiting copy above. Do not parse terminal text to manufacture a distinction the adapter has not reported.

## 13. Compatibility and API evidence

The repository currently targets macOS 14 with Swift tools 6.2. Preserve that baseline for this design. “Use macOS 26 native controls” primarily means building with the appropriate SDK and allowing standard controls to adopt the system's current appearance, not treating every control as newly introduced in 26.

- Standard navigation, List, toolbar, Form, radio-group Picker, popover, Settings, and AppKit folder panels remain native on supported older systems.
- Gate `ToolbarSpacer` at macOS 26 if used. Earlier systems retain the same commands with ordinary toolbar grouping; do not emulate glass or silently drop actions.
- No new custom glass-effect API is required by this specification.
- Current SDK interfaces were inspected for `ToolbarSpacer` (macOS 26), `InsetListStyle` (macOS 11+), native radio-group Picker, and `selectionDisabled` (macOS 14+). `scrollEdgeEffectStyle` and `backgroundExtensionEffect` require macOS 26; neither is required for this design. `listRowSpacing` and `listSectionSpacing` are unavailable on macOS. This is API evidence, not proof that the proposed UI has compiled or rendered correctly.
- Native appearance must ultimately be verified in a macOS 26 build, including the existing terminal transparency/window-backdrop integration. An HTML preview cannot validate that interaction.

The review distinguishes native opportunities from unnecessary replacements:

| Decision | Components | Reason |
| --- | --- | --- |
| Adopt in the proposed refinement | Inset List, explicit Home DisclosureGroup, radio-group Picker, native status popover and copyable labeled text | Replace custom collection/radio/dialog treatment while retaining existing data and actions |
| Retain and make explicit | Primary-action Menu, menu Toggles, NSOpenPanel, NSAlert, native notifications/Dock badge, Settings scene | Already native; changing their interaction model would create avoidable regressions |
| Use conditionally | `selectionDisabled` on action rows; `.badge` only for truthful supported sidebar semantics; macOS 26 ToolbarSpacer | Useful only where the specific native composition preserves behavior and fits |
| Let the system handle | Toolbar materials, focus rings, selection, separators, scrolling edges, overflow | Avoid drawing a second approximation of platform chrome |
| Do not introduce in this scope | Table, OutlineGroup, permanent inspector, new search, custom glass containers, background extension around terminal text | No current requirement for columns, recursive model hierarchy, extra navigation, or mirrored content; changing controls solely for novelty would change the accepted layout or behavior |
| Preserve existing bridges | TerminalAttachmentView, WindowTranslucency, WindowKeyObserver, FocusTrackingTerminalView | Terminal rendering, palette/transparency, and first-responder semantics are not replaced by a standard SwiftUI control |

SDK evidence was read from the SwiftUI public interface under the installed Xcode macOS SDK. Availability inspection establishes the API boundary only; SwiftUI List disclosure, disabled Picker options, sibling row buttons, drop reception, and focus restoration require the future native checks below.

Primary references consulted for component selection:

- [Apple: Adopting Liquid Glass](https://developer.apple.com/documentation/technologyoverviews/adopting-liquid-glass) — standard controls, restrained customization, and platform appearance.
- [Apple: Build a SwiftUI app with the new design](https://developer.apple.com/videos/play/wwdc2025/323/) — navigation and toolbar adoption.
- [Apple: ToolbarSpacer](https://developer.apple.com/documentation/swiftui/toolbarspacer) — toolbar group spacing.
- [Apple: InsetListStyle](https://developer.apple.com/documentation/swiftui/insetliststyle) — native inset collection style.
- [Apple: RadioGroupPickerStyle](https://developer.apple.com/documentation/swiftui/radiogrouppickerstyle) — native macOS radio selection.
- [Apple: Section](https://developer.apple.com/documentation/swiftui/section) — collapsible section affordance in sidebar-style Lists; do not assume the same affordance in an inset List.
- [Apple: Menu](https://developer.apple.com/documentation/swiftui/menu) — primary-action menus and separate menu access.
- [Apple: selectionDisabled](https://developer.apple.com/documentation/swiftui/view/selectiondisabled(_:)) — excluding non-navigation rows from selection.
- [Apple HIG: Scroll views](https://developer.apple.com/design/human-interface-guidelines/scroll-views) — automatic scroll-edge treatment and appropriate placement.
- [Apple: backgroundExtensionEffect](https://developer.apple.com/documentation/swiftui/view/backgroundextensioneffect()) — mirrored extension behavior, deliberately not proposed for terminal content.

## 14. Source impact boundaries for a future implementation

This is an impact map, not an implementation plan or authorization to edit these files.

| Existing area | Anticipated responsibility |
| --- | --- |
| `Apps/MuxHavenMac/MuxHavenMacApp.swift` | Native window/toolbar integration; retain scene, shortcuts, window bounds |
| `Apps/MuxHavenMac/AppDelegate.swift` | Preserve close/quit lifecycle and native quit alert; existing Cmd-W scope issue is recorded separately, not included as an automatic fix |
| `Apps/MuxHavenMac/ContentView.swift` | Shared toolbar, route title/subtitle, existing dialog orchestration |
| `Apps/MuxHavenMac/Views/SidebarView.swift` | Native selection/disclosure, compact accessibility-aware rows |
| `Apps/MuxHavenMac/Views/HomeView.swift` | Replace card container with native grouped list; conditional row expansion |
| `Apps/MuxHavenMac/Views/SessionPageView.swift` | Remove duplicated identity header; compact status strip |
| `Apps/MuxHavenMac/Views/SessionVisuals.swift` | Refine status/process emphasis; reuse shared actions; read-only details composition |
| `Apps/MuxHavenMac/Views/LaunchPanel.swift` | Native radio Picker and form layout; preserve launch contract |
| `Apps/MuxHavenMac/Views/FolderPicker.swift` | Reuse existing `NSOpenPanel`; no replacement file browser |
| `Apps/MuxHavenMac/Views/SettingsView.swift` | Retain grouped native Settings; only justified layout/accessibility adjustments |
| `Apps/MuxHavenMac/Strings.swift` and localized resources | Subject-specific labels, accessibility/help text |
| `Apps/MuxHavenMac/AppModel*`, Core grouping/status/read state | Reuse current decisions; no semantic changes assumed |
| `Apps/MuxHavenMac/Notifications/AttentionNotifier.swift` | Preserve native notification permission, delivery/click, and Dock badge behavior |
| Terminal attachment, Host, ingress, provider adapters | Preserve behavior and ownership; no cosmetic-driven rewrite |

Any implementation discovery requiring Core/Host behavior changes, new preference persistence, or changes to default shortcuts must be separated from this visual design and reviewed explicitly. Do not overwrite concurrent changes to status handling or acceptance documents.

## 15. Future acceptance criteria

These checks describe required future evidence. None is claimed as completed application validation by writing this document.

| Area | Scenario | Required result |
| --- | --- | --- |
| Native appearance | macOS 26, light and dark, active and inactive windows | System chrome/controls render naturally; no duplicated title/header or unreadable selection |
| Compatibility | Supported pre-26 system | Native fallback remains functional; no unguarded 26-only API |
| Window geometry | 1100 × 720 and 820 × 520; sidebar minimum/maximum | Essential actions and state fit; terminal gains available space |
| Density | Working, waiting, failed, lost, stale, ended, pinned rows | Compact defaults and conditional explanations follow section 6 |
| Long content | Long title/path/branch, Chinese and English, missing reason/time | Useful truncation and details; no invented text, overlap, or microscopic font |
| Grouping | Collapse from Home/sidebar, drag between groups, empty workspace | Shared collapse and existing membership/order/mute behavior preserved |
| Row actions | Mouse, keyboard, context menu, dragging, status trigger | Correct session targeted; nested controls do not trigger unintended navigation |
| Attention | Fresh wait, unread outcome, unread hint, ended harness, stale wait | Same `NeedsYou` count and oldest-first action across existing surfaces |
| Read state | Home details; session details/sheets; main-window key transitions and snapshots | No new explicit mark-read action; retain the existing key-main-window plus session-route guard, including its lack of an occlusion check |
| Status distinction | Agent exit with live Shell; monitoring loss; process ending/exit | Agent/process/monitoring meanings remain separate; no false success |
| Launch | Discovery pending, missing tool, invalid directory, launch error, success | Native form remains usable; no duplicate or phantom sessions; terminal focus on success |
| Capability scope | Current first-prompt gate false | No first-prompt field or implicit capability enablement |
| Menus/dialogs | Pin, rename, move, end, forget, claim, delete workspace | Existing operations and confirmation defaults retained |
| Terminal behavior | Resize, hide/show, profile change, transparent background, focus | No PTY lifecycle change, hidden resize, palette overwrite, or lost input ordering |
| Accessibility | VoiceOver, keyboard-only, increased contrast, reduced transparency/motion | Every actionable state can be understood and operated |
| Settings | Shell-integration Toggle and restart explanation | Existing behavior and scope retained |
| Native disclosure | Home inset List outer group/Ended disclosure; sidebar collapse | Controls render and operate with keyboard; outer collapse shared, Home Ended collapse separate; rows remain individually addressable |
| Native radio choices | Pending lookup, unavailable remembered choice, mouse and keyboard | Pending choices stay selectable; unavailable choices stay visible and cannot be newly selected; no automatic provider change |
| Launch context | Empty workspace, recent workspace, ordinary recent path, Browse cancellation | Preserve directory precedence and workspace override; cancellation leaves selection unchanged |
| Launch dismissal | Start then Cancel while creation is pending | Record existing possible completion/adoption after dismissal; no promise of task cancellation and no unreviewed lifecycle change |
| Window lifecycle | Close main window; Quit with live sessions; cancel quit; notification reopen | Close keeps app/terminals alive; quit warning and shutdown retained; correct main route reopens |
| Cmd-W scope | Main session, Home, Settings, sheet, status popover | Main-session behavior preserved; document actual effects of existing application-wide monitor; any scope correction reviewed separately |
| List drop routing | Header, row area, empty/collapsed group; invalid/external text | Only known session UUIDs move to the intended group; no arbitrary reorder, launch, or unintended navigation |
| Incomplete status data | Nil exit code/time/reason; ended Agent differs from launch tool | No invented code, approval subtype, heartbeat, or failure cause; retained result attributed correctly |
| Terminal identity | Update title/status/timer, open/close details, switch routes | Cosmetic updates do not recreate attachment; profile/session changes retain existing behavior; keyboard focus restored appropriately |
| Notification and Dock | Muted group, unread outcome/hint, fresh wait, single/combined click | Existing count, notification burst/permission, and routing semantics; no permission prompt caused by toolbar appearance |
| Demo identity | Home and session in demo mode | DemoBanner remains visible |

For a later Swift implementation, repository-required `swift test`, `swift build`, and `swift build --product MuxHavenMac` must be run and inspected. Passing these does not establish native window, keyboard, PTY, notification, installation, or human daily-use acceptance. Keep V0.x's existing manual UI-acceptance approach; do not introduce a UI-test framework solely for this design.

## 16. Review and delivery status

- **Already accepted by the user:** native-list direction, preservation of current visual character, and compact rows with conditional expansion.
- **Specified here for written review:** exact native-control mapping, state/details hierarchy, control behavior, compatibility, localization, and acceptance criteria.
- **Delivered in this step:** this design document only.
- **Not performed in this step:** application edits, builds/tests, new implementation plan, staging/commit, installation, or release validation.
- **Next gate:** review this written design. Implementation remains deferred under the user's explicit instruction not to change code.

## 17. Source and native-control review record

### 17.1 Review outcome

The 2026-10-23 review compared this document with the current working-tree implementations, dependent UI/lifecycle specifications, Apple documentation, and installed SDK declarations. It corrected the identified behavioral ambiguities listed below. The revised design preserves the inspected model contracts; native rendering and interaction compatibility remain acceptance work, not a result established by static review.

No application code was changed for this review. In particular, the two pre-existing limitations in section 17.3 are recorded rather than silently redefined or repaired. This review does not authorize an implementation plan or implementation.

### 17.2 Findings and document corrections

| Review finding | Correction / decision | Source evidence |
| --- | --- | --- |
| Collapsible Section behavior was too broadly assumed for Home | Explicit native DisclosureGroup in the inset List; preserve sidebar Section and separate Home ended disclosure | [HomeView](../../../Apps/MuxHavenMac/Views/HomeView.swift), [SidebarView](../../../Apps/MuxHavenMac/Views/SidebarView.swift), Apple Section reference in section 13 |
| Toolbar conversion could remove New's direct action | Preserve primary-action Menu and the existing menu commands | [HomeView](../../../Apps/MuxHavenMac/Views/HomeView.swift), [MuxHavenMacApp](../../../Apps/MuxHavenMac/MuxHavenMacApp.swift) |
| “Read-only popover” could imply unread state freezes | No direct mark-read call; existing route/key-window/snapshot read logic still applies | [AppModel](../../../Apps/MuxHavenMac/AppModel.swift), [NeedsYou](../../../Packages/MuxHavenCore/Sources/MuxHavenCore/NeedsYou.swift) |
| Status details could overstate available data | Generic waiting only; no invented heartbeat/failure cause/exit code; distinguish historical producer and launch tool | [StatusLabel](../../../Packages/MuxHavenCore/Sources/MuxHavenCore/StatusLabel.swift), [TerminalStatusTracker](../../../Packages/MuxHavenCore/Sources/MuxHavenCore/TerminalStatusTracker.swift), [SessionVisuals](../../../Apps/MuxHavenMac/Views/SessionVisuals.swift) |
| `isLive` could become a misleading Running label | Count active terminals; explicitly show starting/terminating/non-running states | [TerminalProcessState](../../../Packages/MuxHavenCore/Sources/MuxHavenCore/TerminalProcessState.swift), [SessionGrouping](../../../Packages/MuxHavenCore/Sources/MuxHavenCore/Grouping/SessionGrouping.swift) |
| Ordering could drift during List conversion | Preserve persisted manual project positions, the oldest-attention action, stable row IDs and supported drop surfaces | [AppModel](../../../Apps/MuxHavenMac/AppModel.swift), [SessionGrouping](../../../Packages/MuxHavenCore/Sources/MuxHavenCore/Grouping/SessionGrouping.swift), [SidebarView](../../../Apps/MuxHavenMac/Views/SidebarView.swift) |
| Native radio conversion could alter launch selection/validation | Preserve lookup-pending choices, disabled missing tools, remembered selection, directory/workspace precedence, and existing Start path | [LaunchPanel](../../../Apps/MuxHavenMac/Views/LaunchPanel.swift), [AppModel+Organization](../../../Apps/MuxHavenMac/AppModel+Organization.swift) |
| Native window and notification controls were under-specified | Preserve NSAlert quit confirmation, close-versus-quit distinction, native notifications/Dock, and demo identity | [AppDelegate](../../../Apps/MuxHavenMac/AppDelegate.swift), [ContentView](../../../Apps/MuxHavenMac/ContentView.swift), [AttentionNotifier](../../../Apps/MuxHavenMac/Notifications/AttentionNotifier.swift) |
| Native text/focus improvements could disturb terminal ownership | Add copyable labeled details; retain existing AppKit first responder, profile recreation boundary and transparency bridges | [TerminalAttachmentView](../../../Apps/MuxHavenMac/Terminal/TerminalAttachmentView.swift), [ContentView](../../../Apps/MuxHavenMac/ContentView.swift) |
| “Native macOS 26” could invite unsupported or unnecessary APIs | Keep macOS 14 baseline; gate ToolbarSpacer; exclude macOS-unavailable spacing APIs; prefer automatic scroll edges and avoid mirrored terminal content | Installed SDK declarations and Apple references in section 13 |

### 17.3 Remaining limitations and evidence required

1. **Launch cancellation is not implemented by dismissing the sheet.** Current Cancel clears the presentation while an already-started task may finish and open a session. This design now describes that behavior accurately. A change to cancellation or its user-facing contract is separate behavioral work.
2. **Cmd-W is intercepted at application scope while a session route is selected.** The monitor does not check which window or presentation owns focus. The new popover and existing Settings/sheets must be exercised during native acceptance; this document does not claim normal per-window handling already exists.
3. **Native composition requires runtime verification.** Check Home disclosure/list row identity, sibling button hit testing, all drop targets, disabled radio choices, toolbar overflow, focus restoration, and terminal backdrop on macOS 26 and a supported earlier system. The absence of a static contradiction does not prove these interactions work.

The review result is a more precise document with explicit implementation constraints and acceptance cases. Builds, application tests, screenshots of an implemented UI, and real terminal/notification acceptance were not performed because this step changes documentation only.
