# Project drag transitions acceptance — 2026-10-25

## Scope and behavior

The user clarified that this refinement concerns top-level project sorting, including sibling items moving aside before release, following the supplied Claude references. Session pinning and session drag behavior were not redesigned.

Project drags now use a compact, rounded system-material preview card. The source project and its child rows become a dimmed placeholder. Hovering above or below another header updates a transient sidebar order; stable section identities and a short, interruptible animation move the sibling projects into their proposed positions. Home and saved preferences retain their committed order until an accepted drop. Escape or a drop outside the project list restores committed positions and full opacity. The system drag-ended event clears cancellation state even when AppKit retains the item provider.

Reduce Motion selects no positional or fade animation. No global accessibility preferences were changed; that rendered system-setting branch was not independently exercised. Native source-disappearance cancellation was not separately exercised, although model tests reject committing a disappeared source.

## Automated checks

- Observed the new preview/save/cancel regressions fail before implementing their behavior, then pass.
- Independent review found that a project discovered during an active drag could not be used as a placement target. A regression test reproduced the failure; merging newly discovered keys into the transient order fixed it. The reviewer confirmed resolution and found no remaining blockers.
- Final targeted run: **11 tests in 2 suites passed**.
- Final full run: **578 tests in 69 suites passed**, in 116.925 seconds.
- Standard Swift build, macOS product build, release GUI build, and `git diff --check` passed. Release output retains existing Text-concatenation deprecation and unused session-drop-result warnings; no warning-free claim is made.

The behavioral tests cover unsaved hover preview, Home isolation, cancellation, successful persistence, stale cleanup identities, failed-save rollback, catalogue updates, disappearance of the dragged source, and using a newly arrived project as a target. Earlier manual-order and preference migration coverage remains in place.

## Native evidence

An independent app used synthetic workspaces and a private temporary preferences directory. System screenshots established that while the mouse was still held, the sidebar already showed B/C/A and the source's floating card, while disk still held A/B/C and Home remained in committed order. Releasing saved B/C/A. Upward dragging produced the opposite provisional placement.

An initial Escape test revealed retained dimmed preview state. After wiring the native drag-ended callback, the repeated test restored B/C/A and full opacity without changing the saved order. Moving the held drag from the sidebar into the detail area and releasing also restored the original order. Light and Dark appearance were inspected, including the material preview card.

A cropped, silent eight-second system recording shows actual intermediate sibling positions. Extracted frames around 2.0–2.3 seconds show project C moving between its old and new rows, rather than jumping directly to its final row. Recording and input were run concurrently in one system task; an earlier static capture attempt was not used as animation evidence.

Evidence is retained locally under `.superpowers/sdd/2026-10-25-project-drag-transitions/`: command logs, `screenshots/held-light.png`, `held-dark.png`, `escape-restored.png`, `outside-restored.png`, `sibling-yield-live.mov`, extracted `frames/yield-*.png`, process snapshots, and final live OpenCode accessibility/screenshot evidence. An input-helper correction was required to target the main window rather than the computer-control indicator window; the outside-drop test was repeated after that correction.

## Local handoff

The release GUI was staged at `build/ProjectDragTransitions/MuxHaven.app`. Bundle signatures were strictly verified and the original Host executable bytes were preserved. The previous GUI exited using **Keep tasks running and quit**. The new GUI reattached to the same Host, the same **6 terminal IDs**, and the same **6 Host child PIDs**. The user's current saved project order was unchanged, and the previously selected OpenCode session was shown again. The independent fixture was closed.

This is local validation of the staged build. The separate installed copy was not overwritten. Work remains uncommitted; no push, pull request, merge, or published release was performed.
