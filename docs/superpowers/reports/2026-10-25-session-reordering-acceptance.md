# Session reordering and yielding animation acceptance

Date: 2026-10-25

## Result and scope

Session rows now preview their exact insertion position while siblings yield in the sidebar and Home. Accepted drops persist manual positions; cancellation restores the committed arrangement. Cross-project drops retain the chosen insertion slot and update membership through the existing Host metadata API. Ordinary sidebar clicks still open the corresponding terminal.

The prior floating-card change only customized the drag preview. Its drop route changed project membership, while session grouping continued to sort by creation time. It therefore could not retain a same-project swap.

The implementation adds a transient session drag model and process-local session drag type. Saved positions use retained record identities, with terminal identities as the fallback for sessions without records. The Host still receives terminal lifetime IDs for metadata operations. No PTY creation, termination, launch configuration, or recovery protocol changed.

Manual order takes precedence over the initial pinned/creation fallback. Live and ended partitions remain separate. Hover does not save membership or positions. A final invalid target is rejected instead of committing an earlier hover. An accepted asynchronous drop locks its state and is drained before GUI quit. An initial preference-save failure leaves membership untouched; a Host metadata failure restores the prior saved order and reports an error.

## Automated verification

- Initial session-order tests failed against the missing behavior, then passed after implementation.
- A mixed live/ended regression exposed a non-transitive pinned fallback comparator; it failed before the comparator fix and passed afterward.
- Tests cover provisional placement, cancellation, persistence after catalogue updates and GUI restart, stable placement after terminal recovery, exact cross-project insertion, unchanged project order, missing/invalid targets, stale cleanup, preference failure, Host failure, duplicate drop acceptance, and quit waiting for an accepted asynchronous drop.
- Preference tests cover migration from older files and duplicate position identities without discarding other settings.
- Final `swift test`: **588 tests in 70 suites passed**, 133.638 seconds. Log: `.superpowers/sdd/2026-10-25-session-reordering/swift-tests-click-final.log`.
- Final `swift build`, `swift build --product MuxHavenMac`, release GUI build, and `git diff --check` passed. Build logs are in the same scratch directory.
- One earlier full run rejected a test's byte-for-byte comparison after a legitimate JSON re-encode. The assertion now compares decoded preferences; exact-byte assertions remain for operations that must not write at all.
- Independent code review found no remaining blocking issues after the comparator and invalid-final-target fixes.

## Native UI verification

An independent app used six synthetic sessions across three projects and its own temporary preferences. It never attached to production PTYs.

| Check | Observed result |
| --- | --- |
| Sidebar same-project downward movement | `A1, A2, A3` became `A2, A3, A1`; a later drop saved `A3, A1, A2`. |
| Provisional placement | Held-state snapshots showed new visible positions while committed/saved positions stayed unchanged. |
| Yielding motion | The silent `sidebar-yield-live.mov` recording and extracted frames showed a sibling at intermediate vertical positions before settling. |
| Cross-project hover and Escape | The source row moved to the other parent in preview, then returned to its committed parent/slot; transient state cleared. |
| Outside drop | Committed positions and saved order stayed unchanged; transient state cleared. |
| Close and reopen | Both sidebar and Home restored the manually saved `A3, A1, A2` order. |
| Home in dark appearance | Floating card, yielding rows, same-project save, and cross-project insertion worked. |
| Existing project drag | Moving project B before project A still saved the project order. |
| Ordinary click with dragging enabled | Clicking B1 opened B1. Dragging B2 before B1 saved `B2, B1` while B1 stayed selected. |

Evidence includes `same-group-held.json`, `same-group-dropped.json`, `cross-hover.json`, `cross-cancel.json`, `outside-cancel.json`, `home-held.json`, `home-drop.json`, `home-cross-drop.json`, `project-drag-regression.json`, and screenshots under the scratch directory above.

The first fixture launch ran its executable directly, so its newly exported drag type had not been registered with LaunchServices. A normal bundle launch registered the type and restored native drop callbacks. An experimental coordinate bridge was removed; the final implementation uses native row-local drop targets. The production GUI was opened through the normal application launch path.

Reduce Motion is honored in code by disabling positional animation; changing the system's Reduce Motion setting was not independently exercised. Native drag acceptance used the local macOS environment and does not establish support on other platforms.

## Existing-terminal handoff

The final signed local GUI is `build/SessionOrderFinal/MuxHaven.app`. Its Mach-O UUID matched the release build; strict deep signature verification passed. The copied Host/helper executable hashes remained unchanged.

Both GUI transitions selected **Keep tasks running and quit**. Before/after snapshots verified the same background Host PID, all six active terminal identities, all six original direct PTY child PIDs, and unchanged production project/session order. Exactly one final GUI remained, and the independent fixture was closed. The final production sidebar click opened the previously selected terminal successfully.

Before/after evidence is stored in `before-handoff.json`, `after-handoff.json`, `staged-gui.json`, and `screenshots/live-terminal-final.*` in the scratch directory. The installed Applications copy and the original mapped Host bundle were not replaced. No commit, push, PR, merge, or release was performed for this request.
