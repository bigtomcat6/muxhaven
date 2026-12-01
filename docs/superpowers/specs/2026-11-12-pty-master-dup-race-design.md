# PTY master duplicate race

Date: 2026-11-12
Status: Option 1 approved on 2026-11-12 and implemented on `fix/pty-master-dup-race`.
Product baseline: `e96f6362d3c3708ce976cda6444423fc2b1ff904`.

## Problem

`HostedTerminal.State.init` reads SwiftTerm's `LocalProcess.childfd` and then
duplicates that number with `fcntl(F_DUPFD_CLOEXEC)` to keep its own PTY master
for the approved TIOCSIG ending. SwiftTerm can close the number in between. If
another descriptor takes the number first and that descriptor is guarded, the
kernel raises `EXC_GUARD` and terminates the process. In production that process
is the background Host, so every terminal ends.

The post-duplicate check (`process.childfd != fd`) correctly prevents signaling
an alias. It cannot undo the duplication itself, and the existing comment assumes
the duplication is harmless. On macOS it is not.

## Evidence

These are retained reports from the earlier investigation, not new runtime
verification. The crash reports, private probe and reported RED runs were not
reopened or repeated for this revision. Source claims below were checked against
the product baseline and a clean SwiftTerm checkout at the exact pinned revision.

- One `swift test` run on another branch was killed in
  `ManagedHostPolicyTests.evictionBeforeInitialManagedRouteStillCommitsAndEnds`
  with `EXC_GUARD / GUARD_TYPE_FD / DUP`, guard `0x08fd4dbfade2dead`, stack
  `fcntl` ← closure #1 in the default argument `duplicateMaster` of
  `HostedTerminal.State.init`. That test launches many silent, immediately
  exiting children (`/usr/bin/true`, `sh -c "exit 0"`) while other suites open
  SQLite in parallel.
- A second full parallel `swift test` run (2026-11-12, local crash report, not
  committed) was killed in
  `PTYTerminationTests.fastExitDuringAcquisitionDiscardsDuplicateWithoutSignaling`
  on queue `MuxHaven.test.fast-dup`: `EXC_GUARD / GUARD_TYPE_FD / DUP` on fd 74,
  same guard, stack `fcntl` ← that test's own `duplicateMaster` closure ←
  `HostedTerminal.State.init`. The test waits until the PTY number is closed and
  then duplicates it, so under parallel load it duplicates whatever SQLite
   descriptor took the number. That investigation reported crashes in 2 of about
   5 full parallel attempts.
- Earlier local probe on the investigation Mac (scratch C program, not committed): after
  `sqlite3_open_v2` and a WAL write, system SQLite holds the database, `-wal` and
  `-shm` descriptors with guard flags `0xf` (close, dup, socket IPC, fileport) and
  close-on-exec already set. `fcntl(F_SETFD, FD_CLOEXEC)` on one succeeds.
  `fcntl(F_DUPFD_CLOEXEC)` kills the process (exit 137); the crash report reads
  "DUP on file descriptor 3 (guarded with 0x08fd4dbfade2dead)", the same guard
  as the test crash.
- The Host opens SQLite at run time: `SessionStore` (WAL, three guarded
  descriptors per connection) and `OpenCodeRecoveryMetadata` (read-only, on
  demand).
- The earlier regression-test report on then-current `main`: three of three
  runs fail. The PTY's number 12 is reused by an unrelated file and the Host holds fd 14,
  a duplicate of that file: `aliases(of: unrelated) → [3, 12, 14]`, expected
  `[3, 12]`.

## Cause

Pinned SwiftTerm `37cc25eeb8f3a06a86b2f13179d3c570d61cf478`, in order:

1. `startProcessChecked` publishes the primary descriptor N under its session
   lock and starts `TerminalIOPipeline` on N.
2. At the product baseline, the Host attempts `runtime.registerTerminalOwner`
   after checked launch, then reads `process.childfd` (taking and releasing the
   lock), sets `FD_CLOEXEC` on the returned number N and duplicates N.
3. Meanwhile a child that exits or closes its terminal without writing a byte
   produces read EOF. `pipelineDidReachEOF` sets `childfd = -1` under the lock,
   both pipeline workers exit, and `closeDescriptorsIfNeeded` closes N.
   Nothing on this path waits for the terminal queue. Output would: SwiftTerm
   delivers it with `dispatchQueue.sync` onto the terminal queue, which
   `State.init` occupies, and the worker that delivers holds N open. The child
   exit source also targets that queue. Normal silent EOF can therefore close N
   during `init`; the separate pipeline startup-failure path also needs auditing.
