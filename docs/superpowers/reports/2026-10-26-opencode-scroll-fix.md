# OpenCode scrolling: bounded presentation cadence

Date: 2026-10-26 (Australia/Sydney).

## Change

The Host now schedules the first presentation after idle on the next serial-queue turn, without a fixed batching timer. Already queued PTY chunks still share one pending encode. Subsequent encode starts are spaced at least 8,333,334 ns apart, allowing up to 120 scheduled encodes/second per terminal.

The next deadline is charged from the actual encode start. Encoding work does not add another complete interval, late timers cannot create a catch-up burst, and new data cannot move a pending deadline farther into the future. This is a producer budget; it does not assume a client's screen refresh rate or promise 120 rendered FPS.

The change is limited to `PresentationCadence.swift`, the scheduling calls in `HostedTerminal.swift`, and `PresentationSchedulingTests.swift`. The existing Host screen ownership, input order, encoder, Unicode handling, synchronized-output guard, forced final flush and bounded attachment/resync policies remain in use.

This implements the repair identified in [the investigation](2026-10-26-opencode-scroll-investigation.md). No OpenCode configuration, dependency pin, rendering backend or wheel-report budget was changed.

## Regression tests and review

The new first-output integration test was run against the original implementation before the repair: it failed with zero delivered updates and an empty replica. After the repair, it passes and reproduces the final text exactly.

Six scheduling tests cover idle delivery, a stable 120 Hz deadline under sustained output, encode time not extending the interval, a late queue wake without catch-up, next-turn coalescing and the budget wired through the production Host. The next-turn test checks that the attachment encoder still has a pending diff before the current queue turn yields. The budget integration test uses six separate feed/consume cycles and a lower elapsed-time bound; it does not demand a fast machine or impose a short upper latency threshold.

An independent static review found no actionable implementation regression. Its two initial coverage gaps were addressed and the test additions were reviewed again. Exact monotonic deadline tests support the elapsed-time integration test: an unusually slow runner could conceal absent throttling in that integration test alone, and redundant no-op starts are not directly counted.

## Earlier workspace validation

This table records the earlier implementation workspace and its locally assembled artifact, including the pre-existing UI/ordering work described below. It is not evidence for the isolated PR tree. The PR-branch checks are recorded separately at the end of this report.

| Check | Result |
| --- | --- |
| Baseline first-output regression | Failed as expected: no update before the next-turn detach |
| Initial scheduling/encoder/lifecycle suites | 36 tests passed |
| Strengthened scheduling suite | 6 tests passed |
| Implementation-workspace complete debug suite, fresh test binary | **594 tests / 71 suites passed**, 112.882 s |
| Release diagnostic suite | 3 tests passed, 4.731 s |
| `swift build` | Passed, 3.05 s |
| Release app / hook / Host product builds | Passed, 52.80 s / 1.41 s / 1.31 s |
| Candidate bundle / nested code signatures | `codesign --verify --deep --strict` passed |
| Candidate `Info.plist` | `plutil -lint` passed |

The full suite includes slow-consumer convergence, bounded lag recovery, coalesced floods, final output, and synchronized-output watchdog cases. Existing SwiftUI `Text` concatenation deprecation warnings are unrelated to this repair.

## Measured responsiveness

The release probe is unchanged from the investigation: disposable raw/no-echo PTY echo, followed by generated Chinese 160 x 48 alternate-screen rewrites. Measurements end at Host presentation delivery and exclude real OpenCode/provider work, production socket RPC and UI drawing. Runs were separate and are not a controlled physical-display FPS comparison.

| Measurement | Original fixed 16 ms wait | Bounded cadence repair |
| --- | ---: | ---: |
| Input acknowledgment, median | 0.122 ms | 0.110 ms |
| Input to presentation, median | **20.044 ms** | **0.713 ms** |
| Input to presentation, p95 | 20.943 ms | 1.045 ms |
| Delivery rate with 60 source rewrites/second | 33.7 updates/s | 77.3 updates/s |
| Delivery rate with 120 source rewrites/second | 40.0 updates/s | 108.9 updates/s |

