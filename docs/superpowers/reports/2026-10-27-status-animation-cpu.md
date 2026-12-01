# Status animation CPU optimization

Date: 2026-10-27. Scope: the existing Mac status indicator, following approval
to retain animation while isolating its rendering from SwiftUI layout.

## Implementation

`StatusIndicator` keeps its elapsed text, help and accessibility labels. A small
`NSViewRepresentable` now hosts the glyph. Its renderer caches raster content at
the window's backing scale and gives Core Animation the presentation effects:

- Working cycles through twelve cached segmented-highlight images over 1.2 s.
- Retrying rotates the cached arrow; Waiting breathes opacity and scale.
- Completed and Failed bounce once on an observed transition, never on initial
  display or when returning from a hidden/reduced-motion transition.
- Catalogue and elapsed-time updates do not restart a continuous effect.

Animation does not mutate SwiftUI state every frame. Native view/window and
scroll notifications control eligibility, including toolbar hosting views:
detached, hidden, scrolled-out, minimized and system-reported occluded views stop.
Stale status and Reduce Motion also stop effects. Glyphs pass mouse events to
their surrounding button, and the SwiftUI wrapper owns the accessible label.

An independent code review found two issues, both addressed: a nonempty
`visibleRect` may lie entirely outside the icon's bounds, so eligibility uses
their intersection; equal-spaced discrete frames now use default timing rather
than invalid explicit key-time boundaries.

## Fixed-content performance comparison

Two temporary optimized executables compiled the actual old/new status view and
the same status specification, linked to the same Core library. Only localized
label formatting was stubbed. The probe used a fixed 720 × 450 content area, a
sidebar and one toolbar indicator, with no terminal, Host connection, network
activity or catalogue updates. Ten indicators means nine visible sidebar rows
and one toolbar indicator, all Working.

Each condition ran in its own foreground process, sequentially. After a 3 s
settling period, `top` collected nine interval readings; the initial reading was
discarded, leaving eight samples per condition. This is one short comparison on
a busy development machine, not a statistical benchmark or an estimate of total
application CPU under a real TUI workload.

| Condition | Old CPU median | New CPU median | New observed range |
| --- | ---: | ---: | ---: |
| One animated toolbar indicator | 28.65% | 0.0% | 0.0–1.7% |
| Ten animated indicators | 56.35% | 2.95% | 0.2–5.5% |
| Ten static indicators | 3.8% | 0.0% | 0.0–0.5% |

Zero is the value reported at the tool's sampling precision, not zero rendering
cost. The static condition explicitly disabled effects through the same custom
visibility environment in both probes; it did not alter system accessibility
preferences. The original implementation's static result also illustrates the
noise/extra view work present in this short measurement.

The new probe inspected its own real presentation layers across twelve samples:
one/ten animated indicators had one/ten active animations and changing image
contents, respectively. The static case had ten native glyph views and zero
active/changing glyphs. Lower CPU was therefore not achieved by silently
stopping animation. GPU usage, WindowServer attribution and total energy were
not measured; these results establish lower CPU in the component's process.

## Lifecycle and visual verification

A separate mixed-status window visually displayed Working, Retrying, Waiting
and Completed glyphs, including the toolbar. Native telemetry reported eight
continuous effects and four changing Working glyphs among ten views.

- Minimizing through the native UI reported `miniaturized=true`, the symbol
  window not visible and zero active effects. Raising the same window restored
  all eight effects.
- An isolated native scenario, without a window-capture session, created an
  opaque covering window and then removed it. Its telemetry recorded
  `8/visible → 0/occluded → 8/visible`. A captured-window attempt continued to
  report visible, so that attempt is not used as evidence of occlusion behavior.
- A native scroll regression reproduces `visibleRect` remaining nonempty outside
  the glyph bounds and verifies eligibility disappears/reappears when scrolling
  the icon out of/back into view.

These checks do not claim exact pixel/waveform parity with SF Symbol effects.
The state vocabulary and kinds of animation are retained.

## Automated checks

Ten status-symbol tests cover cached Retina frames, animation continuity across
catalogue/time updates, visibility and Reduce Motion, stale Waiting, effect
replacement, breathing duration, one-shot bounce, hidden-transition behavior,
detached/mouse-transparent views and native scroll clipping. The initial renderer
skeleton failed six tests with ten assertion issues; implementation made them
pass. The scroll regression failed before the intersection fix and passed after.

- `swift test --no-parallel`: passed, 647 tests across the four test targets
  (Mac 75, Host 441, Ingress 18, Core 113). The separately executed memory-budget
  child also passed; it is not counted a second time in this total.
- `swift build`: passed.
- `swift build --product MuxHavenMac`: passed on macOS.
- `git diff --check`: passed before commit.

The initial unmodified, parallel baseline reported 23 issues in these existing
Host tests:

- `cancellingSharedFlightFailsClosedWithoutNegativeCache`
- `queuedOldGenerationCannotRebindAfterOpenCodeRestart`
- `releasingRouterCancelsItsOwnedMonitor`
- `monitorLossAndOldGenerationCannotCompleteNewHarness`
- `defaultModelLifecyclePublishesCompletedInsteadOfIdleOrWorking`
- `startupRefusalThenHeldSubscriptionRoutesRealMonitorEvents(port:)`
- `establishedEOFThenRealReconnectedHeadersCannotClearRouterLoss`
- `readEOFDoesNotPreventSafeTERMOrOwnerRelease(releaseOwner:)`

All 47 tests in the implicated suites passed on a serial baseline recheck before
the animation implementation, and the complete final serial suite passed. This
does not claim the pre-existing parallel timing sensitivity was repaired.

## Boundaries

The installed application, Host registration and real sessions were not changed.
The three pre-existing investigation reports in the main checkout were left
intact. The private probes contain no terminal transcript or credentials and
self-terminate; their sources, interval readings and JSON telemetry remain in
the temporary `muxhaven-status-benchmark` directory.

The previously observed 12–17% residual session-page cost has not been optimized
or remeasured by this change. Installed-app acceptance under the user's actual
terminal workload remains separate from these component measurements.
