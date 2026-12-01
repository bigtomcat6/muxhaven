# Phase 2 acceptance — run 1

- **Date:** 2026-10-22, from 21:41 AEDT.
- **Current state:** run 1 recorded; **not accepted**. Eleven cases fail and eight are blocked. Run 1 was operated by an automated agent (Codex) through screenshots and keyboard/mouse at the user's request; it is not the user's own sign-off.
- **Page:** [Phase 2 acceptance page](https://claude.ai/artifact/1QKei6xdHyBEFsMDzBTAAC) (Task 16 Step 1). Run 1 results arrived as the page's exported text; the page's own store was empty.
- **Authority:** [Phase 2 spec](../specs/2026-10-21-phase-2-v0-1-preview-design.md) §11; [plan](../plans/2026-10-21-phase-2-v0-1-preview.md) Task 16.

## Environment

| Field | Value |
| --- | --- |
| Revision | `5983e89` (feat(mac): notifications, Dock badge and settings), installed with `scripts/build-app.sh --install`, real Host, started from the Dock |
| macOS | 26.4.1 (25E253), arm64 |
| Shell | zsh 5.9 with Oh My Zsh |
| Harnesses | Claude Code 2.1.304, updating itself to 2.1.308 during the run; Codex 0.163.0; OpenCode 1.19.3 |
| Language | Simplified Chinese |
| Operation | Remote control: a screen-sharing client was active throughout, which matters for notifications |

## Results

23 pass, 11 fail, 8 blocked.

| Case | Result | Observation (summarized) |
| --- | --- | --- |
| L01 Launch panel opens | FAIL | Four harnesses listed, directory and no first-prompt field as expected; Codex and OpenCode (in `/opt/homebrew/bin`) marked Not found and disabled. RC1. |
| L02 Inline errors | PASS | Both messages shown; no session created. |
| L03 Recents and Browse | PASS | Recents and the workspace entry listed; Browse fills the path. |
| L04 Shell from the panel | PASS | Keyboard focus in the terminal; Not monitored. |
| L05 Claude Code from the panel | PASS | Idle, then Exited after `/exit`, back in the same shell. |
| L06 Codex from the panel | FAIL | Not found (RC1). |
| L07 OpenCode from the panel | FAIL | Not found (RC1). |
| L08 Remembers last choice | PASS | Also after a restart. |
| L09 New from a group | PASS | Group directory and workspace prefilled. |
| T01 Typed `claude` | PASS | |
| T02 Typed `codex` | BLOCKED | Codex's own folder-trust prompt; stopped there as the page asks. |
| T03 Typed `opencode` | FAIL | Monitoring lost at once and never recovered. RC3. |
| T04 `command claude` | PASS | Stays Not monitored. |
| T05 Own zsh setup | FAIL | Setup loads, but `ZDOTDIR` is `$HOME` with integration on where it was unset before. RC4. |
| S01 Claude working/waiting/completed | FAIL | Working → Completed works; a native Create-file approval left it Working for over 80 s (also on 2.1.308). RC2. |
| S02 Claude Esc | PASS | Stays Working with a running timer, as the page's known limit says; still shown after the harness exited. RC6. |
| S03 Codex completes every turn | BLOCKED | Codex trust prompt. |
| S04 OpenCode full status | FAIL | Monitoring lost throughout (RC3); sub-steps not run. |
| S05 Stale after typing | PASS | |
| Y01 Needs you count | FAIL | The unanswered approval is not counted (RC2); completions are. |
| Y02 ⌘J | PASS | Two real completions opened oldest first; count to zero. |
| Y03 Group order | BLOCKED | Needs a waiting session (RC2); hover freeze not verified. |
| P01 Permission request | PASS | Already authorized for the same app on 2026-10-22; no repeat prompt. |
| P02 Notify when not looking | BLOCKED | Codex trust prompt; a Claude substitute showed no observable banner. |
| P03 No notification while looking | FAIL | No banner while viewing (expected) and none observed from Home. See notifications below. |
| P04 Combine within 3 s | BLOCKED | Could not time two completions within 3 s. |
| P05 Dock badge | FAIL | Needs you 1 and 2, no badge; the app's notification settings show no badge option. RC5. |
| P06 Click after closing the window | BLOCKED | No clickable notification obtained. |
| M01 Mute | BLOCKED | Mute mark and persistence work; muted completion still counts. Notification part blocked. |
| M02 Unmute | BLOCKED | Mark removed; notification part blocked. |
| W01 New workspace | PASS | |
| W02 Move to… | PASS | Process unaffected; new workspace from the menu. |
| W03 Drag and drop | FAIL | Home card drop works; sidebar drop on a group header did nothing (twice). RC7; the operator flags the automation's drag input as a possible factor. |
| W04 Claim | PASS | Default answer is Don't move; new repo-a session joins the workspace. |
| W05 Release claim | PASS | |
| W06 Rename | PASS | |
| W07 Delete | PASS | Default returns sessions to their own groups; empty workspace deleted directly. |
| W08 Workspace in the panel | PASS | |
| R01 Preferences after restart | PASS | Workspace, collapse, mute, recents and last harness kept; sessions not. |
| R02 Preferences file | PASS | `drwx------`, `-rw-------`, no `firstPrompt`; only the expected keys. |
| I01 Integration off | PASS | `claude` runs, Not monitored; Oh My Zsh loads; `ZDOTDIR` unset. |
| I02 Integration on again | PASS | Status returns after a restart. |

## Root causes and owners

| ID | Cause | Cases | Owner and fix |
| --- | --- | --- | --- |
| RC1 | Harness lookup runs `$SHELL -l -c 'command -v …'`, which does not read `~/.zshrc`; this user adds Homebrew to `PATH` only there. Reproduced with the Dock's environment: `claude` found, `codex` and `opencode` not. `$SHELL -l -i -c` with a marker line finds all three in about 1 s. | L01, L06, L07 | Design: amend UI spec §8 and Phase 2 spec §4.2 to an interactive login shell whose answer is read from a marker line. Executor: `HarnessLocator`. |
| RC2 | The Claude adapter accepts `PermissionRequest` only for the captured `Bash` shape; the Write tool's request is dropped by design (no evidence yet). | S01, Y01, Y03 | Executor: capture `PermissionRequest` for file tools on the current Claude Code and accept the shapes the capture shows. Needs the user's consent for a capture. |
| RC3 | A typed OpenCode 1.19.3 session reports Monitoring lost at once and never recovers. | T03, S04 | Executor: diagnose against the 2026-10-22 OpenCode capture (endpoint and stream paths of this version). |
| RC4 | Shell integration restores `ZDOTDIR` as `$HOME` instead of leaving it unset when it was unset. Functionally equal for zsh, but not "restored". | T05 | Executor: zsh integration files. |
| RC5 | Authorization asked for alerts and sounds but not badges, so macOS offers no badge setting for MuxHaven and does not show the Dock badge. | P05 | Design: request badge authorization too (`AttentionNotifier`). The user may need to turn badges on in System Settings, since MuxHaven was already authorized. |
| RC6 | An ended harness keeps showing its last running status with a live timer. | S02 note | Design: after the harness has exited, show only Exited unless the last status is an outcome. |
| RC7 | Sidebar drops target only the section header. | W03 | Design: accept drops on the whole section (the list's own drop target), then recheck by hand. |

**Notifications.** The unified log shows MuxHaven added four notification requests without error during the run (21:59, 22:33, 22:36, 22:42). Whether macOS presented them could not be confirmed: the run was operated through screen sharing, during which macOS withholds notifications by default, and the system's presentation records for that period were not available. In the 2026-10-22 local test from the same build path, the user saw the banner and its click opened a session. P02, P03, P06, M01 and M02 need a rerun in person.

**Codex trust.** Codex asks to trust a new folder before its first session there and records the answer in `~/.codex/config.toml`. Accepting it for the throwaway `~/muxhaven-acceptance/repo-b`, or running the Codex cases in a folder Codex already trusts, is the user's decision.

## Fixes after run 1

Design fixes, in the working tree after `70636a7`, not yet verified in person:

- **RC1 (spec):** UI spec §8, Phase 2 spec §4.2 and plan Task 8 now specify `$SHELL -l -i -c` with a marker line. The `HarnessLocator` change is the executor's.
- **RC5:** `AttentionNotifier` asks for badge authorization with alerts and sounds. MuxHaven is already authorized, so the badge setting may need turning on in System Settings ▸ Notifications ▸ MuxHaven.
- **RC6:** `StatusLabel.exited`: after the harness exits, a completed, failed or cancelled status stays as history behind "Exited"; anything else shows only "Exited", with no timer (`endedKeepsOnlyAnOutcome`).
- **RC7:** the sidebar's drop target is now each section's rows as a whole (the list's own drop target), besides the header and the empty-workspace hint. Synthetic drags cannot exercise it, so W03 needs a hand check.

`swift test`: 458 tests in 49 suites pass; the Linux source-copy build passes.

Executor fixes (2026-10-23): RC1 `5b147a4`, RC4 `d24887a`, RC3 startup window `843b087` (the field's first network error was not observed, so this is the likely cause, not a proven one); RC2 waits for a new Claude capture covering file-tool permission requests (`d5a088f`). See the executor's report of 2026-10-23.

Review of `5983e89` (two findings in design code, fixed 2026-10-23 in the working tree):

- **Replayed outcome after input became a new completion.** `ParsedSignal.outcome` now carries the harness's outcome identity; the tracker ignores an outcome with the identity of the last one (`replayedOutcomeChangesNothing`). Adapters still have to fill it in (executor).
- **A combined notification click could open an unrelated session.** `NotificationTarget.choose` picks, among the notification's own sessions, the one waiting longest; otherwise the first still present; otherwise Home (`combinedClickStaysWithinItsSessions`).

## Next

1. Executor fixes RC1–RC4.
2. Rerun in person: L01, L06, L07, T02, T03, T05, S01, S03, S04, Y01, Y03, P02–P06, M01, M02, W03, and S02 for the Exited display.
3. Gate decision by the user; then one week of daily use with issues logged on the page and triaged.
