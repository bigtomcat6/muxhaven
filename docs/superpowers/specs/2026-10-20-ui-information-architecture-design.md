# MuxHaven UI Information Architecture

- **Date:** 2026-10-20
- **Status:** Approved 2026-10-20. Each section was agreed with the user in conversation; the user then delegated remaining decisions to the design agent, which chose English and Simplified Chinese for user-facing text.
- **Depends on:** [Phased delivery and G1 revision](2026-10-19-phased-delivery-design.md) (draft) and the [local Host lifecycle design](2026-10-16-local-host-lifecycle-design.md).
- **Scope:** window structure, navigation, session grouping, home and session pages, new-session flow, attention and notifications, and data ownership for the macOS app.
- **Out of scope:** visual style beyond status semantics (palette, typography, icon set), settings screens, split panes, multiple windows, a menu bar extra, launch templates, and command wrappers that monitor manually started harnesses.

## 1. Intent

The user runs sessions in a mixed way: one or two primary sessions they watch, and several in the background. The app must show at a glance which session needs them and what it needs, get them there in one action, and never show a status the Host did not observe.

Success criteria:

- From any page, one shortcut reaches the next session that needs the user.
- A permission request, failure or completion in a session the user is not looking at is noticed without watching the app (Phase 2).
- Sessions stay where the user put them; nothing moves between groups on its own.

## 2. Agreed decisions

| Topic | Decision |
| --- | --- |
| Home page | Sessions grouped by project; groups that need the user come first. |
| What a group is | Automatic repository groups plus user-created workspaces, in a single level; a workspace can claim repositories. |
| Group membership | Decided once, when the session is created; changed only by the user moving it. |
| Session page | Persistent sidebar on the left, one terminal on the right; no split panes in V0.x. |
| Creating sessions | ⌘N opens the launch panel; ⌘T starts a shell immediately; both open the new session's terminal with keyboard focus. |
| Notifications | Posted only when the user cannot see the session; per-group mute; Dock badge; menu bar extra deferred. |

## 3. Window and navigation

One main window. A persistent sidebar on the left (⌃⌘S toggles it); the main area shows either **Home** or one **Session**.

| Shortcut | Action |
| --- | --- |
| ⌘0 | Show Home |
| ⌘J | Open the next session that needs you (Phase 2) |
| ⌘N | Open the launch panel (Phase 2) |
| ⌘T | Start a shell immediately and open it |
| ⇧⌘T | Choose a folder, then start a shell there and open it |
| ⌘W | Close the session view and return to Home; the session keeps running |
| ⌃⌘S | Toggle the sidebar |

Ending a session is a separate, confirmed action ("End session…"), never a side effect of closing a view.

User-facing text is localized; V0.x ships English (base) and Simplified Chinese. Copy in this document is the English base.

## 4. Groups

### 4.1 Kinds

| Kind | Identity | Name | Notes |
| --- | --- | --- | --- |
| Repository group | Absolute path of the Git common directory | Directory name of the main worktree | All worktrees of one repository share a group; each session row shows its own branch. |
| Directory group | Absolute, standardized launch directory | Last path component | For sessions launched outside any repository. |
| Workspace | UUID | User-chosen | Created by the user; may claim repositories. |

### 4.2 Assignment at creation

When a session is created, its group is computed once and stored:

1. the workspace chosen in the launch panel, if any;
2. otherwise the first workspace (in creation order) that claims the launch directory's repository;
3. otherwise the repository group of the launch directory;
4. otherwise the directory group of the launch directory.

The group is never recomputed. Changing directory inside a shell, switching branches, or a workspace claiming a repository later does not move an existing session.

### 4.3 Manual moves (Phase 2)

- Drag a session row onto another group, or use **Move to…** with any repository group, directory group, workspace, or a new workspace as the target.
- When a workspace claims a repository, ask once: "Move the N existing sessions from <repository> too?" Default answer: no.

### 4.4 Group lifecycle

- A repository or directory group disappears when it has no sessions, including retained ended records.
- A workspace persists until the user deletes it. Deleting asks where its sessions go; the default returns each session to the repository or directory group of its launch directory.
- Collapsed state and mute are per group and persisted (Phase 2 for persistence).

### 4.5 Ordering

