# Sidebar spacing refinement acceptance

Date: 2026-10-25. Follow-up to the project/title alignment change, addressing the user's feedback about margins and status-dot proximity.

Removed the negative project-list padding and negative row insets. Home, New session and project rows now use the same native row insets and a shared 16-point icon column with an 8-point title gap. Settings uses the same icon/title composition and matching horizontal content placement, with 12-point vertical padding. The Projects caption aligns with the icon column. Native selected-row margins and rounded corners remain intact.

Terminal rows preserve the project-title alignment while placing the 8-point status dot at the trailing edge of a 20-point leading slot, followed by a 4-point gap. This brings the dot closer to its title without shifting the title column. Decorative navigation icons are excluded from accessibility labels.

## Verification

- `swift test`: PASS, 562 tests in 66 suites, 117.984 seconds. `swift build` and `swift build --product MuxHavenMac`: PASS.
- Release assembly, deep strict signatures and `git diff --check`: PASS.
- Native isolated fixture: Light/Dark alignment and margins inspected; session selection and rounded background verified; blank-space clicks across New session and Settings opened the expected native presentations; scrolling to the bottom retained the fixed navigation/footer regions. The final accessibility adjustment was verified in the rebuilt Dark fixture and actual app: Home is announced by its title. The fixture is stopped.
- Actual app: Home, project and terminal titles, and Settings share the same title column. The original OpenCode TUI was reattached and showed idle/running status. The main app is running from `build/SidebarSpacing/MuxHaven.app`.
- GUI handoff used Keep tasks running and quit. Host PID 70734, all five previous live terminal IDs, and all five direct PTY child PIDs remained intact. The old bundles were not overwritten; the new bundle retains byte-identical Host/hook binaries and the same namespace/protocol.

Evidence: `.superpowers/sdd/2026-10-25-sidebar-spacing/` contains build/test logs, isolated fixture sources, screenshots and handoff records. `screenshots/current-app.png` shows the actual updated app. This is local macOS 26 verification; macOS 14 rendering was not exercised. No commit, push or Home Applications installation was performed.