4. Any thread can then allocate the lowest free number, N.
5. The Host's `F_DUPFD_CLOEXEC` on N duplicates that descriptor. A guarded one
   ends the Host. An unguarded one (another subsystem's file, pipe or socket) is
   kept as `unsignaledMaster` until the reap callback, and the preceding
   `F_SETFD` has added close-on-exec to it.

Silent immediate exits are ordinary: an `execve` failure in SwiftTerm's child is
`_exit(127)` with no output, and commands such as `true` or a wrapper that fails
quietly behave the same way.

## Selected design: option 1

Preserve launch-time acquisition and the approved foreground ending from
`docs/superpowers/specs/2026-10-19-phased-delivery-design.md`, section 4.
Move the lifetime-sensitive operation into SwiftTerm, which owns the primary.
No acquisition occurs in `dataReceived`; output and synthetic screen feeds are unchanged.

### Public duplicate contract

Add this API to `LocalProcess`, using its existing `Result`/`LocalProcessError` style:

```swift
public func duplicatePrimaryDescriptor() -> Result<Int32?, LocalProcessError>
```

- `.success(fd)` transfers one new, nonnegative `FD_CLOEXEC` duplicate to the caller.
- `.success(nil)` means no primary is published; it is not a duplication error or proof of child exit.
- `.failure(.descriptorDuplicationFailed(errno))` reports a real `F_DUPFD_CLOEXEC` failure.
- Add `descriptorDuplicationFailed(Int32)` to the existing typed error enum.
- Accept `.running` or `.terminating` with `childfd >= 0` under the existing session lock.
- `.idle` and `.starting` have no published primary and return nil.
- `.exited` atomically unpublishes the primary in `childDidExit`; it and `.windingDown` return nil, even during a live pipeline drain.
- EOF can unpublish the primary while the phase remains running or terminating; those calls also return nil.
- Check publication, perform `fcntl(F_DUPFD_CLOEXEC)` and capture a failing errno inside the same lock scope.
- Never read under the lock and duplicate after unlocking; do not recheck a raw number afterward.
- A successful duplicate remains caller-owned even if EOF or child exit immediately follows.
- The caller closes that duplicate exactly once, without retrying `close` after an error, including EINTR.
- The API never closes or transfers SwiftTerm's primary and never waits for output or child exit.
- Expose no public borrowed-fd callback or test-supplied raw descriptor operation.

The duplicate syscall is the successful acquisition's linearization point.
Invalidation takes the same lock, so either acquisition completes on the owned
primary before invalidation, or the API observes no publication and never touches
its former number. Existing `childfd` remains a borrowed diagnostic property, not
authority for an unlocked duplicate, flag mutation or signal.

### Primary invalidation and close ownership

The pinned sources are `Sources/SwiftTerm/LocalProcess.swift` and
`Sources/SwiftTerm/TerminalIOPipeline.swift` in SwiftTerm, not MuxHaven files.
`childfd = -1` is the unpublished state. Every published-primary close must be
preceded by that state change under the session lock, after any lock-held duplicate finishes.

| Path at the pin | Required ownership/order |
| --- | --- |
| Normal EOF/HUP/read error (`LocalProcess:816–822`, pipeline parse exit) | Keep identity-checked `pipelineDidReachEOF` invalidation before the parse worker exits; the last worker alone closes the primary. |
| Child exit (`LocalProcess:471–507`) | Keep phase change and invalidation in one session transaction, then drain/shutdown outside the lock. |
| `LocalProcess.deinit` (`386–455`) | Reset session publication under the lock before asynchronous pipeline shutdown; retain existing reap-locked child cleanup. |
| Pipeline `start()` failure (`TerminalIOPipeline:235–256`) | Reverse the current close-before-notify order: complete `sink.reachedEOF()` before marking workers finished, broadcasting completion or closing descriptors. No worker was spawned. |
| Explicit drain/shutdown, including before workers start (`109–130,276–312`) | Owning `LocalProcess` invalidates first through child exit or deinit; these paths must not introduce an independent published-primary close. |
| Last-worker/deferred worker destruction (`226–232,711–741`) | Keep exactly-once descriptor closure after the applicable EOF or owner invalidation above; a missing delegate after owner destruction is safe only because deinit already unpublished it. |
| Fork/setup failure before publication (`LocalProcess:605–629`) | Launch alone owns the unpublished primary, closes it once on failure and hands its child to the owned reaper; there is no published number for the API to acquire. |

On startup failure, notifying before the zero-worker/completion broadcast also
prevents a shutdown waiter from clearing the sink before invalidation completes.
Keep the existing EOF notification and checked-launch result for pipeline-start
failure; this change fixes order, not its error-reporting semantics.

Do not hold the session lock across delegate delivery, `dispatchQueue.sync`,
pipeline shutdown/drain joins, worker waits or child waits.
Do not hold the pipeline condition/sink lock while invoking its invalidation callback.
Keep generation/pipeline-identity checks; stale teardown must not unpublish a newer session.
This is a primary-ownership correction, not a lock around all terminal I/O or a new resource framework.

### Primary close-on-exec

- In SwiftTerm, immediately after the fork helper returns, set `FD_CLOEXEC` on the still-exclusively-owned primary before publishing it or starting the pipeline.
- Preserve existing descriptor flags with checked `F_GETFD` and `F_SETFD` operations.
- Capture failure errno immediately and return the new typed `LocalProcessError.primaryDescriptorSetupFailed(Int32)` through checked launch.
- On either flag failure, SwiftTerm closes its unpublished primary once and uses its existing SIGKILL/owned-reaper startup cleanup; no monitor or pipeline owns it yet.
- Preserve the private write alias's atomic `F_DUPFD_CLOEXEC` acquisition and its DispatchIO cleanup ownership.
- Remove the Host's best-effort, unlocked `F_SETFD`; the Host never mutates SwiftTerm's borrowed number.

This does **not** make `forkpty` creation atomically close-on-exec. A concurrent
fork/exec can still inherit the primary between its creation in `forkpty`, the
parent's return through `PseudoTerminalHelpers.fork` (including deferred argument
cleanup), and the first successful parent `F_SETFD`. Closing that remaining window
would require a separate spawning/serialization design; it is not claimed here.

