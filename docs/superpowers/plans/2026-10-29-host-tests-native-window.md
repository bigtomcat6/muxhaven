# Host regression repair and native-window verification

The user authorized continued implementation, repair of the remaining Host tests,
and native-window interaction verification. The local branch is now
`feat/opencode-native-tabs`. Preserve the installed application, background Host,
active terminals, official OpenCode binary and global configuration.

1. Reproduce the full-suite failures and compare focused runs. Use bounded,
   controlled children and synthetic network transports; do not weaken deadlines.
2. Add failing regressions for cooperative executor progress. Move blocking login
   discovery off Swift's cooperative workers while retaining flight sharing,
   cancellation, deadlines, child ownership and kill/reap completion. Make heavy
   test fixtures yield outside measurement intervals and await subprocess polls.
3. Rerun the full Swift suite. Investigate any remaining failure independently;
   a previous baseline failure is not a passing result.
4. Build the app and helpers, run the guarded assembly check and bridge checks.
5. Use a private candidate bundle, unique namespace, fresh HOME and owned Host to
   exercise the actual native toolbar and terminal. Omit the candidate's embedded
   Host and LaunchAgent so a failed connection cannot register a service. Stop at
   any provider trust/login/upgrade/global-configuration gate. Record GUI actions
   separately from structural smoke, fixture-model and physical-keyboard evidence.
6. Record the exact checks and unresolved acceptance in the integration report.

Native verification exposed two exact official Home layouts: a three-row footer,
and a retained invisible zero-size conditional sibling after the final tab closes.
Cover these observed shapes without relaxing unknown-layout fallback. A passive
AppKit visibility probe must not capture pointer events, and an empty tab strip
must retain its allocated toolbar width for visibility acknowledgement.

User follow-up: remove the standard toolbar title/subtitle item while the native
OpenCode strip is present. Keep semantic window names and restore the default
title item on other pages. Verify this through the real candidate window.

Natural process exit must reject queued and new input without prematurely failing
the already-owned write. Its actual transport completion settles that write;
explicit teardown continues to cancel every outstanding completion. Regress this
ordering deterministically, including failure, duplicate completion and cleanup.

The styled stalled-consumer fixture must keep its owned child alive until its
explicit cleanup. A fixed child sleep can expire before a large-screen stress
test finishes; it is not a test deadline or valid terminal-exit stimulus.

## Integration and delivery continuation

The user authorized completing integration, PR review and merge after the
readiness audit found 17 conflicting files against main `ab1365a`.

1. Merge current main into the existing feature branch, preserving sidebar frame,
   Night Slate, IME context/selection and Host-owned shared-service behavior.
2. Combine independent native-tab and shared-service capability fields, private
   sockets and validated-report consumers across both wire endpoints. Preserve
   older-Host refusal and owned-service cleanup.
3. Retain main's delayed-SSE regression; observe it fail with the older bridge,
   then apply the transport readiness correction to the compact native-tab script.
4. Run full Swift, strict progress, Node, Python and guarded packaging checks.
   Exercise actual 2.2.0 tabs over the shared-service transport and the final
   native window in a disposable namespace.
5. Obtain a fresh read-only branch review; fix material findings. Push the feature
   branch, create a PR, inspect checks/reviews and squash merge the verified head.
   Preserve personal terminals and do not install or publish a release.

Ruling: start the required service broker before the optional native-tab control
socket. A broker-start failure then cannot leave an already-started optional
control server behind. Both private sockets and every advertised capability are
retained; neither feature substitutes for the other.

Ruling: shared cleanup consumes the complete native aggregate family graph merged
with selected-root nodes. The selected-only main reducer could interrupt a
survivor's background root; incomplete aggregate scope must remain unconfirmed.
The existing historical-family budget and legacy/Home restrictions stay intact.

Final review: whole-branch read-only review of `ab1365a..27854a1` returned two
Important aggregate-recovery findings. Four exact-source Node regressions failed,
then all 111 Node and 29 Python tests passed after the bounded correction pass.
Ruling: invalidate stale aggregate overlays and pre-gap hydration with an epoch;
readiness loss must schedule finite hydration even when the tab set is unchanged.
Keep last-known requests unconfirmed until fresh authority, and retain overflow
refusal. Shorten comments to retain the existing 64 KiB launch-source limit.

The combined native shared-service matrix exposed a further first-binding boundary.
Empty Home has no owned history to lose, but Home with background roots does; retain
sticky gap refusal once any ownership is known. During selected ancestry loading,
emit coherent incomplete revision-2 reports rather than invalid revision-3 native
session routes with no selected binding. Require full native scope for 2.2.0 cleanup
even during revision-2 fallback. Observe the regression failures before correction;
keep the native validator and cleanup safeguards strict. The probe waits for complete
native membership and attention within its existing readiness deadline. Verify the
full configuration-isolation/resume-End/crash-recovery matrix and native pointer
drag before delivery. See the integration report for final identities and results.
