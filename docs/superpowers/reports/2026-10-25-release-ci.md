# v0.1 Release CI validation

Status: v0.1.0 was signed, notarized, stapled and published successfully at
2026-10-24T19:09:01Z. Cloud12 and Tokyo's final byte verification both passed.
A fresh download passed 24 additional read-only artifact checks; the app was
not installed or launched locally.

## Verified release

- [Release and DMG](https://github.com/bigtomcat6/muxhaven/releases/tag/v0.1.0)
- [Successful Tokyo run 40122936308](https://github.com/bigtomcat6/muxhaven/actions/runs/40122936308)
- Immutable source/tag: `bf25b1d51572c81ab6bc5b27868a9448a8f1f2a1`.
- Cloud build `e9b9c165-d161-440c-aa68-4102816f94f3` (number 12), required Archive
  action `46252e1a-90af-434d-9cf4-9984c4de237a`: both SUCCEEDED.
- All 565 native tests in 66 suites passed in 392.239 seconds. All 107 Tokyo
  policy tests passed in 13.778 seconds. Hook's unchanged 250ms gate passed at
  207.804833ms; the strengthened startup deadline case passed both arguments in
  0.080 seconds.
- `MuxHaven-0.1.0-macOS-arm64.dmg`: 5,782,824 bytes, macOS 26.0+, arm64 only.
- Personal signer: Developer ID Application: Hao Zhang (`XD63JV858G`), hardened
  runtime and secure timestamps on App, Host and Hook.
- App notarization Accepted: `77231aad-4a53-4221-abe9-658e72abc0b3`.
- DMG notarization Accepted: `334135ec-a82c-4a61-a3f1-92d167bac5a7`.
- App and DMG staple validation and Gatekeeper assessment passed in Cloud.
  Freshly downloaded bytes independently passed signature and staple checks.
  Local `spctl` returned zero and identified Notarized Developer ID, but also
  reported `override=security disabled`; this does not verify enforcement on a
  clean Mac. The mounted app receipt matches the exact source/build/workflow;
  all three executables have arm64/minos 26.0.
- SHA256: `11c166b2da598f804ad61e427a88243f53f9acee0d89f972e83d32bc71fe36e7`.

The original dirty checkout remains preserved. Normal future releases select
v0.1.1 next from the published baseline and never retarget the published v0.1.0
source. Runtime fresh-install, retained-session and overwrite-update acceptance
remain separate from CI, notarization and read-only artifact verification.

The original dirty checkout is preserved. The user selected its full application
snapshot, recorded in commit b59663572f0bce69cd17404f8f6d66d07f80f715, for v0.1.0.
The isolated release branch includes that snapshot plus the release implementation.

## Completed implementation checks

- 107 release orchestration/uploader/watchdog behavioral tests pass.
- 4 archive-source-provenance tests pass.
- actionlint, Bash syntax, ShellCheck and git diff whitespace checks pass.
- Native project/workspace and all plists parse. Shared release scheme resolves.
- Strict workspace package resolution with automatic updates disabled passes;
  root workspace, project and SwiftPM pins agree.
- Release settings inspected for all targets: arm64, minimum macOS 26.0, personal
  team XD63JV858G, hardened runtime.
- Independent whole-change review found and verified fixes for the root workspace
  lock and failed-build stale-assets retry. No actionable findings remain.
- No local native compilation, signing, notarization or app installation occurred.

## External configuration progress

- The exact personal Developer ID Application identity was verified, exported
  alone into an encrypted PKCS#12 and saved as workflow secrets. Temporary local
  exports were removed after the web editor's saved masked values were reloaded.
- User supplied an existing ASC Team API key reference. It successfully lists the
  personal team's products/certificates and pinned Xcode26.3 (17C529). The three
  orchestration secrets have been encrypted into the GitHub repository.
- Dedicated tokyo-s2 profile muxhaven-release was created with existing Python
  runner image, 1CPU/1GiB, rootless workflow access and exact release labels.
- Initial target access404 was resolved by the user's permission change. The
  dedicated profile was started and reports healthy without credential errors.
  Other profiles were preserved.
- Root workspace Cloud onboarding completed for product
  BC8B0C6D-524D-46A9-9B90-AAF5A8410590 and workflow
  17A855A1-FA1C-4CC2-913A-94C6343EA3F7, pinned to Xcode26.3 (17C529).
- Six Cloud secrets were saved through App Store Connect and their masked values
  survived reload. The upload token is limited to MuxHaven Contents write and
  expires on 2027-01-23. The native Xcode editor rejected secret values; the web
  editor succeeded. Cloud uses a single-line Base64-encoded ASC private key.
- Workflow enabled with all four automatic start conditions explicitly null,
  manual tag prefix v0.1. only, and no manual branch or pull-request condition.
  The GitHub workflow variable is configured.

## Real v0.1.0 acceptance

Tokyo run [40104299802](https://github.com/bigtomcat6/muxhaven/actions/runs/40104299802)
used the dedicated runner and passed its release tests. It reserved v0.1.0 at
0f1af44f51c78085ef5681abe1bb2512282ae8e8, then stopped before starting Cloud.
GitHub's body-only draft PATCH reset its tag association to an untagged name;
an explicit tag/commit PATCH preserved it in a controlled probe. The Git tag
stayed on the reserved commit throughout that recovery.

Tokyo run [40104896112](https://github.com/bigtomcat6/muxhaven/actions/runs/40104896112)
repaired the owned draft and started Cloud build
43d61500-1ed1-47fd-ae2f-825b07e03fa2 at that original SHA. It failed before
compilation because the Cloud account UUID was compared with the separate
Developer ID team ID. PR6 corrects only that guard and its tests/documentation.

For this unpublished first-version bootstrap, the failed empty reservation was
explicitly rebound from 0f1af44f51c78085ef5681abe1bb2512282ae8e8 to
1116df9bd7dc328f67310e4936b56333fa6435c4. This is a documented exception to tag
immutability, not an automatic retry. Before rebinding, the exact failed build,
empty owned draft, absence of published releases and application-source equality
were verified. Original draft/tag/build/action evidence was preserved; the tag
update used an expected-old-SHA lease and the draft retains bootstrap history.
Automatic prepare/resume/retry still cannot change a reserved source SHA.

Tokyo run [40105783163](https://github.com/bigtomcat6/muxhaven/actions/runs/40105783163)
started Cloud build 2ac660d7-9b92-4f12-92b7-285b192ba8c2 at the corrected SHA.
Its first attempt stopped on stale source metadata immediately after tag
rebinding; its second attempt reused the same build after the source metadata
matched. The actual checkout was verified at 1116df9.

Swift package compilation passed in 35.58 seconds and test compilation in
13.42 seconds. The 562-test, 66-suite run failed after 199.141 seconds with
378 issues. Timing-bound process/monitor tests exceeded their deadlines, and
the large styled-history test took 140.957 seconds and received no frames.
That duration includes assertion reporting; neither contention nor natural
fixture exit has been established as the cause of the missing frames.

PR7 serializes test scheduling with `--no-parallel`, without filtering tests or
changing assertions or product timeouts. The unpublished empty reservation was
explicitly rebound a second time, from 1116df9 to
eb5bb255b8c6d795c053f5c088d350983c5e6ae3, with the same archived evidence,
application-source equality and expected-old-SHA lease checks.
Tokyo run [40107357597](https://github.com/bigtomcat6/muxhaven/actions/runs/40107357597)
started Cloud build 55156b12-3eed-4fdb-ac3b-80d05b5f88dc on that exact source.
Its second attempt reused the same Cloud build after stale initial source
metadata caught up. Swift build and test compilation passed in 35.90 and
12.91 seconds. HarnessLocatorTests passed in 17.477 seconds, including the
previously failing deadline checks. The last observed browser snapshot showed
HostRPCTests.blockedWriterHasABoundedQueueAndDisconnects starting; its freshness
was uncertain, so it does not establish that this test hung or never completed.
The build was canceled, confirmed COMPLETE/CANCELED at
2026-10-24T15:49:54.059Z. No full native pass was established by this build.

No blocking operation was established. A Cloud-only test
watchdog captures bounded symbolic thread stacks after 120 seconds without
output, and fails after 300 seconds without output or 1,200 seconds overall.
Its 19 initial behavioral tests use Python subprocesses only. It does not skip
native tests or relax their assertions. Cloud5 later verified runner sampling.

GitHub run 40106926484 remains an inconsistent queued metadata record with
zero jobs, check runs and artifacts. Its regular cancellation, force-cancel
and rerun responses disagree, and deletion is refused. Because workflow
disablement does not cancel existing requests, the release workflow was moved
to the exclusive muxhaven-dmg-release label and concurrency group. The runner
profile was stopped with no container or occupied slot, its single label was
atomically replaced with an exclusive backup, then it was started and verified
healthy. Image, CPU, memory, credentials and all other fields are unchanged.
The old muxhaven-release label must remain unavailable to isolate that frozen
request. Tokyo run 40112511394 verified runner29 online/busy with exactly
self-hosted,Linux,X64,tokyo-s2,muxhaven-dmg-release; the retired label is absent.

PR8 was merged as 8636b37420143ef8fce0d5f87df21446b7e30a8d. After verifying
the exact canceled Cloud run, empty owned draft, absence of published releases
and CI-only diff, the unpublished reservation was explicitly rebound a third
time from eb5bb25 to that commit using an expected-old-SHA lease. All history
and evidence were retained. Tokyo run
[40110279126](https://github.com/bigtomcat6/muxhaven/actions/runs/40110279126)
matched the new runner label and started Cloud build
99924df3-2d26-4bd1-a831-829eae160382 on the exact reserved source.
Its first orchestration attempt encountered provisional old SHA metadata;
its second stopped in a watchdog fixture when an empty readiness file became
visible before its PID was written. Readiness receipts now publish atomically,
with their assertions unchanged. Source-metadata settling now remains bounded
and unverified until the exact SHA matches, without another build POST.

Cloud4 completed all 562 tests in 66 suites in 455.201 seconds and failed with
four issues, all from the precmd/scheduled cases of
startupWaitsForPromptToRestoreTerminalDescriptors(restoration:). The terminal
readiness and startup-call files were absent at their immediate assertions;
the line-init case had no issue. The blocked-writer test passed in 0.006 seconds.
The build finished at 2026-10-24T16:21:27.234Z. Its bounded diagnostic said no
exact native test runner was found. SwiftPM6.2.4 source establishes that
macOS Swift Testing loads its bundle inside swiftpm-testing-helper, and XCTest
uses xctest. Both exact names are now covered by the existing SID ownership
checks. The new ownership regression first failed and then passed. Actual
Cloud stack capture with those aliases still requires a subsequent build.

The remaining zsh failure has a source-supported hypothesis: the zsh5.9
add-zle-hook-widget function checks that zsh/zle is already loaded, while the
startup guard previously checked only the enabled ZLE option. In .zlogin the
module can still be unloaded. Registration then fails and the immediate
fallback rejects the prompt plugin's temporary redirected descriptors. The
line-init fixture explicitly registers a widget first, loading the module;
this matches its distinct passing result. The correction explicitly loads
zsh/zle before registering the one-shot callback. All native assertions remain
unchanged; only the subsequent Cloud run can confirm the hypothesis.

While this release was being prepared, main independently received terminal
viewport/sidebar changes in commit 3dbefdb590e7d0bee5f88e25099954162a2c98cf.
The first release continues to use its selected application snapshot with the
targeted zsh startup correction. Candidate
2b1811911b3809c6fff507109c0ca8d1b4947b4d was created from explicit commit
8636b374 by applying only the reviewed CI and zsh corrections. Independent
review verified the seven changed files against PR10, with all other app
source preserved. The fourth controlled unpublished rebind retained the failed
Cloud4 history and expected-old-SHA lease. Concurrent UI changes are excluded;
the exact tag SHA and Cloud source receipt determine the distributed source.

Tokyo run [40112511394](https://github.com/bigtomcat6/muxhaven/actions/runs/40112511394)
passed all 92 orchestration checks and source-metadata settling without retry.
It started Cloud5 ff2daed1-ea76-4049-afb2-5f1211be34af at that exact candidate,
with required Archive action c7154ac3-06ca-41f8-8b19-69b548ef5a3d.
All 562 native tests across 66 suites passed in 388.667 seconds. All three
startup restoration cases passed in 1.337 seconds, confirming the zsh correction.
The watchdog found the real native runner and captured the finite styled-history
stress test executing fullResync/VTWriter work; the earlier status-events browser
tail did not identify its active test or establish a hang.

The first archive attempt then failed because Xcode required approval of
SwiftTermBuildInfoPlugin from the already pinned SwiftTerm dependency. The
post-build hook correctly rejected the failed archive before importing signing
material. The correction installs an approval for only this plugin at revision
37cc25eeb8f3a06a86b2f13179d3c570d61cf478 after checking the committed package
pins. Plugin fingerprint validation remains enabled. The per-plugin CI trust
file approach follows the [SwiftPM maintainer's guidance](https://forums.swift.org/t/how-do-i-get-xcode-to-programmatically-trust-a-specific-build-tool-plugin-for-ci/61331).

PR11 merged as 936e1d7d823dccc929340e7635f437d4d6e0eae0. Its CI/docs patch
was applied alone to candidate c1fbd5ae366f925d1a8236730bfb022fc7bce706,
preserving all application code from the passing Cloud5 candidate. The fifth
controlled unpublished rebind retained all previous failure history and checked
the empty draft, terminal Cloud build and expected-old tag lease.

Tokyo run [40114058371](https://github.com/bigtomcat6/muxhaven/actions/runs/40114058371)
started Cloud6 54f91b32-4d54-4301-965c-b3543f359dc1 on that exact candidate.
Its orchestration log stopped at 2026-10-24T17:00:30.339Z because provisional
source metadata contained an invalid SHA; the invalid value itself was not
retained. Cloud subsequently reported the exact reserved SHA and continued.
The bounded settling loop now also covers an empty string, while
malformed nonempty SHAs and terminal mismatches remain failures. No repeated
build POST is used to resolve provisional metadata. This is a defensive
compatibility correction, not proof of the unknown initial response value.

Cloud6 successfully installed the exact plugin approval and compiled the plugin
in both Swift builds. Its native suite then stopped producing output for 300
seconds; the watchdog failed the run with exit124 at
2026-10-24T17:09:18.374Z. Its symbolic stack identified
HostServiceProcessTests.independentExecutableRetainsPTYAcrossClientExitAndRefusesDuplicateOwner
inside its defer cleanup, blocked in Foundation Process.waitUntilExit. This is
distinct from Cloud5's finite styled-history work. The asynchronous fixture
contains unbounded synchronous waits after suspension; the stack establishes
the blocked cleanup call, but does not prove an application Host deadlock or
whether the child remained alive. Cleanup now uses bounded waits on only the
Process instances owned by the test, retaining all business assertions and the
one-minute suite limit. Crash and duplicate exit waits have a five-second limit;
defer cleanup uses TERM, 250ms grace, then owned-child KILL and a one-second exit
confirmation if needed. Unconfirmed cleanup records a test issue.
Archive, signing and notarization were not reached by Cloud6.

PR13 merged as 1a1704c84a8d91a64ee8d1cf5bbed3e9549f4ee7. Its CI/test/docs
patch alone was applied to candidate bab4d3f0a4f3ddb83ca93f0eb4f4423e2dbfeedf,
again preserving all application code. The sixth controlled unpublished rebind
retained the previous Cloud failure and assertion checks. Git push succeeded,
but an immediate REST tag read was stale, so the procedure stopped before
changing the draft. After Git and REST both confirmed the new tag, a separate
guarded completion advanced only the unchanged old draft and retained history.

Tokyo run [40115579529](https://github.com/bigtomcat6/muxhaven/actions/runs/40115579529)
passed all 106 policy tests and started Cloud7
c3b5f637-3520-4ce2-9dd0-e1e2c3fc01dc on that exact candidate. All 562 tests
across 66 suites finished in 397.944 seconds with exactly one issue:
launchArgsPrintsPortThenArguments measured 255.864417ms against its 250ms limit.
All functional output assertions passed. HostServiceProcessTests passed in
0.842 seconds, confirming the bounded fixture correction in this run.

One explicit full retry used the identical tag and source, with no code,
threshold or prewarming change: Tokyo run
[40116448070](https://github.com/bigtomcat6/muxhaven/actions/runs/40116448070),
Cloud8 31844285-ac7d-4eb1-92b7-8ea6f9cad5f0. Tokyo's 106 policy tests passed.
The Hook gate failed again at 253.786041ms. The native runner later aborted;
there is no completed full-suite result for this run. No additional blind retry
was made. A test-only phase diagnostic preserves the original spawn-to-reap
measurement and limit, recording run-return, passive termination notification
and wait-return times without installing a terminationHandler or launching an
extra process. Notification delivery is not a kernel exit timestamp; an absent
notification remains unavailable, and no fixed Foundation polling interval is
assumed.

Cloud8's crash was the actual swiftpm-testing-helper runner, not an intentional
fixture child. It threw NSGenericException, "Task created in a session that has
been invalidated", at 2026-10-24T17:38:36.1455Z. The exception and faulting stack
both reached URLSession task creation, bytes(for:delegate:), OpenCodeMonitor
consume and run. The old stop method canceled and discarded task handles
without awaiting completion, and consume created a request before checking
cancellation. Test owners invalidate the injected session after awaiting stop,
so canceled queued work could still create a task after invalidation. The
correction makes stop a drain barrier for all concurrent callers, retains join
handles until quiescence, and checks cancellation/stopped state before request
creation. Its internal invalid-port shutdown must not join its own run task.
Regression coverage and the complete native suite remain Cloud gates.

PR14 merged as aadc8d82ffb3cbb35af7a8accee2d67c352804c6. Its reviewed
monitor/test/docs patch alone was applied to candidate
66530f14d34987614d865fd5dd6a34d1d201d579. The seventh controlled unpublished
rebind verified the empty owned draft, terminal failed Cloud8, unchanged
application snapshot outside that correction and no active Cloud run. Git and
REST tag reads converged before the explicit draft identity update; previous
failure history remains recorded.

Tokyo run [40118322534](https://github.com/bigtomcat6/muxhaven/actions/runs/40118322534)
passed all 106 policy tests in 24.383 seconds and started Cloud9
1d3638aa-1c7a-4e54-95ff-75cf472aa24c on that exact candidate. All 565 native tests across 66 suites passed in 398.925 seconds. The three new
stop regressions passed in 0.045, 0.035 and 0.001 seconds. Hook's unchanged
250ms gate passed at 247.452042ms; run-return was 3.5895ms and passive
termination notification was delivered at 247.440084ms. These are Foundation
observation times, not kernel exit timestamps, and do not establish a stable
latency bound or a fixed polling interval. The earlier timing failures remain
part of the release evidence.

Pinned plugin approval now passes Xcode archive validation. Archive instead
failed on MuxHavenHook/main.swift:23 (isLocalFileURL is package-inaccessible)
and :49 (IngressDirectory not found). The actual archive compiler invocations
show MuxHavenIngress and MuxHavenCore using `-package-name repository`, while
the native Hook invocation has no package identity. The SwiftPM executable
already belongs to that package; the release wrapper must match that identity
without widening package APIs. The archive failed before distribution signing;
the post-hook correctly refused packaging.

The wrapper now sets Xcode's Package Access Identifier (`SWIFT_PACKAGE_NAME`)
from `$(SRCROOT:dir:standardizepath:file:lower:c99extidentifier)`. Read-only Xcode
26.3 settings probes resolve the actual worktree to `release_ci_v0_1`, a Cloud
checkout to `repository`, and `/tmp/My.App-Repo/release` to `my_app_repo`.
Normalizing the parent path before taking its file component removes the
trailing slash; taking `file` preserves dots until identifier mangling.
This follows SwiftPM's lowercase local package identity and C99 mangling, while
keeping package API visibility and application source unchanged. Native archive
verification remained pending in Cloud at this stage.

PR16 merged as 16d545687deffc1d3599c3b8b2b42887a81e820b; its configuration
patch alone was applied to candidate c0f25f8296c8c79938fed97478ca0cf531ba35a0.
The eighth guarded unpublished rebind preserved all app/test source and pins,
retained failure history and verified tag convergence before draft identity.
Tokyo run [40119717531](https://github.com/bigtomcat6/muxhaven/actions/runs/40119717531)
then failed in Python policy tests before reservation/start steps, so no Cloud10
was created. One watchdog fixture returned zero with the five expected stderr
bytes plus the watchdog's legitimate diagnostic-budget notice. Its 80ms sampling
threshold equals its 80ms write interval; interpreter startup or scheduling may
legitimately start the auxiliary diagnostic, whose separate 200ms test budget
can expire on the one-CPU runner. The fixture now accepts zero or one exact
budget notice while retaining exact payload bytes, empty stdout and zero exit
status checks; duplicate notices and all other bytes still fail. No fixture,
production watchdog or native timing threshold changes. This main-only test
correction does not require moving the reserved candidate or its tag. The full
106 Python policy tests passed locally in 6.433 seconds after this correction;
the next Tokyo execution remains the remote verification gate.

PR15 separately added the current main-only SessionContextBar source references
and merged as ea41eebbed77eb47ebed516dca629395de5e73d4. Its four source-list
entries were intentionally excluded from the first candidate, which has no such
view file. Main's 27 GUI source files are all represented in the archive project;
first-candidate coverage remains 26/26.

PR17 merged as 4745c5ff95ea0336be6ff8525b1d2c225465ea59. Tokyo run
[40120103692](https://github.com/bigtomcat6/muxhaven/actions/runs/40120103692)
passed all 106 policy tests in 13.265 seconds and resumed the unchanged reserved
candidate c0f25f8296c8c79938fed97478ca0cf531ba35a0. Cloud10
5780ce9f-d8d8-4ed0-a2bf-9bdfaabbeabd passed all 565 native tests across 66
suites in 377.031 seconds. Hook's unchanged 250ms gate passed at 168.991792ms;
run-return was 5.408917ms and notification was delivered at 168.978667ms.

Actual archive commands now use matching `-package-name repository` for Core,
Ingress, Host, Hook, HostService and Mac. The remaining failure occurred in the
archive source-provenance phase: the shell interpreted `$(SRCROOT)` as command
substitution, so Python tried opening `/write-source-provenance.py` and failed.
Use `${SRCROOT}` in that shell command while retaining Xcode build-setting
syntax in project path fields. A policy regression executes the checked-in
phase command with an exported source root containing spaces and an unrelated
working directory, verifying the real provenance receipt. It remains a Python
and shell check; native archive/distribution verification stays in Cloud.
The new test reproduced the old command-substitution failure before the fix,
then passed with the corrected command. All 107 policy tests passed locally in
6.458 seconds; independent review and project semantic comparison found only
the intended shellScript change.

PR18 merged as e82da1760478a5b2037bc80cd891607cd33d8601. Its patch plus the
reviewed PR17 fixture correction alone produced candidate
a47673d59761b83dd57ac034f6e5dda3bc50c46d. The ninth guarded unpublished rebind
retained all failure history, verified no active Cloud run and the empty owned
draft, and kept every application/native-test source and pin unchanged.

Tokyo run [40121479546](https://github.com/bigtomcat6/muxhaven/actions/runs/40121479546)
passed all 107 policy tests in 12.474 seconds and started Cloud11
f4080f4d-36b4-475b-986e-dfef729be952 on that exact candidate. All 565 tests
across 66 suites completed in 396.642 seconds with exactly two issues: Hook
launch-args took 252.152791ms against 250ms, and the non-hanging virtual startup
case failed a waitUntil condition. There was no crash. Hook run-return was
4.6555ms; Foundation notification was 252.139125ms. This does not identify
whether time was spent in child execution or Foundation's earlier delivery
path. No blind same-source retry was requested.

The next test-only observation adds an independently scheduled process-exit
notification callback after run-return, retaining the original wait-return
endpoint, assertions and two-second deadline. The callback records only a locked
time; it never reaps, waits or changes Process.terminationHandler. Registration
can lag activation, cancellation is asynchronous, and libdispatch can synthesize
exit events for zombie/invalid registrations. Missing or late delivery is
inconclusive; no callback is a kernel timestamp, exit status or reap proof.

The monitor case finished both arguments in 2.071 seconds with one issue. The
Cloud log reports only the helper's line, with no request/waiter counts; its
exact failed predicate is unknown. A source-supported scheduling inference is
that advancing from 3.5 to 14.999 seconds wakes a 7.5-second backoff, but its
queued retry need not finish before the next 1ms advance fires the startup
timer. Lost notifications from that retry can then race the timer; later retries
are already allowed to emit another lost signal. The fixture now explicitly
waits for request five and the next registered backoff before crossing 15s.
This strengthens phase synchronization while preserving every original deadline
and assertion. waitUntil also forwards its call-site SourceLocation. Native
verification remained pending at this stage; the inference is not claimed as an
observed cause.
Cloud11 did not execute archive or validate the provenance correction.

PR19 merged as 6f6037f217a169cbad3690317a104563d218ad58. Its reviewed
native-test/docs patch alone produced the final candidate bf25b1d5. The tenth
controlled unpublished rebind verified the failed Cloud11, empty owned draft,
exact test-only allowlist, preserved assertions/timing values and all unchanged
application/Cloud script bytes. Git and REST agreed before the explicit draft
identity update; history was retained. After this release was published, that
bootstrap exception is closed: the published tag is immutable.

Cloud12 completed the entire pipeline. Its scheduled exit-event callback was
207.748875ms, Foundation notification 207.793083ms and wait-return 207.804833ms.
This passing sample shows no large interval between those observations; it does
not establish a stable latency bound or prove a cause for earlier timing failures.
The virtual startup checkpoint and all three monitor drain regressions passed.
Archive completed in 1 minute 16.7 seconds, including the corrected provenance
phase. Personal Developer ID signing, app ZIP notarization/stapling, DMG creation,
signing/notarization/stapling, mounted-app validation and all three uploads passed.
Cloud and its required action completed SUCCEEDED at 2026-10-24T19:08:41.056Z.
Tokyo independently downloaded and verified the final assets before publishing
at 19:09:01Z; GHA16 completed SUCCESS at 19:09:06Z.

A separate fresh download was checked read-only: size/SHA256/SHA256SUMS/manifest,
exact receipt, Applications shortcut, signatures/team/runtime/timestamps for all
code, arm64/minos 26.0, app/DMG staples, Gatekeeper and disk-image integrity.
All 24 commands returned zero. The local Gatekeeper commands reported
`override=security disabled`, so clean-Mac enforcement remains unverified.
The temporary read-only mount was detached, and no app installation or launch
occurred. This does not replace real GUI/session/update acceptance.
Cloud recorded five nonblocking warnings: two unused `drop(_:on:)` results,
deprecated `posix_spawn_file_actions_addchdir_np`, deprecated `Text` concatenation,
and missing LSApplicationCategory metadata. No error issues remained.
The dedicated Tokyo service remains enabled and healthy with no
managed container or occupied slot; unrelated profiles were left unchanged.
