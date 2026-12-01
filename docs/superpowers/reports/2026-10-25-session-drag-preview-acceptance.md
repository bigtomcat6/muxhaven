# Session drag preview acceptance — 2026-10-25

Sidebar and Home session rows now use the same compact material preview card as project drags. The shared view is named `ItemDragPreview`; it shows the session's display name and current harness icon, with bounded width, a rounded border and a light shadow. The existing String session identifier and drop destinations are unchanged. No new ordering or source-opacity behavior was introduced for sessions.

Native acceptance used an independent app with synthetic sessions. Holding a sidebar session drag showed the floating card before release; dropping it moved the session from project A to B. A Home session drag in Dark appearance showed the same card and successfully moved the session from B to C. Evidence is retained under `.superpowers/sdd/2026-10-25-session-drag-preview/screenshots/`.

Full `swift test` passed **578 tests in 69 suites**, in 117.057 seconds. Standard, macOS product and release builds passed, as did `git diff --check`. This visual-only change reuses the existing behavior and adds no new unit tests.

The release GUI was staged at `build/SessionDragPreview/MuxHaven.app` with strict signature verification and unchanged Host bytes. The previous GUI exited with **Keep tasks running and quit**. All **6 terminal IDs and 6 Host child PIDs**, the original Host, and the user's saved project order were preserved. The previously selected terminal was restored and the synthetic fixture was closed. Local process snapshots and build logs are retained with the screenshots.

This verifies the local staged build. The separate installed copy was not replaced; no commit, push, pull request or merge was performed.