### Host acquisition and preserved ending

- `HostedTerminal.State.init` calls the new API at the existing eager acquisition point after checked launch/owner registration, before returning the launched State.
- Store a successful owned duplicate as `terminationMaster`; no output is needed.
- Treat nil publication, including EOF that won the race, as the existing no-master fallback, not a new launch error.
- On a real duplication error such as EMFILE, keep throwing `TerminalHostError.launchFailed`, remove routes, finish the changes stream and release `LocalProcess` to its owned-child cleanup.
- Never degrade a duplication failure into a visible launch with `terminationError` and no master.
- Remove `unsignaledMaster`, the post-duplicate `childfd` comparison and raw-primary acquisition; the API makes an ambiguous duplicate impossible.
- Close the owned duplicate on the existing real-reap callback or final-stage handoff, on the terminal queue.
- Preserve `LocalProcess.terminate()`'s direct-child SIGTERM and TIOCSIG SIGHUP immediately and every 250 ms through the owned master.
- Preserve TIOCSIG SIGKILL to the PTY's current foreground group from 3 s, never a cached PID/group.
- Preserve the 3.5 s record-ending handoff and `LocalProcess`'s direct-child reaper, including its 250 ms KILL escalation at that handoff.
- A silent, still-attached foreground descendant that ignores HUP/TERM must still be killed when the PTY remains valid and its master was acquired.
- Preserve the accepted survivor limit for descendants that ignore HUP and have left the terminal; do not extend it merely because no output was written.

This does not promise foreground-group ending after the PTY has actually gone
away. Earlier acceptance reported TIOCSIG returning success after read EOF
without killing a child that closed its terminal descriptors; the existing final
direct-child fallback still applies. Its bound is not a universal descendant-
lifetime guarantee. Nil publication is this existing limitation, not option 2b's
new output-dependent loss of capability while a silent PTY remains valid.

No Host protocol/wire, Core, Ingress, UI ownership or public `HostedTerminal` interface changes.
Do not add `feedOutput` or migrate synthetic `dataReceived` callers for this design.

## Dependency, trust and provenance boundary

Use an owner-approved fork based on exact revision
`37cc25eeb8f3a06a86b2f13179d3c570d61cf478` plus only the reviewed ownership patch
and its tests, pinned to an immutable published commit.
Do not absorb unrelated upstream changes. The earlier investigation reported
upstream main 84 commits beyond the pin; that inventory is historical, not a new
remote check or approval to repin to it.