- **Between groups (user amendment, 2026-10-25):** keep a persisted manual order. Session activation, activity, attention and process state do not move a project. On first migration, remember the existing computed order; newly discovered projects append to the end. Drag a project title above or below another title to move the entire project, including its child rows. Commit on successful drop, retaining the previous order if preferences cannot be saved. Temporarily absent groups retain their saved positions so loading history or reconnecting does not shuffle projects.
- **Within a group (user amendment, 2026-10-25):** support persisted manual session order, shared by the sidebar and Home. Before manual arrangement, use pinned first, then creation order. Explicit placement takes precedence over this fallback. Live and ended sessions remain separate; each partition supports manual order. Status changes do not alter placement within a partition. Persist retained record identities so reconnecting the GUI or recovering a terminal attempt preserves its position. Temporarily absent records retain their saved slots.
- **Ended sessions** sit in a collapsed "Ended (N)" part at the bottom of their group.
- Ordinary pointer hovering does not change project ordering. Attention badges and the oldest-needing-you navigation remain independent of manual project positions.
- **Drag transition amendment (2026-10-25):** while a project is actively dragged, the sidebar previews the proposed order and animates sibling projects out of its way. A compact system-material card follows the pointer; the source project remains as a dimmed placeholder. This provisional order is separate from Home and saved preferences. Only an accepted drop saves it; Escape or dropping outside the project area restores committed positions. Use short, interruptible motion and honor Reduce Motion by removing positional animation. Newly discovered groups remain usable as targets during the drag.
- **Session drag amendment (2026-10-25):** session drags use the same floating card and dimmed placeholder, with sibling rows yielding during hover in both the sidebar and Home. Dropping above/below another row saves that exact slot; dropping on a group header or empty group moves membership and appends within the matching live/ended partition. Hover does not change persisted membership or positions. Escape/outside drop restores committed state. Invalid final targets must not commit the last valid hover. Accepted asynchronous membership changes are drained before GUI quit; failed preference writes do not move membership, and Host failures restore the previous saved order.

### 4.6 Repository resolution

Pure file reads, never running `git`:

