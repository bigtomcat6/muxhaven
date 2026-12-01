# Phase 2: V0.1 Preview

- **Date:** 2026-10-21
- **Status:** Draft for the user's review.
- **Depends on:** [Phased delivery and G1 revision](2026-10-19-phased-delivery-design.md) (§4, §8, §9), [UI information architecture](2026-10-20-ui-information-architecture-design.md) (§4–§11), and the [G1-R acceptance report](../reports/2026-10-20-g1r-acceptance.md) (PASS WITH ACCEPTED RISK, 2026-10-21).
- **Amends:** UI spec §5 (**Needs you** also counts unread attention hints) and §8 (harnesses typed into a MuxHaven zsh are monitored through shell integration; this replaces "wrappers are deferred").
- **Scope:** all of phased delivery Phase 2 in one delivery (the user's decision, 2026-10-21).

## 1. Intent

V0.1 is the first version the user runs every day. Its job is the product's reason to exist: a session that needs the user is never missed, whether it was started from the launch panel or typed into a shell, and nothing is shown that a harness did not report.

Success: the user works in it as their daily tool for a week (phased delivery §8), and every issue found is triaged.

## 2. Decisions

| Topic | Decision |
| --- | --- |
| Delivery | One spec and one plan for all of Phase 2: status, Needs you, ⌘J, launch panel, workspaces, moves, drag and drop, persistence, mute, notifications, Dock badge and the `.app` bundle. |
| Typed harnesses | Monitored through zsh shell integration (§4.1): MuxHaven's `ZDOTDIR` loads the user's own startup files, then defines `claude`, `codex` and `opencode` functions. No user file is changed. |
| Status ownership | The Host owns adapters, the ingress server, monitors and one tracker per terminal, and publishes status in the session catalogue. The UI never infers status. |
| Unobservable states | Never shown. A harness's declared capabilities decide which labels can appear (§5.1). |
| Attention hints | Bells, OSC 9 and OSC 777 from a harness never change status, but an unread hint counts toward **Needs you** and can notify. This is how a Codex approval request reaches the user. |
| OpenCode session | The monitor binds to the session that received the user's latest prompt (§4.3); switching sessions in the TUI without prompting is a recorded limitation. |
| App bundle | A release build assembled by a script, ad-hoc signed, installed in `~/Applications`; no distribution or notarization. |

## 3. Status pipeline (Host)

### 3.1 Model

- `TerminalSession.harness` keeps the kind the terminal was launched as (a shell, or a harness started directly).
- `TerminalSession.status: AgentStatus` is replaced by `activity: HarnessActivity?` — nil while no harness runs in the terminal (a plain shell shows **Not monitored**). `HarnessActivity` holds: the running harness kind; its declared capabilities (`AdapterCapabilities` moves to Core); the existing Core `TerminalStatus` (agent status, monitoring state, bound harness session, stale flag, attention text, `since`, last turn duration, and `attentionSequence`, which counts attention hints for the terminal's lifetime so a repeated identical hint is still new — decided 2026-10-22); and `ended`, set when the harness exits so the last status stays visible as history. After the harness exits, only an outcome (completed, failed, cancelled) stays as history; anything else shows **Exited** alone (decided 2026-10-23, acceptance RC6). `since` also restarts when the same outcome is reported again after the user typed, so a completion-only harness gets a new completion every turn (decided 2026-10-22); to tell that from a replay, `ParsedSignal.outcome` carries the harness's own identity for an outcome (turn, prompt or message) when the payload has one, and an outcome with the identity of the last one applied changes nothing (decided 2026-10-23 after the review of `5983e89`). A different authoritative outcome identity restarts `since` even without intervening input: a queued next prompt can precede delivery of the previous completion, and the next completion must still become unread and notify (readiness repair, 2026-10-24).
- `TerminalSession.harnessSessionID` mirrors the bound harness session.
- Catalogue publication is unchanged: coalesced to at most one snapshot per 250 ms.

### 3.2 Signal sources

Every signal for a terminal reaches that terminal's `TerminalStatusTracker` on the Host, in arrival order:

1. **Ingress messages** from `muxhaven-hook`: Claude Code hooks, Codex notify, and shell-integration `start` / `end` announcements (§4.1).
2. **OpenCode monitor** events from its loopback event stream, one monitor per running OpenCode.
3. **Terminal events the Host observes:** bell, OSC 9 and OSC 777 become attention hints only.
4. **User input** to the terminal marks `waitingForInput`, `completed`, `failed` and `cancelled` stale (phased delivery §9); it never changes the status.

### 3.3 Trust and binding

Unchanged from phased delivery §9: every message carries `MUXHAVEN_TERMINAL_ID`; the socket checks the peer's user ID; unknown terminals are dropped; the first harness session ID binds, and status from another session is not applied. Program text is sanitized (control and format characters removed, 200 characters at most).

### 3.4 Harness lifetime inside a terminal

- `start <kind> [port]` resets the terminal's tracker, binding and capabilities and sets `activity` for that kind; for OpenCode it starts a monitor on the announced port.
- `end <kind> <exit status>` stops that kind's monitor and sets `ended`; the last status stays until the next `start` or until the user types.
- A harness started directly (launch panel with a non-zsh shell, §4.2) gets `start` from the Host itself, and `end` when the terminal's process exits.
- An announcement for a kind other than the active one, or an `end` without a `start`, is ignored.

### 3.5 Runtime directory and socket

The ingress socket, the zsh integration files and generated files live in a private runtime directory per app instance (directories 0700, files 0600), so a development build and the installed app can run together. Each terminal has its own subdirectory, removed when the terminal ends; the whole directory is removed when the app quits.

## 4. Launching harnesses

### 4.1 Shell integration (zsh)

When the account shell is zsh, the Host starts it with:

- `ZDOTDIR` set to an integration directory inside the runtime directory, `MUXHAVEN_USER_ZDOTDIR` set to the user's original `ZDOTDIR` (or the home directory), and `MUXHAVEN_TERMINAL_ID`, `MUXHAVEN_STATUS_SOCKET` and `MUXHAVEN_HOOK` (the bundled `muxhaven-hook`).
- The integration `.zshenv`, `.zprofile`, `.zshrc` and `.zlogin` each source the user's file of the same name from the original directory when it exists. MuxHaven always starts login shells, so the integration `.zlogin`, read last, restores `ZDOTDIR` to the user's value at its end; child shells and tools then see the user's normal environment.
- After the user's `.zshrc`, three functions are defined, `claude`, `codex` and `opencode`. Each one:
  1. asks `muxhaven-hook launch-args <kind>` for this launch's extra arguments (§4.3); it writes any generated file (Claude Code's settings) under the terminal's own subdirectory of the runtime directory, which the Host removes when the terminal ends, and picks OpenCode's loopback port;
  2. sends `muxhaven-hook announce start <kind> [port]`;
  3. runs `command <kind> <extra arguments> "$@"` inside a zsh `always` block that sends `announce end <kind> $?` whether the program exits normally or is interrupted, and returns the program's own exit status.
- The program runs in the shell, so job control, signals and exit status behave as usual. If `launch-args` fails or the hook is missing, the function runs the plain command and the terminal shows **Not monitored** with the reason. Announcements are one-way: if the socket cannot be reached, the program still runs with its extra arguments and its status simply never arrives, which the terminal shows as **Not monitored**.
- `command claude` bypasses the integration; a preference turns shell integration off. A user alias that expands to the same name still reaches the function.
- Not integrated: shells other than zsh, shells started inside tmux or another multiplexer, and non-interactive shells. They show **Not monitored**.

### 4.2 Launch panel (⌘N)

As UI spec §8: harness (with **Not found** and install hints), directory (recent projects and workspaces, Browse…), optional first prompt (agent harnesses only), and optional workspace. The panel remembers its last choice and shows launch failures inline without creating a session.

- **zsh:** the Host creates a login shell whose integration `.zshrc`, after the user's own, runs the chosen function once (for example `claude "<first prompt>"`), passed in a private environment variable and cleared after use. The harness is monitored exactly as if typed, and the user returns to the shell when it exits.
- **Other shells:** the Host launches the harness directly through its adapter; the terminal ends when the harness exits.
- **Locating harnesses:** through the user's interactive login shell (`$SHELL -l -i -c`), cached for 60 seconds, so an app started from the Dock finds them on the same `PATH` as a terminal, including additions made only in `.zshrc` (for example Homebrew). Interactive startup files may print anything, so the answer of `command -v <name>` is read only from one line that starts with a fixed marker; stdin is `/dev/null`, stderr is discarded, and the 5-second limit and output cap stay. Amended 2026-10-22: acceptance run 1 found Homebrew harnesses "Not found" with `$SHELL -l -c` (RC1).
- **First prompt:** passed with each harness's own command-line form, confirmed from its `--help` output before use (§8).

### 4.3 Per-harness launch arguments

| Harness | Extra arguments | Observed capabilities (Phase 1A captures) |
| --- | --- | --- |
| Claude Code | `--settings <generated file>` with hooks that run `muxhaven-hook`; per-launch hooks merge with the user's other hook sources (observed). | started, input requested, succeeded, session binding |
| Codex | `-c notify=[…]` chaining the user's own `notify` (phased delivery §9), and `-c tui.notifications=true` so approval requests arrive as OSC 9 attention hints (to be confirmed, §8). | succeeded, session binding; approval requests as attention hints once confirmed |
| OpenCode | `--port <free loopback port> --hostname 127.0.0.1`; the port is announced with `start`. | started, input requested and provided, succeeded, failed, cancelled, live monitoring |

OpenCode binding: the monitor binds to the session that receives the user's prompt, and rebinds when a prompt arrives for another session. Session switches in the TUI without a prompt are not observable through any documented endpoint (C3, 2026-10-21), so status keeps describing the session where the user last prompted.

## 5. Interface

Everything in UI spec §3–§10 marked Phase 2 is built as written. The decisions below fill the gaps it left.

### 5.1 Labels per capability

- A harness that cannot observe starts shows **Completion only** (UI spec §5) until a turn ends; Codex is such a harness.
- Claude Code cannot observe that a permission was answered: **Waiting for approval** stays until the turn ends, and dims once the user types in the terminal.
- The row's harness icon follows `activity` (the running harness), and returns to the shell icon after `end`.
- An ended harness keeps its last label with a muted **Ended** marker until the next start.

### 5.2 Needs you, unread and ⌘J

- **Needs you** (amends UI spec §5): waiting for approval or an answer and not stale; failed or completed and unread; or an unread attention hint.
- A session becomes read when it is shown in the main area while the window is key. For attention, the client remembers the `attentionSequence` it has shown; a larger sequence is an unread hint.
- ⌘J opens the session that has needed the user longest. The Home header shows "Needs you N · ⌘J". Project positions follow the manual ordering amendment below.
- User amendment (2026-10-25): project order is persisted and changes only through manual project-header drag/drop, with new projects appended. Activation and attention updates do not reorder projects; see UI information architecture §4.5.

### 5.3 Workspaces and organization

As UI spec §4.3–§4.5 and §10: create workspaces and claim repositories; **Move to…** and drag and drop between groups; deleting a workspace asks where its sessions go; per-group collapse and mute. Preferences are JSON in Application Support (directory 0700, file 0600) holding workspaces, collapsed and muted groups, recent directories (10 at most), the last launch-panel choice and the shell-integration switch. No terminal content, prompt or preview is stored.

## 6. Attention outside the app

As UI spec §9, plus attention hints:

- Notify on each transition into waiting for input, failed or completed, and on each new attention hint, only when the user cannot see the session (the app is not frontmost, the window is minimized, or another page is shown).
- Notifications within 3 seconds are combined ("3 sessions need you"). The title is "<group> · <harness>", the body the session description; clicking opens the session.
- Muted groups post nothing but still count toward Needs you and the badge.
- The Dock badge shows the Needs you count and is hidden at zero.
- Notification permission is requested when the first agent session starts.

## 7. App bundle and runtime

- `scripts/build-app.sh` builds in release mode and assembles `MuxHaven.app`: the app executable, `muxhaven-hook` under `Contents/Helpers`, the resource bundle, a placeholder icon and an `Info.plist` with a local bundle identifier, `LSMinimumSystemVersion` 14.0 and the English and Simplified Chinese localizations (so system menu items are localized too).
- The bundle is ad-hoc signed and copied to `~/Applications`; no administrator rights, distribution or notarization.
- Shell integration uses the bundled `muxhaven-hook`; a development build uses its own build product.
- The Host still runs in the app process (V0.x): quitting ends all sessions, and the quit confirmation stays.

## 8. Evidence still needed

Real sessions are run by the user with the capture kit; agents only read captures privately and commit structure with synthetic values. Nothing writes the user's global configuration.

| Question | How it is answered | If it fails |
| --- | --- | --- |
| OpenCode native permission prompts (the user's configuration auto-allows the test commands) | Find a documented per-launch override (for example an environment variable carrying configuration) and whether it merges with or replaces the user's configuration; add a capture mode that asks for permission for that launch only; the user reruns the permission steps. MuxHaven itself never changes the user's permission behavior. | OpenCode keeps its other capabilities; "input requested" for permissions stays unconfirmed. |
| Codex approval requests | One short user capture with `-c tui.notifications=true`, checking for OSC 9 on an approval request. | Codex stays **Completion only** with no approval hint; recorded. |
| First-prompt arguments | Each harness's `--help`; no session. | The launch panel hides the first-prompt field for that harness. |
| Notifications from an ad-hoc signed app | Local test of the authorization request. | Record it and propose signing with the user's personal development certificate from Xcode. |

## 9. Error handling

- Host or socket unavailable: the functions run the plain command; **Not monitored** with the reason.
- OpenCode stream lost: **Monitoring lost** until an authoritative snapshot; silence or stream end is never read as success. Before the first subscription only, a refused connection is retried within a 5-second total window from when monitoring starts (OpenCode may not be listening yet); any other error, a request with no response headers, or the end of the window is **Monitoring lost**. After subscribing, an error or end of stream is lost at once, and a later successful connection is not a recovery (decided with the user 2026-10-23, acceptance RC3).
- Unknown or malformed events: dropped; status unchanged.
- `muxhaven-hook`: 250 ms budget, always exits 0, links only Foundation and the ingress code.
- Generated files and monitors are cleaned up at terminal end; a failed cleanup is logged, never retried by PID.

## 10. Testing

- Unit tests for pure logic: harness lifetime in the tracker, Needs you and unread, notification combining and suppression, preference round trips, launch-argument generation, and launch-panel validation.
- Shell integration runs real zsh with a temporary home, temporary user startup files and fake `claude`, `codex` and `opencode` executables that record their arguments and environment: the user's files are sourced, the functions are defined, `ZDOTDIR` is restored, arguments and exit status pass through, `always` sends `end` on interruption, and a missing hook falls back to the plain command.
- Adapters keep their capture-derived fixtures; new fixtures come only from new captures.
- No automated UI tests; the UI is verified by the design agent with window-only screenshots and by the acceptance run.

## 11. Acceptance and exit

- A Phase 2 acceptance page like G1-R's covers: each harness typed and launched from the panel; status transitions per capability; Needs you and ⌘J; notifications and the Dock badge while the session is not visible; mute; workspaces, moves and drag and drop; preferences after a restart; the `.app` started from the Dock; and shell integration switched off.
- Exit: one week of daily use, with every issue triaged (phased delivery §8).

## 12. Division of work

- **Design agent:** this spec, the contract changes in `TerminalHost` and `TerminalSession`, all UI (status display, Needs you, ⌘J, launch panel, workspaces and moves, notifications and badge, preferences screen), the acceptance page.
- **Executor:** the Host status pipeline and monitors, shell-integration files and the `launch-args` / `announce` hook commands, harness launch through adapters, the preference store, the runtime-directory change, `scripts/build-app.sh`, evidence tooling and fixtures.

## 13. Out of scope

Shell integration for shells other than zsh and inside multiplexers; a "working" status for Codex; split panes, multiple windows, launch templates and a menu bar extra (UI spec §13); the out-of-process Host (Phase 3).