The dependency source closure includes these owning inputs:

| Concern | Existing owning paths |
| --- | --- |
| SwiftPM dependency | `Package.swift`, `Package.resolved` |
| Native Xcode dependency and pins | `release/project.yml`, `release/MuxHaven.xcodeproj/project.pbxproj`, `MuxHavenRelease.xcworkspace/xcshareddata/swiftpm/Package.resolved`, `release/MuxHaven.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved` |
| Explicit plugin trust and regression coverage | `scripts/release/cloud-upload.py`, `scripts/release/tests/test_cloud_upload.py` |
| Current release/performance guidance | `docs/runbooks/release.md`, `scripts/performance/README.md` |
| Generated performance manifest's dependency metadata | `scripts/performance/runtime-benchmark.py` creates `build-manifest.json` in its configured private work directory; its `swiftterm` revision must describe the new dependency, not the old hard-coded pin. |

All three resolved pin sets and both build-system declarations must agree on
the approved remote and immutable revision, without drifting unrelated pins.
Review the fork's package/plugin source and build inputs, including the unchanged
`SwiftTermBuildInfoPlugin`, before approving its new fingerprint.
Trust only that exact package identity, plugin target, remote and commit.
Retain mismatched-pin, foreign-URL, conflicting-trust and malformed-file refusal
tests and the existing private-file/identity protections; never use wildcard
trust or disable plugin fingerprint validation.
Update current owning metadata, not frozen historical manifests or acceptance reports.

**Build-key integration input:** at the specified product baseline,
`Packages/MuxHavenCore/Sources/MuxHavenCore/RuntimeBuildIdentity.swift` and
`scripts/app/write-runtime-provenance.py` record commit/dirty provenance, not a
dependency-content `hostBuildKey`; no such manifest contract is present there.
Do not claim that contract is already verified or add a new wire/schema in this
fix. If integrating with separately approved Host build-key work, the integration
owner must identify its owning revision/source before planning and ensure the new
dependency content participates in its existing source-closure key. This source
mismatch is returned for review, not silently resolved by importing another branch.

The user has approved this planned dependency scope but has not supplied or
authorized a fork destination URL, repository creation or publication.
No fork or patched commit is claimed to exist.
Changing dependency pins is blocked until the owner approves the destination
and any required creation/publication, and a reviewed published commit and
plugin-trust approval are available. An upstream proposal may follow the approved
local patch; creating or publishing one is not part of this design revision.

## Validation design

- Preserve the close/reuse regression's real RED negative control: on the original implementation it compiles and observes an unwanted alias, not a missing-new-API compiler error. The existing dirty test draft is not approved product implementation or new execution evidence.
- Use a private gate and silent child to order EOF/close, reserve the freed number with a duplicate of an unrelated file the test owns, then assert no Host alias, no master for the invalidation-wins case and the correct eventual child result.
- Reserve with `F_DUPFD_CLOEXEC` from the owned unrelated descriptor; only act on the returned descriptor. Never `dup2` over an unreserved destination or duplicate/close a number merely observed to be free.
- In SwiftTerm contract tests, control both orders around the lock-held syscall: acquisition wins and returns this PTY's owned CLOEXEC duplicate; invalidation wins and returns nil even after number reuse.
- Use internal test-only synchronization/fault seams if needed, not public raw-fd callbacks. Do not wait for EOF to finish while a test pauses inside the session lock that EOF needs.
- Drive concurrent EOF and child-exit paths through the real owner; results are only an owned PTY duplicate, nil publication or a typed duplication errno, never another resource.
- Verify lifecycle linearization for pipeline-start failure, shutdown/drain, deferred destruction and unpublished setup failure, including exactly-once close/reap cleanup and no queue/lock deadlock. Timing-only stress is not proof of the ownership order.
- Cover checked primary-flag failure and duplicate errno propagation without leaking a primary, write alias, owned duplicate or child.
- Replace the unsafe logic in `fastExitDuringAcquisitionDiscardsDuplicateWithoutSignaling` and `acquisitionRacingEOFHoldsUnsignaledDuplicateUntilReapCallback`: one deliberately duplicates a closed number and both encode the removed ambiguous state. Preserve or strengthen ownership assertions, not that wrong state.
- Keep `launchDuplicationFailureUsesOwnedProcessCleanup` throwing and exercising actual owned-child cleanup; retain `ioctlFailureIsRecordedWithoutInventingAnExit` using only a deliberately owned fault descriptor/result.
- Keep 200 ms first-HUP, 700 ms foreground ending, 3 s escalation, repeated-request deadline, reap cancellation and 3.5 s final-handoff bounds. Do not substitute direct-child record ending for foreground descendant death.
- Add a silent parent with a still-attached foreground descendant inheriting ignored HUP/TERM. Establish readiness over a private control channel, prove both are alive/attached before termination and that `terminationMaster` exists without any PTY output, then verify the descendant dies through foreground ending. Use owned, unconditional failure cleanup.
- Keep existing `PTYReadEOFTerminationTests` adversarial children silent and their final-stage assertions unchanged; do not add readiness output to make acquisition work.
- Replace test-fixture raw `state.process.childfd` duplicates (`Shell.cleanupMaster`, `pendingOwnerTeardownReleasesStateAfterActualReap`) with duplicates of already-owned `terminationMaster` on its owning terminal queue, or the new locked API.
- Existing synthetic `dataReceived` callers keep their screen/presentation behavior; no output-feeding refactor is required for acquisition safety.
- Future implementation validation includes SwiftTerm's focused lifecycle tests, MuxHaven `swift test` and `swift build`, and pin/trust regression checks via `python3 -m unittest discover -s scripts/release/tests -v`. Preserve the release runbook's native same-SHA acceptance boundary; these are not checks performed by this revision.
- Keep the supported Unix/Linux compile boundary for the new API. Linux has no MuxHaven TIOCSIG parity claim; compile evidence is not macOS runtime acceptance.