- Walk up from the launch directory to the nearest `.git`. A directory is both the Git directory and the common directory. A file containing `gitdir: <path>` (relative paths resolved against the file's directory) names the Git directory; if that directory contains `commondir`, the common directory is that path resolved against the Git directory, otherwise the Git directory itself.
- The branch comes from `<git dir>/HEAD`: `ref: refs/heads/<name>` gives `<name>`; a 40-character hexadecimal value is a detached HEAD shown as its first 7 characters. A `HEAD` larger than 4 KiB or in any other shape yields no branch.
- Paths are resolved through symbolic links before comparison. The branch is re-read every 5 seconds while it is on screen. Branch is display information only and never affects membership.

## 5. Status vocabulary

| Agent status | Label | Color |
| --- | --- | --- |
| `waitingForInput` | Waiting for approval or an answer, with elapsed time | Amber |
| `working` | Running, with elapsed time | Blue |
| `completed` | Completed (marked unread until viewed) | Green |
| `failed` | Failed | Red |
| `cancelled` / `idle` | Cancelled / Idle | Neutral |
| `disconnected` | Monitoring lost | Neutral |

- Monitoring labels replace the status when there is nothing to show: **Not monitored** (no adapter, for example a plain shell) and **Completion only** (an adapter that cannot observe starts), drawn with a dashed neutral marker.
- A stale status (spec §9 of the phased delivery design) is drawn dimmed.
- Process state is shown separately and never merged with the agent status: **Ended (exit code N)** and **Ending…**. A failed launch produces no session.
- **Needs you** means: waiting for approval or an answer and not stale; or failed or completed and unread. The Home "Needs you" button, ⌘J, the Dock badge and notifications all use this definition.
- A session becomes **unread** on each transition into `completed` or `failed`, and becomes read when it is shown in the main area while the window is key.

## 6. Home page

- **Header:** "Needs you N · ⌘J" button (Phase 2) and a New button.
- **Group card header:** kind icon (folder for repository or directory group, stack for workspace), name, branch (repository groups), counts per status, "New session here", and collapse.
- **Session row:** harness icon, name (custom name, else terminal title, else harness name), one-line description, status label with elapsed time. Description precedence: the latest attention text (for example "Wants to run: npm run migrate"), then the terminal title, then the first prompt from the launch panel; otherwise empty. Program-supplied text is sanitized (control and format characters removed, 200 characters at most).
- **Pinned sessions** additionally show the last 3 non-empty lines of their terminal as read-only plain text, refreshed about once per second while visible. A preview never takes the terminal's control grant and is never persisted.
- **Ended sessions:** the collapsed "Ended (N)" part; each can be forgotten.
- **Actions:** click a row to open the session; context menu: Pin or Unpin, Rename…, Move to… (Phase 2), End session… (confirmed: "End “<name>”? Its processes will be stopped."), Forget (ended sessions only). Drag rows onto groups (Phase 2).
- **Empty state:** headline "Start your first session", one line of explanation, and a New session button.

## 7. Session page

- **Sidebar:** Home (⌘0), New session (⌘N), then the same groups and order as Home in compact form — status dot, name, elapsed time or unread dot — with collapsible groups.
- **Header bar:** session name, group name and branch, status label, and a More menu with the same actions as the Home context menu.
- **Terminal:** the display-only terminal view of the phased delivery design (§4). Hidden or tiny views never resize the PTY. The display grid never grows past the Host's 512 × 256 maximum; extra space is left as a margin at the right and bottom. The view reports its keyboard focus (first responder in the key window) to the Host, which passes focus events to programs that asked for them. Its grid size is sent to the Host as soon as the view is in a window and visible, so a new session's programs start at the size they are shown (decided 2026-10-20). It looks like the system Terminal app's default profile — font, colors and background opacity — read at launch and whenever MuxHaven becomes active; the client sets default colors only before a view's first frame and never derives palette colors itself (the Host sends all 256); a font or opacity change rebuilds the terminal view, which reattaches and receives a full resynchronization, so no cached color is ever written back over the Host's (decided 2026-10-21); with a translucent background the window stops painting its own background and other areas paint theirs.

## 8. Creating sessions

**Launch panel (⌘N, Phase 2)**

- **Harness:** Shell, OpenCode, Claude Code or Codex. A harness not found is still listed, marked "Not found", with how to install it. Executables are located through the user's interactive login shell (`$SHELL -l -i -c`, reading the answer of `command -v <name>` from a marker line), because apps started from the Dock do not inherit the terminal `PATH` and many users extend it only in `.zshrc` (amended 2026-10-22 after Phase 2 acceptance run 1); results are cached and refreshed when the panel opens if older than 60 seconds.
- **Directory:** recent projects and workspaces plus "Browse…". Prefilled from context: the group whose "New session here" was used, or the current session's launch directory.
- **First prompt:** optional; shown for agent harnesses only; delivered with the per-harness mechanism verified in Phase 1A.
- **Group:** computed by §4.2 by default; "Put in workspace…" overrides it.
- Return creates the session. The panel remembers the last harness and directory. A launch failure is shown inline in the panel (for example "Can't find claude. Check that it's installed.") and creates no session.
- After creation the session page opens with keyboard focus in the terminal.

**Instant shell (⌘T):** a login shell in the current session's launch directory on the session page; on Home, the last used directory, else the home directory. It opens immediately and shows **Not monitored**. A harness started by typing its command in such a shell is also not monitored; wrappers that change this are deferred.

**Shell in a chosen folder (⇧⌘T, also in the Home New button's menu; added 2026-10-20):** the same login shell, started in a folder picked from a standard folder panel that opens at the ⌘T directory. Until the launch panel exists, this is how a session gets a launch directory — and therefore a group — other than the current one.

## 9. Attention outside the app (Phase 2)

- Post a macOS notification when a session enters waiting-for-input, failed or completed — once per transition — only if the user cannot see that session: the app is not frontmost, the window is minimized, or another session or Home is shown.
- Title "<group> · <harness>"; body is the session description. Clicking it opens that session's terminal.
- Transitions within 3 seconds are combined into one notification ("3 sessions need you").
- Groups can be muted from their context menu. Muted groups post no notifications but still count towards Needs you and the badge.
- The Dock badge shows the Needs you count and is hidden at 0.
- Notification permission is requested when the first agent session is created, not at app launch.
- Notifications need a bundled `.app` with a bundle identifier; the `swift run` development executable cannot post them.

## 10. Data ownership

| Owner | Data |
| --- | --- |
| Host (`TerminalSession`) | Identity, title, launch directory, harness, harness session, process state, `createdAt`, `lastActivityAt`; terminal preview text on request (`preview(_:lines:)`); a catalogue stream (`sessionUpdates()`). Agent status joins in Phase 2. |
| App, per session (keyed by `TerminalSessionID`) | Group, resolved repository, pinned, custom name, unread. In memory in V0.x, because sessions end with the app; persisted once Phase 3 lets sessions outlive the app. |
| App preferences (Phase 2) | Workspaces (ID, name, claimed repositories), per-group collapsed and muted state, recent directories (10 at most), last launch-panel choice. Stored as JSON in Application Support (directory 0700, file 0600). No terminal content, prompts or previews are persisted. |
| Core, pure logic | Repository resolution, creation-time group assignment, group and session ordering. |

## 11. Delivery

- **Phase 1 (Track B):** repository resolution and grouping logic; Home with repository and directory groups, pinned previews, collapse (in memory) and the ended part; the session page with sidebar and header bar; ⌘0, ⌘T, ⇧⌘T, ⌘W, ⌃⌘S; pin, rename, end and forget. Without Track A, rows show process state and "Not monitored".
- **Phase 2:** status and attention from Track A, unread and Needs you, ⌘J, the launch panel and ⌘N, workspaces with claiming, moves, drag and drop and their prompts, preference persistence, notifications, Dock badge, mute, and persisted manual project ordering (amended 2026-10-25).

## 12. Testing

- **Repository resolution:** plain repository, linked worktree (`.git` file plus `commondir`), relative `gitdir`, launch from a subdirectory, non-repository directory, detached HEAD, oversized or malformed `HEAD`.
- **Grouping:** assignment precedence; a later claim does not move existing sessions; groups needing you first; running before idle; stable order inside a group despite status changes; pinned first; empty repository groups disappear; empty workspaces last; ended sessions separated.
- **Host:** `preview(_:lines:)` returns the last non-empty lines; `sessionUpdates()` emits a snapshot on subscription and after changes; `lastActivityAt` advances on output.
- **UI:** no automated UI tests in V0.x; navigation and grouping checks are added to the G1-R human acceptance checklist.

## 13. Deferred and open

- Deferred: visual style, menu bar extra, split panes, multiple windows, launch templates, harness command wrappers, per-session mute.
- Open: how the 100 retained ended records should be distributed when one group produces most of them (currently a global limit that drops the record that ended longest ago).
