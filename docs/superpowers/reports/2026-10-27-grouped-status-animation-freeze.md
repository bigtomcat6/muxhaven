# Grouped status animation recovery

Date: 2026-10-27 (Australia/Sydney).
Status: **A native visibility-recovery defect is reproduced and patched in source.
The exact trigger of the user's intermittent incident remains unconfirmed.
The installed application has not been replaced.**

## Reported behavior and live limits

The user reported three OpenCode sessions: the first session's sidebar ring kept
rotating while two sessions in the same lower project group stopped together.
The user clarified that this happened during operation, without manually
collapsing a group, scrolling the sidebar, or returning from the background.
The rings subsequently recovered.

The installed app is version 0.1.4, build 26; its release receipt identifies
source revision `c2782462b71ae3a52c346c265ad8ab38c06a101d`. Consecutive live
window captures during this investigation showed changing ring orientations.
The reported stalled interval was not directly captured with native layer
telemetry. The working indicator describes reported activity; neither its motion
nor its absence proves an OpenCode process's progress or outcome.

## Reproduced defect

`StatusSymbolView` suspended its layer effect when `contentIsVisible` became
false. It listened for its own layout, window visibility, and its enclosing
scroll clip's bounds changes, but did not listen for geometry changes in its
ancestors. An ancestor can move unchanged descendants back into the visible
region without a descendant layout callback or another scroll offset change.
The two grouped views then remain paused until another event refreshes them.

A temporary native AppKit probe used the production status specification,
renderer and symbol view, the installed glyph resources, a scroll view and
three working indicators. It did not connect to a Host or terminal:

1. Scroll the two grouped indicators outside the clip while an independent
   indicator remains visible.
2. Move the grouped indicators' common ancestor back into the clip without
   changing their own bounds or the scroll position.
3. Sample the real presentation-layer transforms before any status refresh.
4. Configure the unchanged status again to test spontaneous recovery on a
   subsequent model update.

| Observation | Original implementation | Patched renderer |
| --- | --- | --- |
| Independent visible ring | Continues rotating | Continues rotating |
| Group outside clip | Both effects stop | Both effects stop |
| Group moved back into clip | Both visible, no effects, fixed rotation | Both effects resume, rotation changes |
| Subsequent unchanged status configuration | Restores both effects | Both remain active |

This reproduces the reported distribution and a recovery mechanism. It does not
establish that the user's app underwent this particular geometry transition,
especially given the absence of manual sidebar actions in the report.

## Change

The symbol view now observes frame and bounds changes along its native ancestor
chain, including the scroll clip, and reevaluates visibility on those events.
Observers are removed and rebuilt by the existing attachment lifecycle.
Continuous animation still belongs to Core Animation; no frame timer or
observable per-frame state was added. Host state, terminal lifetimes and agent
status interpretation are unchanged.

The regression test uses real AppKit geometry and real status layers. Only
WindowServer visibility is supplied by a test window subclass: the command-line
test process could not establish an actually visible window. Actual playback
was therefore checked separately with the native probe. The regression failed
before the change with two missing-animation expectations and passed afterward.

## Verification

- All 14 `StatusSymbolTests` passed after the change.
- Native before/after presentation samples verified the paired freeze and
  resumed rotation described above.
- `swift test --no-parallel`: all 710 tests passed on the isolated PR tree across the five test runs
  reported by SwiftPM (91, 21, 1, 479 and 118).
- `swift build`: passed.
- `swift build --product MuxHavenMac`: passed.
- Read-only review found no actionable issue in the renderer/test diff. It did
  not establish the user's incident trigger or measure large-list CPU cost.
- `git diff --check`: passed.

Private diagnostic sources and samples remain in the temporary
`muxhaven-sidebar-probe` directory. The probes self-terminated. No installed
application, Host registration, terminal input, session state or preference was
changed. Existing unrelated terminal/IME work was preserved.
