# V0.1 in-person acceptance and daily-use log

Prepared 2026-10-24, Australia/Sydney. All unchecked cases below are pending; no agent has completed them for the user. Use the current readiness build, not the old `5983e89` installation. See [repair evidence](2026-10-24-preview-readiness.md).

## Record the run

- Run date/time and source revision/diff:
- App bundle path/build identity:
- macOS version:
- Provider versions, only if already displayed:
- Screen sharing inactive; system notification settings observed:
- Known accepted limits:

Quit safely before replacing an installation; quitting ends its terminals. The local build is `build/MuxHaven.app`; verify its source identity against the report. Do not assume the Dock points to the new bundle. Use throwaway work or an already trusted project appropriate for the test. Stop at unexpected login, upgrade, trust or configuration gates and record the blocked step; do not change permissions merely to obtain a pass.

## 1. Starts and shell compatibility

- [ ] L01/L06/L07: from the Dock-launched current app, all installed tools are found; Shell, Claude, Codex and OpenCode each start from the panel.
- [ ] T01–T03: type each supported provider command in a MuxHaven zsh and confirm the expected monitored capability. Record OpenCode's first visible error if it loses monitoring; do not infer a cause from a later successful connection.
- [ ] T05: normal zsh startup behavior remains intact; an originally unset ZDOTDIR remains unset, explicit values remain intact.
- [ ] Start then Cancel during a slow lookup/create: no late route jump, no newer panel dismissal; any already-created terminal ends. Cancellation does not undo work already performed by the program.
- [ ] Shell integration off/on behaves as described by Settings after restart; preserve the user's preferred final setting.

## 2. Agent status and attention

- [ ] Claude: working → completed; Bash approval waiting. Write/Edit private capture is complete; real application waiting/recovery acceptance still requires adapter integration.
- [ ] Codex: two different turns each produce completion; approval hint evidence recorded separately. Completion-only is expected; do not require unsupported working/permission states.
- [ ] OpenCode: launch readiness, working/completed/error/cancel, and permission ask/reply on available real scenarios. Record blocked scenarios without changing permission modes.
- [ ] Needs you includes waiting requests and unread outcomes; Cmd-J visits the oldest; reading an outcome clears it while an unresolved wait stays.
- [ ] End an active harness: no live Working timer remains. Ended unread completion still counts until read.
- [ ] Attention-first group order freezes while hovering the sidebar, then updates after leaving.

## 3. Notifications, Dock and mute

Use two disposable sessions. Perform these in person without screen sharing. Observe actual macOS banners and clicks; test-suite PASS or a successful notification request is not evidence of display.

- [ ] Hidden session finishes or waits: banner appears with correct session/group.
- [ ] Currently visible session finishes: no banner for that session.
- [ ] Two sessions finish within three seconds: combined notification, correct count; click opens one of those sessions, never an unrelated older wait.
- [ ] Dock badge matches Needs you and clears at zero; record system badge permission if unavailable.
- [ ] Close the main window while app remains running; notification click reopens the correct session.
- [ ] Muted group produces no banner but still counts toward Needs you; unmute restores notifications.

## 4. Native operations and persistence

- [ ] Cmd-W from main session returns Home and its real process continues; closing Settings or cancelling a sheet preserves the selected main session.
- [ ] Drag a real disposable session onto another group's sidebar rows/header and Home target; process continues and destination is correct.
- [ ] Rename/move/claim/release/delete workspace as applicable; delete returns sessions to their own groups when chosen.
- [ ] Restart safely: workspace, collapse/mute, recents and last harness persist; running sessions do not (known V0.x limit).
- [ ] Terminal typing, resize, selection/copy/paste, IME and returning from a sheet work normally on the user's setup.

## 5. Deferred Claude file-tool capture

Follow-up, 2026-10-24: the user authorized operator-run capture and two narrow exceptions (this temporary directory's trust and this session's manual-mode switch). Write/Edit pending → allow once and pending → deny were observed; see the [capture report](2026-10-24-claude-file-tool-capture.md). The earlier instructions below remain the general procedure, not a claim that capture is still missing. Application integration and acceptance are still unchecked.

Run later, when ready, from the repository root:

```sh
python3 scripts/harness-capture/claude.py
```

Follow the exact [RC2 file-tool checklist](../../../scripts/harness-capture/README.md#rc2-file-tool-permission-capture--claude-code-2130x): Write/Create and Edit pending → allow once, separate pending → deny; safe throwaway files only. Stop at every login/upgrade/trust/global-config gate, including the fresh capture folder. Do not force permission mode or substitute Bash evidence. Return only the printed directory path and blocked-step names. Raw payloads remain private. Adapter work resumes after privately deriving the observed structure.

Codex approval and OpenCode evidence, when needed, use the respective user-operated commands and gate rules in that same capture-kit README; they are not automated by this checklist.

## Gate and one-week log

Gate result: PENDING. User sign-off/date: PENDING. Each mandatory case must pass or have an explicit user-accepted, bounded limitation before claiming acceptance.

Choose the daily-use start date after the gate decision; no week has been scheduled or claimed completed.

| Day/date | Work actually performed | Missed/duplicate attention | Terminal/launch/UI issues | Severity and disposition |
| --- | --- | --- | --- | --- |
| 1 / | | | | |
| 2 / | | | | |
| 3 / | | | | |
| 4 / | | | | |
| 5 / | | | | |
| 6 / | | | | |
| 7 / | | | | |

Issue entry: case ID, exact observed behavior, expected behavior, reproducibility, build identity, severity, fix/defer/accepted-risk decision. Keep transcripts, prompts, secrets and account identifiers out of the shared log. Exit requires seven days of actual use and all discovered issues triaged, not seven elapsed calendar days alone.
