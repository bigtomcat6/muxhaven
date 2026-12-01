# Terminal IME contract repair

Date: 2026-10-28. Base: `9afd3b9132ed16994db259a9bfb9386b8225afcc`
(installed MuxHaven 0.1.10, build 34).
Status: **contract repairs implemented; automated checks passed; the latest
bracketed remote-input comparison passed for the repaired GUI and failed for the
unmodified release. Earlier intermittent failures remain incompletely attributed;
the separate application-activation experiment was withdrawn**.

## Latest controlled acceptance

After the user restored MultiController 0.1.8 build 11's compatible connection,
the comparison held its process, the Host and Sogou process identities constant:

1. The contract/current-context repaired GUI composed initially and across both
   requested Home/terminal round trips. Eight logged key events came from the
   same MultiController process, with marked-text callbacks after reattachment.
2. The unmodified 0.1.10 Debug control failed on its first input after the
   user-operated application switch. Its lifecycle trace recorded the original
   forced context deactivation/reactivation, followed by two unmarked direct
   insertions. This earlier control has no key-origin logger; remote origin for
   this step is user-reported, not independently established by its trace.
3. Reopening the repaired GUI restored candidates initially and across both
   requested round trips. All eight logged keys again came from the unchanged
   MultiController process. The trace corroborates repeated attachment changes
   and marked-text callbacks. No debugger was attached during these comparisons.

This provides a successful repaired/release/repaired comparison under the same
remote connection. It does not erase the earlier failures of the repaired GUI
or establish that every historical activation failure has the same cause.
The retained implementation is the contract and current-context repair described
below; the later `NSApp.activate()` experiment is absent from both source and the
running repaired GUI. Its success was also seen in a control without that new
hook, so it was not accepted as the cause of recovery.

The user independently added another terminal during the comparison, bringing
the catalogue to twelve records and three live sessions. Snapshots before and
after each subsequent GUI handoff matched all twelve records and the Host
generation exactly. The original Host and Sogou processes remain running. The
installed application and Host bundle have not been overwritten; the repaired
GUI remains attached separately. No terminal was launched, restored or ended by
this investigation.

A final read-only check confirms the saved input mode is `compatible`. The
optional HID service registration now exists, unlike the earlier snapshot, but
its state is `not running` with zero runs. This registration appeared outside
the investigation; no service registration, start, stop or permission change was
performed here. The successful repaired-GUI samples use compatible-mode software
events, not virtual HID events.

## Reproduction and scope

The installed terminal received literal text without Chinese candidates. The same
GUI's native launch-directory field could compose Chinese; returning from that
field temporarily restored the original terminal. No Host or input-method restart
was involved. This was recovery evidence, not a permanent repair.

An unmodified Debug GUI built from the installed release attached to the existing
Host. The user reported failure on its first Sogou input. Metadata showed a visible
terminal as the key window's first responder, with the old forced context cycle
executing. Key interpretation reached insertion without any marked-text callback.

The user subsequently clarified that this input was forwarded through
MultiController. A comparison in the same unmodified GUI then succeeded with both
MultiController and a keyboard directly connected to the target Mac. Six real
marked-text callbacks and consumed input-context events were observed. This
success preceded the code changes and must not count as their acceptance.

Switching that control GUI from the terminal to Home and back recreated its view
and input context. The user again reported no candidates through MultiController;
the metadata again showed direct insertion without marked text. Thus the useful
regression scenario is a terminal attachment round trip, not just an application
restart. A direct-local comparison in this second failing state was not obtained.

Read-only inspection in the foreground after that failure found that AppKit's
cached current context, its client and the active TSM document matched the new
terminal. That exact context selected Sogou Pinyin and had no input-source locale
restriction. These samples rule out a persistent wrong-context/document identity
at the sampled boundaries, not every possible activation race or IME-server state.
No cache-synchronizing `current` getter was used to obtain the cached identity.

