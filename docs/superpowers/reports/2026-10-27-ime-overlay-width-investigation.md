# IME marked-text overlay width investigation

Date: 2026-10-27. Status: **local rendering fix implemented; clean full serial verification and builds
passed; live input-method acceptance pending**.

## Reported symptom

The supplied screenshot shows an OpenCode prompt with uncommitted Pinyin
`sa'd`. A gray rectangle begins at that text and extends to the terminal's
right edge. A separate input-method candidate window is visible below it.

This report concerns that rectangle. It does not establish a cause or fix for
the intermittent failure to compose Chinese described in the earlier Sogou
investigation. Here, the screenshot already shows composition and candidates.

## Owning source

MuxHaven constructs a SwiftTerm `TerminalView` subclass in
`Apps/MuxHavenMac/Terminal/TerminalAttachmentView.swift`. That subclass does not
override marked-text rendering. The dependency checkout is clean and matches
the revision pinned in `Package.swift` and `Package.resolved`:
`37cc25eeb8f3a06a86b2f13179d3c570d61cf478`.

In that revision's `Sources/SwiftTerm/Mac/MacTerminalView.swift`:

- `setMarkedText` calls `updateMarkedTextOverlay` (around lines 2640–2659).
- The overlay spans the terminal content width and uses a first-line exclusion
  path for the space before the terminal cursor (around lines 2722–2740).
- `DictationOverlayTextView.drawPerFragmentBackground` enumerates line fragments
  and fills the callback's first rectangle, `fragmentRect`, discarding its
  second rectangle, the actual used text rectangle (around lines 4940–4948).

A layout line fragment includes the unused width available for text. Filling
that rectangle therefore paints the rest of the row even for a short preedit.
The exclusion path explains why the bar begins at the composition position
rather than at the terminal's left edge.

The overlay uses `effectiveNativeBackgroundColor`, the terminal's effective
default background. It does not sample the background cells underneath the
OpenCode prompt. A difference between those backgrounds can make the excess
fill conspicuous. The screenshot alone does not establish the exact default
color or attributed input-method styling at capture time.

At initial inspection, the installed app's receipt identified version 0.1.4, build 26,
commit `c2782462b71ae3a52c346c265ad8ab38c06a101d`, matching the inspected main
checkout. This does not prove which process/build produced the supplied
screenshot.

## Independent reproduction

An Objective-C AppKit command-line probe copied the pinned overlay's drawing
strategy and equivalent text-container setup. It used synthetic `sa'd`, a
14-point monospaced font, 20-point line height, a 992-point container and a
300-point first-line exclusion path. No real session or input-method state was
used or changed.

The compiled probe ran successfully and printed:

```text
fragment origin=(300.00,0.00), width=692.00; used origin=(300.00,0.00), width=34.62
background extends 657.38 points beyond text; ratio=19.99
```

The offscreen bitmap was inspected and shows a long gray bar extending from
the text position to the right edge. This verifies the geometry defect in
the equivalent AppKit drawing; it is not a live Sogou or Apple Pinyin test.

An earlier attempt to link a Swift probe against the existing SwiftTerm module
failed during compilation with duplicate `_DarwinFoundation1` module-cache
paths and a compiler crash. That Swift probe did not run. The successful
Objective-C probe avoids importing that compiled Swift module.

## Repair direction and remaining verification

Limit background painting to each line's actual occupied text rectangle,
with only deliberate padding, while preserving cursor exclusion, CJK text,
wrapping and the input method's composition attributes. Check whether the
overlay's background policy also needs to follow the underlying terminal
cells. Changing the frame alone would not address the per-fragment fill.

A product fix needs a rendering regression for short preedit near the middle
and right edge, wrapped and CJK composition, cancellation/commit cleanup, and
real-keyboard acceptance with both Sogou and Apple Pinyin. Synthetic layout
evidence does not validate input-method activation or session-switch behavior.

The initial investigation changed no product source, dependency pin, installed
bundle, Host or terminal lifetime. It performed no application restart or
prompt submission, and did not run repository Swift test/build checks.

## Local repair

The user subsequently authorized the fix. Implementation uses branch
`hao/cwt/fix-ime-overlay-background`, based on
`04df2750705f25f919c7c957e75f24fc96965767`.

`FocusTrackingTerminalView.setMarkedText` continues forwarding all composition
arguments to SwiftTerm. It attaches a retained `NSLayoutManagerDelegate` to
the pinned dependency's direct `NSTextView` preedit child. The delegate narrows
the cached line fragment's right edge to the used text's right edge after
line breaking. Fragment origin, height, used rect and baseline are unchanged.
The existing overlay draws the resulting smaller background itself.

This is a Mac client adaptation through public AppKit APIs. It preserves the
dependency pin and avoids maintaining a terminal-engine fork or duplicating
SwiftTerm's input state. The direct-child assumption is documented in source
and covered against the actual dependency by rendering tests. Future dependency
upgrades must keep those tests passing or retire the adaptation when upstream
provides the corrected drawing.

