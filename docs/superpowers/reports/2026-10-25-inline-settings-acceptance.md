# Main-window settings acceptance

Date: 2026-10-25. Bounded navigation change requested by the user: Settings belongs in the main window instead of an independent window.

Settings is now an AppModel route rendered in ContentView's detail column. The fixed sidebar footer uses native list selection, and the application menu / Command-comma opens that same route, bringing the main window back if it was closed. The independent Settings scene was removed. The grouped settings form fills the available detail area instead of imposing its old 560-point window width. Command-W returns from Settings to Home, consistent with terminal pages.

## Verification

- `swift test`: PASS, 563 tests in 67 suites, 123.811 seconds. The existing attachment geometry regression is included.
- `swift build`, `swift build --product MuxHavenMac`, and the release Mac product build: PASS. Existing deprecation and unused drop-result warnings remain; this change does not address them.
- The staged app passed deep strict code-signature verification. `git diff --check`: PASS.
- Actual macOS 26 UI: clicking the fixed Settings row selects it and renders the settings form in window ID `main`; Command-W returns Home and Command-comma returns Settings. After closing the main window with Command-W from Home, Command-comma reopens the same main-window Settings page.
- Both existing OpenCode configuration references and the Shell integration control are visible. Add configuration opens its editor sheet; Browse opens a responsive native file panel. Both were canceled without editing preferences or configuration files.
- Returning from Settings to the original live OpenCode session reattached its TUI at the unchanged window size and filled the terminal area apart from normal cell/padding gutters. Settings is the page left visible after acceptance.
- Only Light appearance was inspected in this bounded run. Dark appearance and extended active-conversation stress were not separately exercised.

## Local handoff

The updated GUI runs from `build/InlineSettings/MuxHaven.app`. The previous GUI exited through Keep tasks running and quit. Host PID 70734, all five active terminal IDs and all five direct PTY child PIDs remained unchanged. The new app carries byte-identical Host/hook executables from the original supplying bundle and keeps the same namespace/protocol. The supplying app and previous GUI bundles were retained.

Evidence: `.superpowers/sdd/2026-10-25-inline-settings/` contains build/test logs, before/after process records and screenshots. `screenshots/settings-final.png` shows the main-window Settings page. The changes are uncommitted on `feat/inline-settings-page`; no push or Home Applications installation was performed.

## Settings footer spacing follow-up

The user reported that the selected Settings row touched the divider. Added 8 points of space above the footer list, preserving its native row width, title alignment, hit area and bottom spacing. The divider moves up while the Settings row retains its position.

The actual updated app was inspected on macOS 26: the selected row has a visible gap below the divider and still opens Settings in the main window. `swift test` passed 563 tests in 67 suites (122.097 seconds); standard, Mac product and release Mac product builds, strict signatures and `git diff --check` passed. The new GUI runs from `build/SettingsFooterSpacing/MuxHaven.app`; Host PID 70734, all five active terminal IDs and all five direct PTY child PIDs remained unchanged. No preferences or configuration files were edited.

Follow-up evidence: `.superpowers/sdd/2026-10-25-settings-footer-spacing/`, including `screenshots/before.png`, `screenshots/after.png` and process comparisons. The changes remain uncommitted.