The repaired GUI also failed on the user's first MultiController input. Its
metadata confirmed key-window/first-responder ownership and direct insertion,
without a marked-text callback. A later comparison succeeded for both local and
remote input in the same view, without a debugger attached or a Host/input-method
restart. A subsequent remote-first success was reported; the lifecycle sample
does not establish a view recreation for that success. Neither observation closes
the intermittent failure or repeated attachment acceptance.

A later trace captured a user-confirmed Shift toggle followed by successful
composition with otherwise identical event provenance. That sample was a mode
change, not evidence of repair. A controlled Home/terminal round trip then failed
without a preceding Shift/Caps Lock event. The same view subsequently recovered
for remote-first and local input during a bounded debugger trace. All 19 sampled
context events were consumed and had a clear synthesized-event bit, but these
were recovered events; they do not classify the earlier failed events.

The next GUI captured the controlled round-trip failure without a debugger.
Its first unmarked insertion stack entered through `NSTextInputContext`'s TSM
fixed-text insertion callbacks, rather than a simple key-binding fallback. The
unified log truncated the stack before the deeper caller, so it does not identify
the complete provider path. The view's context still selected Sogou Pinyin when
queried afterward, with unrestricted locales. Its initial successful view received
selection and nonempty cursor-rectangle queries; the replacement context had not
received a logged selection query before the failed input. The user reported no
modifier/source switch in the earlier spontaneous-recovery comparison.

## Confirmed implementation defects and correction

