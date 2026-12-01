# Terminal title and secondary context acceptance

Date: 2026-10-25. Implements the user's revised layout: one primary window title with a separate secondary information row below it, and session status badges aligned to the right of that row.

The native title bar displays the terminal name and shared window actions, including the session More menu. Project/group, branch and selected OpenCode configuration appear on the left of SessionContextBar. Harness and process badges remain distinct and occupy a fixed-size trailing group. Long secondary text truncates in the middle, with complete location and configuration name/path available through help. The former duplicate terminal name, lower More menu and separate configuration row were removed. Home and Settings retain their own window titles; read-only and recovery notices remain conditional terminal content.

## Verification

- Final-layout `swift test`: PASS, 563 tests in 67 suites, 124.630 seconds. The existing real SwiftUI/AppKit attachment geometry regression is included.
- `swift build`, `swift build --product MuxHavenMac` and the release Mac product build: PASS. Existing compiler deprecation/drop-result warnings remain outside this change.
- Staged app deep strict signature verification and `git diff --check`: PASS.
- Isolated injected-Host preview: Light and Dark inspected at 820 points wide with a long terminal name, project name and configuration name. The primary title, metadata and right-aligned badges fit without losing the toolbar actions. The fixture uses no production Host or preferences; its records are synthetic, and all fixture processes are stopped.
- The preview build initially included stale orphan object files and failed to link. Using SwiftPM's actual object manifest corrected the preview assembly; no product-source workaround was introduced.
- Actual app: a default-config OpenCode terminal and a custom-config OpenCode terminal in another repository were reattached. The secondary row displayed their project/configuration and the repository branch; idle and running badges aligned on the right. Both TUIs filled the available viewport apart from normal cell/padding gutters, without resizing the window during acceptance.
- The actual top More menu exposed Pin, Rename, New session with configuration, Move and End session. The menu was dismissed without mutating the terminal.

## Local handoff

The signed GUI runs from `build/TerminalContext/MuxHaven.app` (GUI PID 57587). The previous GUI exited through Keep tasks running and quit. Host PID 70734, all six active terminal IDs and all six direct PTY child PIDs remained unchanged. Host/hook executables are byte-identical to the original supplying app; its namespace/protocol and all supplying/previous app bundles were preserved.

Evidence: `.superpowers/sdd/2026-10-25-terminal-titlebar/`. Final-layout logs use the `context-` prefix; screenshots include `context-light.png`, `context-dark.png`, `actual-default.png` and `actual-custom.png`. Earlier toolbar-only experiments are not the final implementation. Extended active-conversation resize stress was not separately exercised. Changes remain uncommitted on `feat/inline-settings-page`; no push or Home Applications installation was performed.
