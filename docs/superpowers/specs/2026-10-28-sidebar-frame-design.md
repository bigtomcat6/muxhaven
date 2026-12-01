# Sidebar Frame

- **Date:** 2026-10-28.
- **Status:** Decisions made by the user on 2026-10-28 and revised on 2026-10-29 after comparing the [Night Slate](2026-10-28-night-slate-appearance-design.md) window with the reference screenshot.
- **Amends:** [UI icon and status refinement](2026-10-26-ui-icon-status-refinement-design.md) §5 (sidebar) and the group symbols it uses.

## 1. Intent and decisions

Bring the sidebar closer to the reference while keeping MuxHaven's own controls and data. One layout serves both themes; Night Slate only changes colors.

The user decided:
- Every group uses the same folder symbol, still shown before the group name. In the sidebar it is drawn open or closed with the group (revised 2026-10-29).
- Status indicators stay at the trailing edge of session rows.
- Selection uses a neutral gray instead of the accent highlight.
- Terminal width does not change.
- The sidebar shares the window's plane instead of floating on a glass panel.
- The sidebar's top keeps only device selection; Home becomes an icon beside the window buttons, and the sidebar toggle follows the sidebar's trailing edge.
- No separate Agents section.

## 2. Selection

- SwiftUI backs a macOS `List` with an `NSTableView`. A row-level helper turns off that table's highlight (`selectionHighlightStyle = .none`), and each selected row draws a 6 pt rounded `.quaternary` fill.
- Selection, arrow-key navigation and the VoiceOver selected state still belong to the table. Only the drawing changes.
- If a future system stops using a table, the native highlight simply remains.

## 3. Structure

- **Group symbol:** `folder` for repositories, folders and workspaces, everywhere `GroupKey.symbolName` is used (sidebar, Home, menus, drag previews). Workspaces are no longer distinguished by symbol.
- **Project header:** an open or closed folder in the secondary color, the name in semibold, the expand chevron right after the name, then the mute mark and an add button at the trailing edge. SF Symbols has no open folder, so the sidebar draws both folder states with one stroke. The add button opens New Session for that project, like the context menu's "New session here…", and shares the trailing column with session status symbols. Home and menus keep the `folder` symbol.
- **Project rows:** a project's rows are indented 18 pt and joined to the open folder by a dashed tertiary tree line: a trunk under the folder's center, with a short branch to each row's icon (├, and └ for the last row, which also ends the trunk). The indent leaves the branch two dashes before a 2 pt gap. The list's rows are 32 pt with no spacing between them, so each row draws its own segment over its full height in 4 pt dash periods, and the segments meet without a break. Collapsed projects draw no line; an empty project's "drag sessions here" text sits where a row's icon would, as its last row.
- **Dividers:** the dividers between navigation, projects and the footer are removed.
- **Footer:** the Settings row becomes a capsule showing background Host health, live terminals against the 32-terminal limit, and a gear. Health is orange while the Host reports an availability problem or a retention warning, green otherwise. The capsule opens Settings and shows the selection fill on the Settings page; ⌘, is unchanged.

## 4. Window layout

- **No split view:** macOS 26 always draws a `NavigationSplitView` sidebar on its own inset glass panel, and AppKit offers no public way to turn that off (`NSGlassEffectView` styles are only regular and clear). The window therefore lays out the sidebar and detail itself, and the title bar background is hidden in both themes, so the sidebar, title bar and window backdrop are one plane.
- **Sidebar column:** 240 pt by default, resizable from 200 to 320 pt by dragging its trailing edge. Hiding animates unless Reduce Motion is on: one reveal value advances per display frame and drives the column, the title bar item and the window title together, because a SwiftUI animation does not reach `NSToolbar` layout. The sidebar stays mounted while hidden, with its status animations stopped. Width and visibility are not saved between launches. In the default theme a separator line marks the edge; Night Slate's card already does.
- **Title bar:** one leading toolbar item holds Home (an icon, shown selected on Home) and the sidebar toggle. The item ends at the sidebar's trailing edge, so the toggle stays 8 pt inside it, a short divider marks the edge and the title starts past it. When the edge leaves too little room, as with the sidebar hidden, both controls sit beside the window buttons with no divider. View › Show/Hide Sidebar (⌃⌘S) replaces the split view's command.
- **Device selection:** the sidebar's top row. The selected device shows its icon and name; others show only the icon. Only This Mac exists until dual-Mac support, so there is no add button yet. New session stays in the toolbar, the empty Home page and ⌘N.
- **Card:** with the sidebar hidden, Night Slate's card is also inset from the leading window edge.
- **Home column:** Home's groups sit in a centered 720 pt column, like the reference's content column. The column widens to a row's natural width when that is wider (for example a long title or a pinned preview), up to the page width. Notice bars stay full width.

## 5. Excluded

Adding or switching to other devices (planned for dual-Mac work), usage or cost figures (no data source), tabs (separate OpenCode v2 work), toolbar buttons, terminal width, and row-height changes.

## 6. Verification

- A hosted sidebar list leaves the table's native highlight off.
- The Home column keeps its width for narrow content, widens for wider content, and never exceeds the page.
- Localization coverage for new strings.
- Full `swift test`, `swift build`, `swift build --product MuxHavenMac`, and demo-mode captures in both themes at the default width, a wider sidebar and with the sidebar hidden. Demo sessions are simulated.
