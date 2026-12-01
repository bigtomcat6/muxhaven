# Terminal viewport handoff acceptance

Date: 2026-10-25. Addresses the reported OpenCode underfill after switching back to a live session, and increases the sidebar status-dot gap to approximately half a Chinese character (7 points).

## Investigation and change

The old app reproduced a large bottom gutter after returning from Home, despite an unchanged 887-by-572 window. A one-pixel height change did not fix it and left the PTY at 32 rows; crossing a row boundary did restore the TUI. This distinguishes the symptom from a generic repaint-only problem.

A real SwiftUI/AppKit ContentView regression isolated an unnecessary viewport transition during attachment. Before the fix, acquiring control published 62-by-28 while the read-only banner was present, then 62-by-31 after it disappeared. The AppKit container did eventually grow correctly: the bad behavior was publishing an intermediate viewport to the TUI. An upstream report describes similar cached-size behavior on attach/shrink, but it was treated as a lead rather than proof of this local cause: [OpenCode issue 42225](https://github.com/anomalyco/opencode/issues/42225).

The coordinator now coalesces pending grid changes until the next main-queue layout pass, lays out the hosting content, and publishes the final visible grid. Keyboard input flushes any pending grid before the input event so its ordering remains correct. Dismantling a view disables further controlling updates. No forced PTY size oscillation, injected redraw keystroke, fixed delay or periodic timer was added. The regression permits a redundant same-size refresh after repeated control-grant messages, but rejects every transient smaller grid.

## Verification

- Red/green evidence is retained in `layout-before.log` (28 then 31 rows) and `layout-after.log` (final layout only). The initial exact-once assertion was too strict for a repeated identical control confirmation; it was refined to check the actual contract: every published grid must match the final layout. The first full run captured that assertion failure and remains in `swift-tests.log`.
- One subsequent full run exited unexpectedly with signal 13 (SIGPIPE), with no completed test summary. Its cause was not established and no global signal suppression was added. That run is retained in `swift-tests-final.log`.
- An unchanged full retry passed: **563 tests in 67 suites, 132.403 seconds** (`swift-tests-retry.log`). `swift build`, the macOS product build, release assembly, strict signatures and `git diff --check` also passed.
- The old drawing state was cleared with the already-verified resize workaround before handing over the GUI. After the fixed app started, the window stayed at 887-by-572: no resizing was used during acceptance. Six visibly inspected OpenCode entries covered initial attachment, repeated Home returns, a custom configuration, another project/custom configuration, and a return to the original terminal. All inspected TUIs reached the bottom, apart from the normal small cell/padding gutter. A timed-out automation batch is excluded from that count.
- The new 7-point status-dot spacing was inspected in the real app, with the existing title alignment retained.

## Non-disruptive local handoff

The signed app is running from `build/TerminalViewport/MuxHaven.app`. The old GUI quit through Keep tasks running and quit. Host PID 70734, all five previous live terminal IDs, and all five prior direct PTY child PIDs survived. Host/hook binaries are byte-identical to the original supplying bundle; its namespace/protocol and the supplying bundle remain unchanged.

Evidence is under `.superpowers/sdd/2026-10-25-terminal-viewport/`, including the before/after screenshots, frame record and handoff JSON. `screenshots/after.png` shows the actual fixed app. This is local macOS 26 evidence; macOS 14 rendering and long-running active-conversation resize stress were not exercised. No commit, push or Home Applications installation was performed.