## Alternatives not selected

Option 2b (duplicate during genuine SwiftTerm output delivery) is **not selected**.
Its three behavior trade-offs were not approved: acquisition waits for output;
a silent still-attached foreground descendant ignoring HUP/TERM can survive;
and duplication errors become a visible fallback launch rather than throwing.
The silent `/bin/sh -c 'trap "" HUP TERM; /bin/sleep 100; :'` counterexample is
source-derived, not a new probe: direct-child-only cleanup can leave sleep alive.

Prior P1/P2 cross-review identified two independent problems: a manual
`dataReceived` call does not hold the genuine pipeline worker's descriptor
lifetime, and bounded direct-child cleanup does not establish descendant death.
Option 1 closes these design findings by rejecting output-callback acquisition
and the survivor/failure changes, not by weakening tests or adding PTY output.

Pre-pipeline duplicate handoff adds an unnecessary API for the same fork cost.
Dropping TIOCSIG, identity/guard prechecks, moving a raw acquisition earlier,
opening the slave or `/dev/fd/N`, and gating every exec do not provide this small
owned-primary contract or preserve the approved behavior; they remain rejected.

## Relation to the anonymous alias issues

An earlier full parallel run on the review branch reportedly recorded about 31
unnamed PTY/lock alias issues from the cleanup checks in
`PTYReadEOFTerminationTests`, which count descriptors in the whole test process
that alias the test's PTY or lock file. The earlier investigation identified this
acquisition and the test fixtures above as raw-number duplication sites; this
revision does not establish an exhaustive runtime inventory. A duplicate taken after
reuse aliases whatever took the number, including another test's lock file or
PTY, and is held until that terminal's reap callback, or up to the 3.5 s final
stage. So this race can produce exactly that kind of report. SwiftTerm's private
write alias, closed asynchronously after reap, can also outlast the 1 s PTY
wait under load. The retained summary has no descriptor identities, so the
shared cause is plausible but unproven. After the fix, the review branch's
identity diagnostics can confirm or exclude it.

## Out of scope

- Production changes, implementation-plan authorship, dependency fetching and external repository creation/publication in this revision.
- Unrelated upstream repinning, generic descriptor frameworks, output-delivery refactoring or new protocol capabilities.
- Atomically eliminating the remaining `forkpty`-to-CLOEXEC inheritance window.
- New runtime probes, tests/builds, GUI/Host operations or claims of macOS/Linux runtime acceptance.

## Decision requested

The written option-1 design was approved on 2026-11-12; its implementation plan
awaits review. Do not ask the user to choose option 1 versus 2b again.

Supply the owner-approved fork destination and authorization boundary for any
creation/publication before dependency changes. A reviewed immutable published
commit and explicit plugin-trust review remain subsequent prerequisites to pinning.
Resolve the build-key source mismatch above with the integration owner before
planning any claimed dependency-content-key integration; this design authorizes
no new build-key subsystem or wire change.