1. **Application calls into system-owned activation callbacks.** The previous
   workaround directly invoked `deactivate` and `activate` on focus/application
   changes, and invoked `deactivate` again during resignation. Apple's
   [activate](https://developer.apple.com/documentation/appkit/nstextinputcontext/activate())
   and [deactivate](https://developer.apple.com/documentation/appkit/nstextinputcontext/deactivate())
   documentation explicitly reserves these calls for the system. Inspection of
   the current AppKit implementation confirmed that these calls change TSM
   document activation, while current-client bookkeeping is managed separately.
   The correction removes every application-owned invocation. Focus changes still
   coalesce guarded coordinate invalidation, and actual resignation/detachment
   still discards and clears local preedit. Key-window loss alone preserves it.

2. **Preedit selection outside the marked text.** Pinned SwiftTerm stores marked
   text in a zero-based UTF-16 range but returns terminal-grid offsets from
   `selectedRange()`, ignoring the selection supplied to `setMarkedText`. A real
   view regression returned `{571, 0}` for marked `{0, 2}` and requested selection
   `{1, 1}`. PTY cursor movement could change that selection to `{909, 0}` during
   the same composition. The view now retains the IME's UTF-16 selection while
   marked text exists, and returns to SwiftTerm's normal selection after commit,
   cancellation or an empty marked string.

The selection bug cannot directly explain failure before the first marked-text
callback. The activation misuse is a supported lifecycle correction, but the
observations alone do not prove that it caused every historical recurrence.
MultiController forwarding is likewise not established as the cause.

Event dispatch was also checked: this macOS version's `NSView.interpretKeyEvents`
already invokes the view's `NSTextInputContext.handleEvent`. No duplicate event
forwarding, private API, hidden text editor, automatic focus round trip, dependency
fork or input-source setting change is included.

## Current-context resolution candidate

The focus refresh now resolves
[`NSTextInputContext.current`](https://developer.apple.com/documentation/appkit/nstextinputcontext/current)
after its queued focus/visibility checks, verifies the returned context's client is
the terminal, and only then invalidates coordinates. Obtaining the view's own
context does not itself establish that it is the system's activated current
context. Read-only inspection of this OS's public getter found that it asks AppKit
to reconcile the first responder; no private method is called by product code.
That internal mechanism is observed behavior, not a documented cross-version
activation guarantee or proof of the captured symptom's cause.

The reentrancy guard spans the getter as well as invalidation. Generation,
visibility, key status, first-responder identity and preedit are checked again
after lookup. A nil or foreign current context has no own-context fallback.
Preedit cleanup still uses the view's own context without querying current.
This candidate subsequently failed repeated-attachment acceptance with remote input.
Resolving the system's current client is therefore insufficient to prevent the
reported symptom. The earlier spontaneous recoveries cannot count as validation.

## Verification

- Selection RED: the real-view tests failed on grid/preedit range mismatch;
  selection GREEN also covers attributed text with a surrogate pair, cursor output
  during composition, commit, cancellation and empty marked text.
- Activation-ownership RED: two focused tests produced four assertion issues
  from the additional application activation/deactivation calls.
- Focused GREEN: 29 tests in three suites passed before consolidating two
  redundant cases in review. Final focused coverage comprises 27 tests.
- `swift build --jobs 4` and `swift build --jobs 4 --product MuxHavenMac` passed.
- Complete suite: `swift test --jobs 4 --no-parallel` passed all 800 tests:
  Mac 134, Ingress 33, Host 514, Core 118 and one benchmark. Earlier unmodified
  baseline and intermediate repair runs failed in unchanged Host tests; their raw
  outputs remain private. The serial pass does not establish that every earlier
  concurrent failure was pre-existing or diagnose those timing failures.
- Additional DEBUG event metadata diagnostics pass `swift build --jobs 4` and
  `swift build --jobs 4 --product MuxHavenMac`. Their complete serial suite passed
  the Mac, Ingress, Core and benchmark targets. Host ran all 514 tests and reported
  one real-clock failure: the hanging startup case exceeded its `< 16 seconds`
  assertion (`realClockStartupBudgetIsBoundedToFifteenSeconds`). Host code is
  unchanged. The focused recheck passed both hanging/refusal cases in 31.223
  seconds. This does not replace the failed full run or establish its cause.
- The subsequent insertion-origin/range-query diagnostic build passed both build
  commands and all 800 tests in a complete serial run (Host: 327.116 seconds).
- Current-context routing RED: 22 lifecycle tests reported 11 issues across the
  new distinct-context, nil/foreign, reentrant-getter and stale-return cases.
  GREEN: 25 lifecycle/marked-selection tests in two suites passed. Both build
  commands passed. The complete serial run passed all 804 tests: Mac 138, Ingress
  33, Host 514, Core 118 and one benchmark (Host: 305.875 seconds).
- Independent review found no correctness blocker; duplicate assertions/tests
  were consolidated. Review distinguishes the confirmed API defects from proof
  of permanent recovery of the intermittent user symptom.

## Live candidate and preservation

The installed bundle is unchanged. The separate ad-hoc signed Debug candidate
contains the repaired GUI and resources, but omits the Host executable and
LaunchAgent. GUI handoff used **Keep running and quit**. Before/after read-only
snapshots matched the original Host generation and all ten terminal IDs,
creation times and process states, including the one live terminal. The original
Host and Sogou PIDs/start times were preserved. No prompt was submitted and no
terminal was started, restored or ended by the investigation.

Physical acceptance remains open because the first repaired-GUI composition
failed. A further connect-only GUI adds opt-in DEBUG provenance and modifier
metadata to distinguish event routing from input-method mode changes. It logs no
characters, composition contents or printable key codes, never changes or reposts
events, and does not query or activate input contexts from the logger. The local
modifier monitor is removed on window departure and deinitialization. Source PID,
state and keyboard type are diagnostic clues, not definitive attribution; missing
modifier records do not rule out mode changes outside this focused view's event
path. No debugger is attached to the current-context candidate. Raw diagnostics stay
private and outside the commit. Apple Pinyin, repeated attachment and longer-running
recurrence remain separate acceptance checks.

The additional insertion-origin trace records bounded call-stack frame metadata
(image names, addresses and symbols), not input text. It triggers on the first
unmarked insertion, which can also be valid Latin input or a normal commit; it is
not itself a failure classifier. Selection and geometry logging observes only
actual framework queries and preserves their results.

The current-context candidate is attached to the same original Host. Its first
real MultiController input produced candidates according to the user. Metadata
corroborates two marked-text updates and a nonempty candidate rectangle, with no
preceding modifier event in this sample. This is initial composition evidence,
not repeated-attachment acceptance.

A subsequent explicit sidebar Home/terminal round trip recreated the view and
resolved a new current context belonging to it. That first repeated attachment
also composed successfully. The user then reported that only this first test
succeeded. Metadata confirms subsequent recreated views directly inserted text
without marked-text callbacks, despite successful current-client identity checks
and coordinate invalidation. The failed keys had the same source PID, state,
keyboard type and modifier flags as the successful keys. Their bounded insertion
stack again entered through TSM fixed-text callbacks. This disproves sufficiency
of the current-context candidate; it does not yet distinguish IME-server behavior
from a lower-level dispatch decision.

The before/after read-only snapshot still matches all ten terminal identities,
creation times and process states. A bounded metadata-only debugger trace on the
separate GUI captured the complete insertion route after a controlled view
recreation. The user's corrected result was **no candidates on the first input**,
superseding their initially misselected "first succeeds, round trip fails" answer
for this trace. Both sampled key events had a clear synthesized-event bit and the
system dispatch-condition callback returned true. The receiving context matched
AppKit's cached current context on both events. The insertion stack ran
synchronously through `TSMProcessRawKeyEventWithOptionsAndCompletionHandler`,
`TSMKeyEvent_WithCompletionHandler`, Unicode delivery and TSM fixed-text insertion,
with no marked-text callback. Thus this failed sample was neither rejected by the
sampled synthetic-event gate nor delivered to a stale current context.

The trace was detached successfully. A second bounded trace captured another
user-confirmed failure on its first input. Across six key-dispatch samples, the
view's context document matched the active TSM document, dispatch options were
zero, and the input-method instance lookup returned null. The document's instance
dictionary was itself null. The branch therefore skipped delivery to an input
method and used direct Unicode delivery. This identifies a missing instance in
the receiving document, rather than an explicit skip option or proof that Sogou
processed these failed keys in English mode.

A subsequent keyboard-free Home/terminal round trip traced document activation.
`IsTSMContextActive` returned false for both the preceding and newly created
document. `MyActivateTSMDocument` took its early-return branch, recorded the new
active document but left its input-method dictionary and last input source null.
Its returned status was zero, so document/current-context identity and an apparent
successful activation were insufficient to establish an initialized input method.
No call to `SetTSMContextActiveState` was observed during this round trip.

Opening the native launch-directory field also took this inactive-context early
return before any key input. Its bounded trace ended without a key sample. The
user subsequently reported that the native field also had no candidates, after
the debugger had detached. The sheet was canceled without launching a terminal.
Thus the later failure is broader than the custom terminal client, and immediate
debugger suspension alone cannot explain that native-field result.

Application-activation tracing then captured two system activation events for
which the system recognized this process as having keyboard focus. Both invoked
`TSMHandleAppActivatedEvent`, set TSM active and successfully populated the same
document's input-method dictionary. A later activation event had both process
focus/front checks false, skipped TSM activation and left AppKit's document
activation taking the early-return path. This is evidence that application-level
activation differs from merely selecting a current text context. It does not yet
attribute the wrong focus state to MuxHaven, MultiController or UI automation.

The UI tool's Dock lookup timed out during this comparison. Host/terminal
snapshots and the original process identities still matched afterward. No restart
was used to recover from the tool error. A separate read-only process-ownership
probe recorded foreground and keyboard-focus owner changes without a debugger,
windows or synthetic events. Its bounded capture ended before the subsequent
keyboard comparison, so it does not establish focus ownership during that test.

In the subsequent user-operated comparison, the user reported candidates on the
first input and failure after sidebar round trips. Metadata corroborates initial
marked-text updates followed by direct insertion in newly created terminal views.
Both successful and failed inputs carry the same MultiController source metadata.
The user explicitly confirmed that the text still came through MultiController,
correcting the initial interpretation of this round as target-Mac direct input.
This shows recurrence without concurrent assistant UI operations, but does not
exclude the remote input path. Modifier events occurred after the first failed
round trip; they do not explain its earlier failed input.

A separate attempt to read the process's text-services state without suspending
it failed at the operating-system task-access boundary and obtained no samples.
No access-control change or private activation call was used to work around that
failure.

A subsequent comparison used a keyboard and mouse physically connected to the
target Mac. The user reported candidates both initially and after a Home/terminal
round trip. Metadata confirms hardware-origin key events in both views, actual
view departure/recreation, and marked-text callbacks in both rounds. This closes
the input-source ambiguity for this comparison. It is a successful direct-input
sample, not proof that all local cases work or that MultiController alone causes
the intermittent failure. A paired remote activation/attachment comparison is
needed to identify where the process-level text-services state changes.

During that remote comparison, the running MultiController changed from the old
0.1.6 build 8 candidate to the installed 0.1.8 build 11, outside this investigation.
The new process supplied the subsequent software-origin events. The user first
reported failure immediately after returning to MuxHaven, then corrected that
result: an English input source was selected, and Chinese candidates appeared
after selecting Chinese. That initial result is not a reproduced IME defect.
Metadata corroborates the later marked-text updates in the same existing view.

The activation trace nevertheless captured a timing discrepancy in five
application activations: the system's keyboard-focus lookup inside the TSM
activation handler still identified the previously focused application. Each
handler skipped process-level TSM activation. A separate process-ownership probe
observed MuxHaven acquiring system keyboard focus afterward. The existing
document retained its previously initialized input-method dictionary and could
still compose. This is activation-order evidence, not proof that the remote
mouse implementation is responsible; breakpoint timing remains a limitation.

After the debugger detached, a fresh Home/terminal round trip through
MultiController 0.1.8 failed on its first input, with Chinese selected according
to the user. Metadata confirms a recreated view, software-origin events and no
marked-text callbacks. A subsequent read-only source query reported Sogou Pinyin
and secure event input disabled. A later memory snapshot, taken after the user
returned to another application, found a null current context as expected while
backgrounded. Reading the still-live view-owned context identified in its actual
coordinate-invalidation log found its document's input-method dictionary and
saved source null. Both snapshot attachments detached immediately; neither
executed target expressions or changed focus.

A requested cross-comparison was initially reported as successful, but its key
metadata was entirely hardware-origin. The user confirmed that those keys came
from the target Mac's direct keyboard. It is additional direct-input success,
including repeated view recreation, and does not establish the intended
direct-mouse/remote-keyboard comparison. The initial inference that remote mouse
activation alone had been isolated was withdrawn.

The installed MultiController currently uses its compatible input mode. Its
optional virtual HID backend is an available alternative to test; the required
official driver package 8.7.0 and extension 1.8.0 are already installed and active,
and the installed application's strict nested signature verification passed.
Its own privileged input service was not found in the system service domain.
No input-mode setting or service approval has been changed by this investigation.
Enabling that additional system input service requires explicit user approval;
the user declined enabling it. Compatible mode and the service configuration
remain unchanged. Virtual HID has not been validated as a remedy for this incident.

A separate, subsequently withdrawn public-API candidate tested the observed
application-activation ordering. During `applicationDidBecomeActive`, it requested `NSApp.activate()`
only when the current event is a left click in a visible application window and
`NSWorkspace` still reports a different known frontmost process. A synchronous
reentrancy guard prevents nested activation requests; retaining only the last
requested mouse event also suppresses later duplicate notifications for it.
There are no delayed
retries, forced focus cycles, input-source changes or private API calls.
The workspace foreground query is not the system keyboard-focus query sampled
in the earlier trace; whether it exposes the same discrepancy is unproven.
Opt-in diagnostics record the actual event type, window and process identities,
and whether a request was made, without recording input contents.

With the candidate helper left as a no-op, four focused tests ran and produced
four expected assertion failures for the missing activation request. After the
guarded implementation, all 29 activation, input-context and marked-selection
tests passed. The tests exercise request eligibility and reentrancy with unposted
events and a fake request boundary; they do not establish OS focus transfer or
remote-keyboard acceptance. A later duplicate-notification test first failed
with two assertions and passed after event deduplication; the final focused run
passed all 30 tests. Live acceptance of this candidate is pending.

The first full run passed 142 Mac tests, 33 Ingress tests, 118 Core tests and the
benchmark, but the 514-test Host target reported 29 issues across status-router,
handoff, shell-locator and PTY termination timing checks. No Host source changed.
These failures are not dismissed as pre-existing. The subsequent full run with
test parallelization explicitly disabled passed all 809 tests: 143 Mac, 33
Ingress, 514 Host, 118 Core and one benchmark. The Host target took 336.541
seconds. This records a successful serial run without establishing that the
earlier parallel failures are resolved. `swift build --jobs 4` and
`swift build --jobs 4 --product MuxHavenMac` also passed. A new separate GUI-only
diagnostic bundle passed strict signature verification; it contains no Host
binary or service registration files and does not overwrite a running bundle.
The user restored the existing compatible connection before acceptance. The
candidate replaced only the preceding diagnostic GUI. A separate installed GUI
was also running and was left untouched, so the acceptance instructions identify
the candidate by its distinct menu-bar application name. A read-only snapshot
immediately before and after the handoff matched the Host generation and all
eleven terminal records, creation times and process states exactly, including
the original ten records. The original Host and Sogou process identities remain
unchanged. The new candidate's metadata logging is active; live remote acceptance
initially passed: the user reported candidates after a remote application
switch and two Home/terminal round trips. All ten logged keyboard events came
from the reconnected MultiController process; both terminal reattachments and
marked-text callbacks are corroborated. No debugger was attached and the
assistant did not operate the UI during the comparison.

The candidate logged a visible-window mouse activation while the workspace still
reported the preceding application, issued its public activation request, and
received a later AppKit-defined activation event with its own process reported
as frontmost. The follow-up event did not issue another request. A second
application activation followed the same pattern. These samples support the
activation-order candidate but do not yet exclude recovery from the preceding
MultiController reconnection.

To control that remaining variable, the preceding diagnostic GUI (without the
new application activation request) was reopened against the same Host and
MultiController process. Before/after snapshots matched all eleven records and
the Host generation exactly. The user also reported candidates initially and
after both round trips in that control. All eight logged keyboard events came
from the same MultiController process, with marked-text callbacks across the
reattached contexts. The control still contains the earlier contract/current-
context repairs; it excludes only the newly proposed application activation
request. This is not a comparison with the unmodified release.

Consequently, the candidate's successful sample does not establish that its new
activation request repaired the incident. The experimental application hook,
helper and five tests were removed from the working tree, with source and logs
retained privately for reproducibility. No added activation behavior was shipped
or committed. The live GUI remains the earlier current-context candidate, which
is presently composing correctly. The earlier 804-test/full-build evidence
continues to describe that unchanged source; the 809-test serial run above
belongs specifically to the withdrawn experiment.

A later read-only preservation check found the original Host generation and all
ten original terminal records unchanged. One additional terminal had appeared
outside this investigation, making eleven records and two live sessions; it was
not modified. The original GUI, Host and Sogou processes were still running.

The origin of the inactive process-level TSM state, and any effect of application
activation through automation, remain unproven. It is not grounds for calling a
private activation API, forcing an input source or declaring a terminal-only root
cause.

The completed bounded traces detached successfully. They execute no target expressions,
query no input context and record no input contents. Debugging can perturb timing,
so recovery alone is not repair evidence. The original Host and Sogou remain
untouched. The native launch sheet has been canceled; no session was launched
from it. The user reopened the candidate after the application-activation check
and completed the direct-keyboard comparison described above.
