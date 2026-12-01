# OpenCode 2.2.0 compatibility acceptance

Date: 2026-10-28 (Australia/Sydney).

Status: version compatibility implemented; native automatic-title, real model,
tool output and manual permission-path checks pass in the isolated candidate.
The user reported successful Sogou input initially and after session/application
switching in the diagnostic GUI. The earlier intermittent IME recurrence remains
unexplained; these successful samples are not an IME-repair claim. The installed
personal App/Host have not been replaced by this candidate.

## Cause and repair

MuxHaven 0.1.9 (33) rejects native 2.2.0 at its exact runtime allowlist. The plugin,
ingress and recovery paths also assume 2.1.4, so changing discovery alone would
not provide reliable monitoring or recovery.

The repair admits only 2.1.4 and 2.2.0 through the reviewed v2 transport, preserves
the old Codable transport tag, and checks the exact provider version at every
launch/report boundary. Capability revision 3 protects recovery through older
Hosts. Both v2 version transitions need confirmation, and final launch verifies
the confirmed version before allocating a replacement terminal. See the
[design](../specs/2026-10-28-opencode-220-compatibility-design.md).

Independent review found an older-Host decoder/transition risk in an initial
separate-profile candidate. The final shared transport and precise capability
gate resolve it; a second review found no remaining actionable source defects.

## Native first-turn correction

The first real provider request returned the requested harmless marker, but its
Host lost monitoring during automatic title generation and did not retain a
completed result. The bridge incorrectly required adjacent durable aggregate
sequence numbers. OpenCode assigns those numbers to internal accounting events
as well as public events; its public event feed filters internal events without
renumbering. Therefore a forward cursor skip alone does not prove stream loss.

