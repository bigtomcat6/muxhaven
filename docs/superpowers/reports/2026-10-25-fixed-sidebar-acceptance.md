# Fixed sidebar regions acceptance

Date: 2026-10-25. Bounded presentation change requested by the user. No terminal lifecycle or storage contracts changed.

The sidebar now has a fixed native Home/New session list, a separately scrolling native project/session list, and a fixed SettingsLink footer. Thin native dividers separate the regions. The existing section expansion, row selection, drag/drop, status dots, pin and context menu composition remain in the project list. Projects and Settings labels are localized in English and Simplified Chinese. Both actions expose full-row hit regions. Settings opens the existing native Settings scene and preserves Command-comma.

## Verification

- Final source: swift test PASS, 562 tests in 66 suites (109.989s); swift build and macOS product build PASS. Release assembly and strict signatures PASS. Localization plist checks and git diff --check PASS.
- An isolated native UI fixture rendered the actual ContentView/SidebarView/SettingsView with 12 workspaces and 36 ended synthetic records, with no real terminal processes or production preference writes.
- System screenshots and keyboard/mouse input confirmed top and bottom remain fixed when the project list scrolls to its end; the detail view does not scroll with it. Light/Dark app appearances passed. Session selection, returning Home, New session presentation, and Settings presentation passed. Full-width blank-space clicks activate New session and Settings.
- Current app: the Settings footer opens the real saved configuration list. No preference or configuration reference was edited.

## Non-disruptive local handoff

Five real terminals were live, owned by Host PID 70734. The old app bundle remains untouched because the Host still supplies code from that path. A signed UI bundle was staged at build/SidebarUpdate/MuxHaven.app with the identical Host/hook binaries and unchanged namespace/protocol. The old GUI quit through Keep tasks running and quit; the new GUI connected to the existing healthy socket without service registration or Host replacement. All five prior terminal IDs remained live and all prior direct PTY processes remained alive. The Host PID remained 70734.

The updated GUI is running from build/SidebarUpdate/MuxHaven.app. Open this bundle for the new sidebar; the original build/MuxHaven.app remains the supplying Host bundle until a later idle update. No app was installed into Home Applications, no task was ended, and no commit or push was made.

Evidence: .superpowers/sdd/2026-10-25-fixed-sidebar/{swift-tests.log,swift-build.log,mac-build.log,release-package.log,gui-handoff-result.json,screenshots/}. The fixture source and build helper are retained there; the fixture process is stopped.
