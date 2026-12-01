# Sidebar ordering integration verification — 2026-10-26

The accepted project-order and session-drag changes were integrated onto main at `608317f59d0970e83cac00919e685e1ea5ed49e1`. Projects keep stable manual positions; project and session drags use floating cards, dimmed placeholders and sibling-yielding previews. Session drops retain the exact insertion position across GUI reopen and retained-record recovery. Cancelling a drag restores the committed arrangement, and ordinary session clicks remain functional.

The integration contains the 16 tracked changes and 13 new source/test/acceptance files from this work, plus this report. Existing Host discovery, explicit Host update, Codex notification, release, and OpenCode scrolling fixes on main are preserved. No Host source or release workflow is changed by this PR. The only three-way conflicts were independent additions to the English and Simplified Chinese string tables; every existing main entry was retained alongside the five new ordering entries in each language.

## Verification

- `swift test`: **612 tests in 73 suites passed**, 113.283 seconds.
- `swift build`: passed.
- `swift build --product MuxHavenMac`: passed.
- `plutil -lint` for both string tables and the app Info.plist: passed.
- `git diff --check`: passed.
- Read-only independent integration review: no blocking findings.

The prior native UI acceptance is documented in the four 2026-10-25 ordering and drag reports, culminating in `2026-10-25-session-reordering-acceptance.md`. Those are historical checkpoints: earlier String-drop routes and earlier test totals describe their respective stages. The session-reordering report describes the final drag implementation. This integration reran the complete automated suite against current main; it did not repeat the native drag session, install an application, refresh the background Host, or publish a release.

Command logs and the scoped patch manifest are retained locally under `.superpowers/sdd/2026-10-26-sidebar-order-pr/` in the original checkout. The original checkout, including unrelated uncommitted files, was preserved byte-for-byte while the PR was prepared in an isolated worktree.