Delivery rates are not rendered FPS or complete-frame counts. This fixture deliberately has no synchronized-output brackets, and PTY reads may split a source rewrite, so more delivered updates than source rewrites are possible. The fixed Host budget bounds this additional work; the earlier unbounded zero-delay experiment is not the implementation.

Chinese 160 x 48 encoding/replica parsing remains in the same range (0.525 ms / 0.762 ms median). Final canonical/replica convergence, palette/cursor/input modes, and zero client-generated replies passed for all diagnostic screen sizes.

Evidence and the reusable diagnostic source are retained locally under `.superpowers/sdd/2026-10-26-opencode-scroll-fix/`. The temporary diagnostic test copy was removed from the normal test target after measurement.

## Local artifact and activation

The local candidate is assembled at `build/ScrollCadenceFix/MuxHaven.app` using the existing packaging script with only its output destination redirected. The temporary script variant was removed; the one-line destination diff is retained with the evidence. The packaged Host and release product have the same Mach-O UUID; packaging re-signs the binary, so whole-file byte comparisons differ. It includes the current workspace's pre-existing UI work as well as this Host repair. Existing dirty files were preserved; no commit or push is part of this change.

The running production Host maps its executable from `build/MuxHaven.app`; the current GUI is a separate earlier build. Reopening a GUI alone reconnects to that existing Host and therefore does not activate the repair. Switching a live Host would interrupt its terminal processes, including the two observed OpenCode processes. The candidate is prepared separately so that activation can be agreed without overwriting a live bundle. Real OpenCode trackpad acceptance remains pending until the repaired Host is in use.

## Activated after explicit user authorization

The user subsequently authorized switching immediately and interrupting the existing terminal processes. The production GUI's End tasks and quit action ended all six live terminals while retaining their six record IDs. The old Host then exited successfully through its supported stop-if-idle operation; there was no broad process-name kill.

Before the switch, a consistent SQLite backup of the catalogue was saved in the ignored activation evidence directory. The verified candidate was published at `build/MuxHaven.app` only after checking that neither executable in the old bundle was mapped by a live process. The complete previous bundle remains at `build/ScrollCadenceFix/Previous-20261026-MuxHaven.app`; the candidate copy remains available separately.

The new GUI and launchd-managed production Host started successfully. Host PID changed from 70734 to 86384, the service reports running with the previous exit code 0, and the mapped executable is the new registered bundle. Its Mach-O UUID is `46F79C2A-DCF8-37BD-92E4-1ED4988BA056`, matching the tested repair artifact. The published bundle's nested signatures passed verification.

The retained records did not contain exact OpenCode resume descriptors. Rather than open a blank conversation, the two original titles were matched uniquely in OpenCode's native local catalogue in their original project directories and with their original configuration references. The new Host's supported recovery RPC reopened those exact conversation IDs with explicit targets. No prompt was sent and no arbitrary prior shell command was replayed.

Final catalogue verification found all six original record IDs, two active recovered OpenCode terminals, exact matching OpenCode conversation IDs, and unchanged configuration references. Both OpenCode processes are direct children of the new Host. The other four ended terminal records remain available. The native GUI shows the original MuxHaven OpenCode conversation, its transcript, and running/idle status on the repaired Host.

The switch and recovery are verified. The user subsequently reported no problem with the activated build and requested integration. Actual rendered display FPS was not measured; the attempted automated scroll check encountered a computer-control window lookup failure and timeout, so it is not claimed as a passed automated gesture test. Activation evidence is retained under `.superpowers/sdd/2026-10-26-opencode-scroll-fix/activation/`.

## Isolated PR-branch validation

The integration branch starts from `main` at `af9b724` and contains only the cadence helper, its Host wiring, six scheduling tests, and the two scrolling reports. The uncommitted UI and ordering work in the implementation workspace is excluded.

- Fresh `swift test` on that isolated tree: **590 tests / 70 suites passed**, 122.993 s. The lower count reflects the different tree, not removed or disabled tests.
- `swift build` passed in 3.47 s; `swift build --product MuxHavenMac` passed in 1.94 s. `git diff --check` passed.
- The implementation-workspace release benchmark and activated-bundle checks above remain separately scoped evidence; they are not represented as checks of this latest-main artifact.