### Regression evidence

- Before the production edit, the actual terminal overlay's far-right pixel
  was gray (`0.3215686274509804` in each RGB component), replacing the sentinel
  behind a short `sa'd` preedit. The pixel regression failed as intended.
- With the layout adaptation, the unused row retains the sentinel.
- Parameterized tests cover short Pinyin, Chinese with a combining accent,
  and long wrapped Chinese preedit at middle/right offsets. The occupied
  rectangles and every text/underline pixel match an unmodified SwiftTerm
  reference configured with the same font and background.
- Additional tests cover long/short/long updates on a reused overlay,
  composition attributes, commit, cancellation, empty marked text and creation
  of subsequent overlays. Uncommitted text sends no terminal bytes; committed
  Chinese is sent exactly once.
- Offset fixtures configure the actual overlay's public text container;
  they do not establish placement following a real terminal cursor update.
- Independent source review found no blocking issues. Live Sogou/Apple Pinyin,
  Retina compositing and activation/session switching remain manual acceptance.

### Validation

- The short-preedit pixel regression failed before the production edit and
  passed after it. The complete terminal layout suite subsequently passed,
  including six cursor/text parameter combinations and the reused-overlay test.
- `swift build`: passed.
- `swift build --product MuxHavenMac`: passed.
- The initial, pre-edit `swift test` baseline recorded failures in
  `TerminalStatusHandoffTests` (`realIngressOverflowOnBlockedTerminalQueueExplicitlyLosesMonitoring`
  and `monitorWaitsForApplicationAndCancellationReleasesBlockedDelivery`) and
  `PTYReadEOFTerminationTests.readEOFDoesNotPreventSafeTERMOrOwnerRelease`.
  The baseline was stopped before completion; it was not a full-suite pass.
- A post-edit default `swift test` run recorded 25 issues in
  `TerminalStatusRouterTests`, two in `TerminalStatusHandoffTests` and one
  in `PTYReadEOFTerminationTests`. A 120-second watchdog ended that incomplete
  run. It must not be represented as a successful default test run.
  The router failures were `queuedOldGenerationCannotRebindAfterOpenCodeRestart`,
  `startupRefusalThenHeldSubscriptionRoutesRealMonitorEvents`,
  `monitorLossAndOldGenerationCannotCompleteNewHarness`,
  `releasingRouterCancelsItsOwnedMonitor`,
  `stoppedStartupGenerationCannotLoseNewOpenCodeAfterOldDeadline`,
  `establishedEOFThenRealReconnectedHeadersCannotClearRouterLoss` and
  `defaultModelLifecyclePublishesCompletedInsteadOfIdleOrWorking`.
- `swift test --no-parallel` passed all 94 then-present Mac tests and all
  21 Ingress tests, plus 32 Host suites, before its 300-second watchdog.
  `LocalTerminalHostTests` alone took approximately 139 seconds. The time cap
  does not establish a hang or a test failure; no failure was recorded in
  this serial portion.
- A serial continuation selected all 17 unfinished Host suites and all Core
  tests. It exited successfully: 198 Host tests / 17 suites and 118 Core
  tests / 19 suites. The previously failing status/handoff tests passed here;
  the EOF suite passed in the earlier serial portion.
- Comparing the test inventory against both serial logs accounts for all
  49 Host suites. The native OpenCode retention fixture test was skipped
  because its separately supplied fixture was unavailable. This is partitioned
  coverage of the configured suite, not a completed single default invocation.
- `git diff --check`: passed.

Concurrent edits later appeared in `StatusSymbol.swift` and
`StatusSymbolTests.swift`; they are outside this repair and are preserved.
The 94-test Mac result describes the earlier validation snapshot, not those
subsequent edits.

The installed application, live Host and existing terminal sessions remain
unchanged. No deployment, installation, live input-method acceptance or
resolution of the default-run Host timing failures is claimed.


## Clean PR verification

Before merging PR #37, the complete suite was rerun in a clean managed worktree
at code commit `8f3e7a99560659bc3173498114009772d780365d`. The concurrent status-icon
edits were absent. A single `swift test --no-parallel` invocation exited 0:

- Mac: 94 tests / 14 suites, passed.
- Ingress: 21 tests / 3 suites, passed.
- Host: 479 tests / 49 suites, passed (approximately 303 seconds).
- Core: 118 tests / 19 suites, passed.
- `nativeResumeAndConfigSurviveHostLoss` was skipped because its isolated native
  OpenCode fixture was not supplied. The Host summary includes that configured test.

Both `swift build` and `swift build --product MuxHavenMac` then exited 0 in the
same clean worktree. `git diff --check` also passed. The evidence update changes
only this report; the production and test sources remain those verified above.
The earlier default-parallel failures remain historical findings, and this
serial result does not claim those timing problems are repaired. Real-keyboard
input-method acceptance and installed-app replacement remain outside this merge.
