# Project sidebar alignment acceptance

Date: 2026-10-25. Bounded presentation refinement based on the supplied Codex sidebar image.

Project icons and terminal status dots now occupy a shared 16-point column with an 8-point gap before the title. Project titles and terminal titles begin at the same horizontal position, approximately 32 points from the window's sidebar edge in the rendered macOS 26 interface. The Projects caption begins near 8 points. Project titles use the normal row typography rather than the smaller native section-heading style. The native selection background has narrower outer margins and retains its rounded corners.

The project list remains a native sidebar List. Each section starts with a plain project button that toggles the existing collapsedGroups state, allowing project and child rows to use the same content insets without the outline view adding another indentation level. Existing session tags, context menus, status dots, pin indicators and row/header drop handlers remain. Home, New session and Settings retain their fixed regions.

## Verification

- `swift test`: PASS, 562 tests in 66 suites, 118.578 seconds.
- `swift build` and `swift build --product MuxHavenMac`: PASS.
- Release assembly, deep strict code-signature verification and `git diff --check`: PASS.
- The isolated native fixture rendered 12 workspaces and 36 ended synthetic records. Screenshot-based mouse operations verified selection, collapse, expansion, and scrolling to the bottom while Home/New session and Settings stayed fixed. Light and Dark appearances were inspected. No real terminals or production preferences were created by the fixture; its process is stopped.
- The actual updated app rendered real project titles and child titles on the same left alignment. Selecting the previous OpenCode terminal reattached its existing TUI and showed its idle/running presentation. Drag/drop code paths were preserved but were not exercised in this bounded visual check. macOS 14 rendering was not exercised.

## Local handoff

The signed UI is running from `build/SidebarAlignment/MuxHaven.app` (GUI PID 71660). The previous GUI quit through Keep tasks running and quit. Host PID 70734 remained unchanged; all five pre-existing live terminal IDs and all five direct PTY child PIDs survived and reattached. The new bundle contains byte-identical Host/hook executables from the original supplying bundle, with the same namespace/protocol. The original Host bundle and the previous GUI bundle were not overwritten.

Evidence: `.superpowers/sdd/2026-10-25-sidebar-alignment/` contains the build/test logs, preview sources, screenshots and before/after handoff records. Actual updated UI screenshot: `screenshots/current-app-w100436.png`. No commit, push or Home Applications installation was performed.
