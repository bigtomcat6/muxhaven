# UI Icon and Status Refinement — Acceptance

- **Date:** 2026-10-26 (Australia/Sydney).
- **Branch:** `feat/ui-icon-status-refinement`, from `main` at `78429d8`.
- **Spec:** [UI icon and status refinement](../specs/2026-10-26-ui-icon-status-refinement-design.md).
- **Plan:** [implementation plan](../plans/2026-10-26-ui-icon-status-refinement.md). Tasks 1–12 are implemented. Task 13 (official harness marks) has not started; it is gated by spec §13.2, so the fallback symbols ship.

## Automated checks

| Command | Result |
| --- | --- |
| `swift test` | MuxHavenMacTests: 63 tests in 12 suites passed. Other app and core targets: 18 + 1 + 113 tests passed. MuxHavenHostTests: 441 tests, 20 issues in 7 tests (see below). |
| `swift build` | Succeeded. |
| `swift build --product MuxHavenMac` | Succeeded. |
| `git diff --check 78429d8 HEAD` | Clean. |

**Host test failures are pre-existing.**
- **What failed:** seven `MuxHavenHostTests` cases, timing-bound and real-process tests in `TerminalStatusRouterTests`, `TerminalStatusHandoffTests` and the PTY tests.
- **Baseline:** the same suite also fails on untouched `main` at `78429d8`, run in a separate worktree on this machine: 441 tests, 34 issues across 16 tests.
- **Comparison:** every test that failed on this branch is in the baseline's failing set.
- **Scope:** this branch does not modify `MuxHavenHost`, `MuxHavenCore`, `MuxHavenIngress` or either helper app.

**New tests:**
- `StatusIndicatorSpecTests` (12): mapping, precedence, stale handling, motion predicate, entry bounce, elapsed minutes, symbol existence, fallback marks, group summary.
- `LocalizationTests` (3): every literal key has a zh-Hans entry; 终端 only for "terminal" keys; spec §11 values.
- `WindowSubtitleTests` (5): Home summary omission, running count, session location, ended label, Settings.
- `SessionControlTests` (3): read-only appears only after 300 ms and clears immediately.

**Changed test:** `TerminalAttachmentLayoutTests` asserted that taking control enlarges the terminal, because the read-only banner disappeared. That banner is removed (spec §6.3), so the test now asserts that the terminal size is unchanged. Its no-transient-size and grid assertions are kept.

**Symbol availability:** on this macOS 26 system every indicator symbol exists, including `progress.indicator`. The §13.3 fallback was not needed.

## Visual review

The user declined desktop control of a separate demo bundle. Real views were instead rendered offscreen with `NSHostingView` from a temporary test, which was not committed, in light and dark appearance.

**Surfaces rendered:**
- Home with every indicator kind, a pinned preview, a waiting second line and a 60-character CJK name;
- sidebar;
- status popover;
- notice bars;
- launch sheet;
- recovery form, OpenCode and shell;
- configuration editor;
- Settings.

**Fixes made from the renders:**
- On macOS 26 light appearance, window and control backgrounds are both white, so stroke-less Home cards were invisible. Cards now use a `.quinary` fill.
- Status popover rows now use `.formStyle(.columns)` and read symbol · status · elapsed.
- The empty Conversation ID field gained a `ses_…` prompt.
- The recovery form no longer shows "OpenCode default" twice.

**Limits of offscreen rendering:**
- Window chrome and Liquid Glass toolbar materials do not render offscreen, so the toolbar was not reviewed visually.
- The test process resolves English strings, so zh-Hans layout was not rendered. LocalizationTests cover the keys and values.

## Not verified

These items need an interactive session on macOS 26:

- **Accessibility settings:** Increase Contrast, Reduce Motion and VoiceOver labels on a live window.
- **Animation and CPU:**
  - symbol effects stop when the window is miniaturized or fully covered;
  - Activity Monitor CPU with about ten working sessions;
  - no bounce storm on launch. The bounce rule is pinned by `entryBounceOnlyOnObservedTransition`.
- **Take control:** no flash on a normal attach, and the button appearing when another window takes control. The 300 ms rule is pinned by `SessionControlTests`.
- **Interaction:**
  - Home hover reveal and keyboard reach of + and ···;
  - popover opening from the toolbar;
  - Restore… opening the recovery sheet;
  - adding a configuration from the launch menu.
- **Settings routing:** the sidebar row, the app menu and Command-comma open Settings in the main window, and Command-W returns Home. This routing code is unchanged on this branch, and the app still declares no `Settings` scene.
- **Real harnesses:** real providers (OpenCode, Claude Code, Codex) were not exercised.

## Final review

A fresh-context reviewer read the whole branch (`78429d8..1e99f16`). It found no critical issues and two important ones. Fixed in `fix(ui): keep toolbar status per session, hide answered waits, read pinned rows`:

- **Stale Waiting rows:** a Home row whose wait the user already answered no longer shows the orange attention line. Covered by `onlyFreshWaitingShowsTheAttentionLine`.
- **Pinned state for VoiceOver:** sidebar rows read "Pinned" again, and the Home pin glyph is labelled "Pinned" instead of the action "Pin". Covered by `sidebarRowAccessibilityNamesPinnedState`.
- **Toolbar status button:** the button is recreated per session (`.id(session.id)`). Switching from one session to another no longer bounces the indicator or carries an open popover across.
  - View identity cannot be observed from unit tests, so this needs the manual check below.
  - **Manual check:** open a Working session, then a Completed one. The toolbar icon must not bounce.

After the fixes, MuxHavenMacTests ran 65 tests in 12 suites and all passed. Both builds succeeded.

The ten minor findings are deferred and listed in the PR description.

## Official mark follow-up — 2026-10-27

Task 13 was subsequently implemented after the user requested the unfinished marks. See the [harness mark acceptance report](2026-10-27-harness-marks-acceptance.md). The original results above remain historical; this follow-up does not establish a new signed release or installation.
