# Manual project order acceptance — 2026-10-25

## Delivered behavior

Project positions no longer follow activity, attention, activation, or process state. The app remembers the initial group order, appends newly discovered groups, and persists manual positions in the existing private preferences store. Temporarily absent groups retain their positions during catalogue pagination or reconnection.

Dragging a sidebar project title onto the upper or lower half of another title moves the whole project before or after that target. A successful drop saves preferences before publishing the new order. A failed save retains the previous order and presents a localized error. Cancelling a drag does not commit an order change. Session membership and Host/PTY lifetimes are independent of project positions.

Project drags use a distinct, own-process data type. Session moves retain the native String drop destinations. Child pinning, creation order, workspace actions, disclosure, and oldest-attention navigation remain separate from manual project ordering.

## Verification

- The original activity-driven reordering regression was reproduced before implementation.
- Final `swift test`: **573 tests, 68 suites passed**, in 141.855 seconds.
- `swift build`, `swift build --product MuxHavenMac`, and `swift build -c release --product MuxHavenMac` passed. The native String drop closure has an unused-result compiler warning; builds succeed.
- An intermediate full run failed one existing lookup-child shutdown assertion involving `errno`. Its isolated recheck and the final full suite passed. Host code and that test were not changed.
- Independent read-only code review found no concrete blockers. `git diff --check` passed.

Automated coverage includes legacy preferences migration, mixed group identities and deduplication, stable positions after activation/activity/process changes, manual movement in both directions, restart and partial-catalogue restoration, new-project append, empty workspaces, failed-save rollback, typed project payloads, and provider-release feedback cleanup.

## Native UI evidence

An independent app used synthetic sessions and a private temporary preferences directory. Native mouse/keyboard interaction established upward and downward project movement, unchanged order after activating another project, saved order after quitting and reopening the fixture, and no order change after dropping a project on a non-target area. Successful and cancelled drags cleared insertion feedback in the final lifecycle implementation. Session moves among another project's child rows were also observed without changing project positions.

Title-only session drops remained unreliable in the native List during acceptance. The existing native title destination was retained; this surface is **not** claimed as passed. Session movement through project content rows is the verified surface. A separate Escape-during-drag path was not independently established.

Computer-control calls sometimes timed out or showed an intermediate drag image. System screenshots, persisted order, and subsequent UI observations were used to verify completed actions; a sent event alone was not counted as success. Temporary drag diagnostics and the unused custom String loader were removed from source.

## Local running build

The release GUI was staged at `build/ManualProjectOrder/MuxHaven.app`, with the updated type declaration and localized resources. Strict bundle signature verification passed. The original Host executable was copied without changing its bytes; its original mapped bundle was preserved.

The old GUI exited using **Keep tasks running and quit**. The new GUI reattached to the same Host and all **6 original terminal IDs and 6 original Host child PIDs** remained unchanged. An existing OpenCode TUI rendered successfully. Switching to the other project's existing OpenCode session kept the sidebar order unchanged, then the previous session was shown again. The isolated fixture was closed.

Local evidence is retained under `.superpowers/sdd/2026-10-25-project-order/`, including final command logs, before/after process snapshots, the staged bundle manifest, and `screenshots/live-opencode.png` with its accessibility snapshot. Test data and machine-specific paths are not part of the committed product sources.

This validates the local build, not a published release. The separate installed copy was not replaced. No commit, push, pull request, or merge was requested for this change.