The bridge now accepts strictly advancing public cursors, preserving stale and
duplicate rejection, execution binding, schema checks and actual stream-loss
invalidation. This applies to the shared 2.1.4/2.2.0 protocol. Upstream sources:
[durable/internal events](https://github.com/anomalyco/opencode/blob/v2.2.0/packages/schema/src/session-event.ts),
[aggregate sequencing](https://github.com/anomalyco/opencode/blob/v2.2.0/packages/core/src/bus.ts),
[public filtering](https://github.com/anomalyco/opencode/blob/v2.2.0/packages/server/src/event-feed.ts).

The first-turn smoke previously supplied a session title, suppressing the
automatic-title path. It now omits that title. This reproduced monitoring loss
against the pre-fix candidate, then passed against the rebuilt Host, with four
fixture model requests across two independent first turns (main plus title).
This is loopback-provider evidence. A subsequent real-provider first turn using
the existing selected configuration returned the requested Chinese response,
generated a title and produced a structured completed result in the updated
candidate, also displayed as completed by the GUI.

## Real provider and permission checks

The existing selected `model-router` configuration was used without editing it.
The TUI identified GPT-6.1 Sol through OpenAI with the existing reasoning setting.
The real Chinese first turn completed and monitoring remained live through title
generation. The model also invoked its configured skill loader; this observation
is not described as a tool-free turn.

A subsequent request to run only `sudo -h` reached the native permission overlay
with Allow once / Always allow / Reject choices. MuxHaven changed to waiting for
input and displayed one pending attention item while preserving the previous
completed result. The user selected Allow once. The native tool view displayed
sudo help, the pending count became zero, and the Host received a new structured
completed result with live monitoring. The GUI's unread attention marker cleared
when the terminal was focused. The model's final text nevertheless said it could
not confirm the execution result; help was visibly present, but correct model
interpretation of tool output is not claimed from this sample.

A second request for only `sudo -V` produced another native permission overlay
and one pending request. Thus Allow once did not permanently bypass the existing
ask rule. The user selected Reject. The native tool view reported refusal and
the TUI marked the turn interrupted, without another permission request or a
substitute command. The Host returned to idle/live with zero pending requests,
preserving the previous result rather than inventing successful execution. No
automated permission choice or configuration relaxation was used.

A separate harmless `printf` probe then verified normal tool-result delivery:
the native tool view showed the synthetic marker, the model returned that same
marker, and the Host received a new completed result with live monitoring. This
does not explain the earlier help-response inconsistency after the long manual
permission wait.

## Evidence so far

- New discovery, launch, report and recovery regressions failed on the original
  source, then passed with the implementation. Additional old-client, old-Host,
  reverse-transition and final-probe regressions also failed before correction.
- The complete bridge suite passed 44/44, including the internal title-event
  sequence skip; smoke-tool tests passed 14/14.
- Native 2.2.0 initial-binding and fixture-turn checks passed with capability-3
  isolated Hosts; retained v1.19.4 initial binding also passed. After the final
  sequence correction, title-aware first turns passed in both 2.2.0 and 2.1.4,
  each with four fixture requests and both owned terminals/processes cleaned.
- A complete sequential Swift run passed 797 tests before the final sequence
  correction. The first final `swift test` after that embedded-script change
  exited 1: Mac 131, Ingress 33, dependency 1 and Core 118 passed; Host 514
  reported 33 issues. The final rerun with explicit `--no-parallel` passed all
  five test executables (797 reported tests, including one existing isolated
  native-resume fixture skip); Host completed in 307.542 seconds. Both required
  `swift build` and `swift build --product MuxHavenMac` then exited 0.
  `swift build`, the Mac product build and package/resource checks passed before
  that correction; the final `bash scripts/app/test-build-app.sh` also exited 0,
  including both languages, signatures, helpers, metadata and safe refusal paths.
- An initial full Swift run failed the existing
  `HarnessLocatorTests.deadlineKillsOwnedShellAndAllowsImmediateRetry` while
  native smokes were running concurrently. An isolated retry passed. A final
  complete rerun passed; the failed run is not counted as a pass.

The final independent review found no actionable defect in the public-sequence
correction or title-aware smoke regression. Actual transport failures still
invalidate authority, and monotonic/stale cursor rejection remains intact.

The post-correction full-run failures are retained explicitly:

- `cancellationBeforeLookupDoesNotSpawnChild()`
- `realZshStartupHangIsBoundedAndClassified()`
- `oversizedOutputStopsWithoutCancellation()`
- `realZshStartupOverflowReapsOwnedChild()`
- `startupRefusalThenHeldSubscriptionRoutesRealMonitorEvents(port:)`
- `releasingRouterCancelsItsOwnedMonitor()`
- `defaultModelLifecyclePublishesCompletedInsteadOfIdleOrWorking()`
- `queuedOldGenerationCannotRebindAfterOpenCodeRestart()`
- `cancellingSharedFlightFailsClosedWithoutNegativeCache()`
- `monitorWaitsForApplicationAndCancellationReleasesBlockedDelivery()`
- `deadlineKillsOwnedShellAndAllowsImmediateRetry()`
- `cancellationAndOversizedOutputAreBounded()`
- `establishedEOFThenRealReconnectedHeadersCannotClearRouterLoss()`
- `lookupFromOldHarnessGenerationCannotBindTheReplacement()`
- `monitorLossAndOldGenerationCannotCompleteNewHarness()`
- `readEOFDoesNotPreventSafeTERMOrOwnerRelease(releaseOwner:)`

## Sogou input recurrence

The user reported that Chinese IME could not be used and identified Sogou. The
first candidate showed literal ASCII in its unsent input area. Current main
already includes the earlier lifecycle workaround and opt-in diagnostics; the
prior recurrence report also leaves its root cause unresolved. Source review
confirms ordinary letters reach SwiftTerm's `interpretKeyEvents` path both with
and without enhanced keyboard mode. This alone does not prove server activation.

A separate candidate GUI with the existing DEBUG lifecycle trace runs against
its own Host and preferences. The user confirmed that Sogou could compose and
commit the requested short Chinese sample there. The terminal displayed the
committed text; the same view's trace records marked state becoming true and
then false on insertion while retaining first-responder identity. This is one
successful physical sample after a fresh GUI launch, not proof of a behavioral
repair or long-duration reliability. The trace records only lifecycle metadata,
never key or text payloads. No additional input workaround has been applied
without a captured failing transition.

The user also confirmed normal candidate selection and Chinese input after
returning through Home and switching to Codex and back. The same terminal view's
trace records new marked-text callbacks after reactivation. Its final unsent
screen contained a short ASCII test fragment, so that screenshot is not used as
independent proof of the requested Chinese phrase. Initial committed Chinese
input, the later user's physical acceptance, and metadata observations remain
distinct evidence.

The earlier real candidate's GUI exited through the native quit flow, and its
owned Host reported an empty catalogue and was reaped. The diagnostic candidate
uses a fresh namespace and catalogue. A subsequent read-only check found the
personal Host generation unchanged, all ten original record identifiers and
process states exactly preserved, and the selected configuration hash unchanged.

Later in the interactive run, the saved configuration file and its containing
directory were no longer present at the original path. The test performed no
write or removal there. The personal GUI still references that path. Running
tests continued with the already-loaded configuration. At that point, a new launch
needed the relocated file resolved by the user; the follow-up below resolves this
blocker. The earlier matching hash was not a check on the file at its absent path.

### Relocated JSONC file — direct loading

The user supplied the relocated configuration and clarified its JSONC extension.
The direct `model-router.jsonc` is a regular file; the directory-form
`model-router/opencode.jsonc` is a symlink to it. Both resolve to the previously
verified contents, with the original hash unchanged.

A fresh isolated candidate used the direct file reference, a new empty work
directory and a new Host catalogue. The test Host did not inherit
`OPENCODE_CONFIG_DIR`; no project configuration or directory fallback was added.
The native launch sheet and retained Host record both reference the direct file.
OpenCode 2.2.0 started successfully, displayed the configured model options,
returned the requested harmless marker through the existing model service and
published a structured completed result. All 28 observed monitoring samples were
live, with none lost. This establishes that this file works through MuxHaven's
direct `OPENCODE_CONFIG` path on this runtime, not a universal statement about
every v2 configuration report. A directory fallback was unnecessary and was not
tested. Neither the configuration contents nor its directory alias were modified.

After verification, the installed personal GUI's existing `model-router` entry
was reselected through Settings to reference the direct JSONC file. The UI no
longer marks it unavailable, and the saved preference confirms the new reference.
No configuration file was rewritten. The personal App and running Host remain
0.1.9 (33); this preference correction does not install the 2.2.0 compatibility
candidate. The native recovery prompt was deferred, not accepted. Final checks
confirmed the personal Host generation and all ten original record identifiers
and process states unchanged. The disposable direct-file candidate's GUI and
Host were stopped and its own catalogue cleared after the test.

After acceptance, the diagnostic GUI exited through its native End tasks and
quit flow for the one disposable test terminal. Its controller emptied only its
own catalogue, stopped the idle test Host and reaped the owned Host process.
The test did not install or replace the personal app. The personal Host generation
and all ten original record identifiers/process states were unchanged at the
final check. The private receipt records those preservation checks independently
of the missing configuration.

Raw logs and identities remain private. Real model calls, permission decisions,
IME composition/physical keyboard, notification and full lifecycle acceptance
are not inferred from fixtures. The personal App/Host and original records are
preserved until an explicitly authorized update.
