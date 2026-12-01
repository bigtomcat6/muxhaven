# PTY Master Duplicate Race Implementation Plan

> **For agentic workers:** After execution approval, use `implementer` for each settled task and an independent `reviewer` at its gate. Use the available `test-driven-development` and `verification-before-completion` skills; no additional skill installation is required. Steps use checkboxes. This document authorizes no execution, commit, network operation or fork publication.

**Goal:** Acquire the Host's ending master without touching a descriptor number after SwiftTerm relinquishes ownership, preserving silent-terminal ending and launch-error behavior.

**Architecture:** SwiftTerm owns primary publication, lock-held duplication and pre-publication close-on-exec setup. MuxHaven eagerly consumes the resulting owned descriptor and retains its existing foreground-ending/reaper lifecycle. Promote only the reviewed patch on the exact existing SwiftTerm base, with matching dependency pins and narrowly approved plugin trust.

**Tech Stack:** SwiftPM tools 6.2, Swift 6, Foundation/Dispatch, Darwin/Glibc PTYs, Swift Testing/XCTest, Python unittest, checked-in Xcode project; macOS 26+ arm64 application.

**Spec:** `docs/superpowers/specs/2026-11-12-pty-master-dup-race-design.md`, written option 1 approved on 2026-11-12.

## Global Constraints

- MuxHaven source baseline: `e96f6362d3c3708ce976cda6444423fc2b1ff904`, branch `fix/pty-master-dup-race`; do not import the separate Host-upgrades branch.
- SwiftTerm patch base: `37cc25eeb8f3a06a86b2f13179d3c570d61cf478`; only the approved ownership patch and its tests, not unrelated upstream changes.
- Public API: `public func duplicatePrimaryDescriptor() -> Result<Int32?, LocalProcessError>`.
- New errors: `descriptorDuplicationFailed(Int32)` and `primaryDescriptorSetupFailed(Int32)` in `LocalProcessError`.
- Running/terminating plus published `childfd >= 0` permits acquisition; idle/starting/exited/windingDown and EOF-unpublished states return `.success(nil)`.
- Publication check, `F_DUPFD_CLOEXEC` and failure-errno capture share the existing session lock with primary invalidation.
- Successful descriptors are caller-owned, nonnegative and `FD_CLOEXEC`; close each once, without retrying close, including EINTR.
- No delegate delivery, queue sync, pipeline join, worker wait or child wait under the session lock; no invalidation callback under the pipeline condition/sink lock.
- Checked `F_GETFD` and `F_SETFD` preserve primary flags before publication; failure closes the unpublished primary and uses existing SIGKILL/owned-reaper startup cleanup.
- Preserve the private write alias's atomic close-on-exec acquisition and DispatchIO cleanup ownership.
- Pipeline-start failure must complete EOF invalidation before completion broadcast or close; keep its existing checked-launch/EOF reporting semantics.
- Host acquisition remains eager after checked launch/owner registration, independent of PTY output; only nil publication uses the no-master fallback.
- Real duplicate failure, including EMFILE, throws `TerminalHostError.launchFailed`, removes routes, finishes changes and releases the process to owned-child cleanup.
- Preserve immediate direct-child SIGTERM and foreground TIOCSIG SIGHUP, repeated every 250 ms; foreground SIGKILL starts at 3 s.
- Preserve the 3.5 s final record-ending handoff and its direct-child reaper's 250 ms KILL escalation.
- Keep 200 ms first-HUP, 700 ms foreground ending, original repeated-request deadline, reap cancellation and existing read-EOF assertions/timeouts.
- No output-dependent acquisition, `feedOutput` refactor, EMFILE fallback launch, cached PID/group authority, public raw-fd callback, new Host wire/Core/Ingress/UI ownership, or new dependency/framework.
- The remaining `forkpty` → parent `F_SETFD` inheritance window remains disclosed, not solved or claimed atomic.
- A descendant that left the terminal retains the existing accepted survivor limit; nil publication is not proof of child exit or a universal descendant-ending guarantee.
- Preserve user terminals, native/signing gates, launch-scoped settings and private-file protections; no global configuration changes or live-provider/private-capture probes.

## Review Focus

1. A silent child reaches EOF and another thread reserves its old number: no unrelated alias or flag mutation; Task 1/5 `acquisitionNeverDuplicatesADescriptorReusingTheClosedPTYNumber`.
2. Acquisition overlaps EOF, child exit or stale teardown: return only this PTY's owned duplicate or nil, with no deadlock/new-session invalidation; Task 3 contract tests and Task 5 acquisition-order tests.
3. Pipeline startup fails while shutdown waits: invalidate before close/completion and never close a subsequent reservation; Task 2 `startupFailureInvalidatesBeforeCloseAndShutdownCompletion`.
4. Primary setup or duplicate syscall fails: exact typed errno and owned close/reap cleanup, never a successful fallback launch; Task 4 flag tests and Task 5 `launchDuplicationFailureUsesOwnedProcessCleanup`.
5. A silent attached foreground descendant ignores HUP/TERM: eager master exists and the descendant dies at foreground KILL, not merely an ended record; Task 6 `silentAttachedForegroundDescendantIsKilledWithoutPTYOutput`.

## Authorization and execution boundaries

- Written-design approval authorized this plan only. Wait for plan/execution approval before writing product/test code, creating a local fork working copy or running tests/builds.
- Dependency resolution needs an approved execution/network scope; if required inputs are unavailable locally and network access is not authorized, stop rather than fetch implicitly.
- The owner deferred the fork destination while this plan was written; remote creation, pushing and dependency-pin changes were blocked until it was provided.
- Runtime inputs are `SESSION_TMP` (approved session temporary directory), `SWIFTTERM_SOURCE` (read-only clean exact-pin repository), and `WORK_DIR` (fresh execution-owned directory beneath `SESSION_TMP`, or an explicitly approved persistent directory).
- Later owner inputs are `FORK_URL` and explicit repository-creation/publication permissions. Do not infer an owner/repository from MuxHaven's GitHub owner or claim a fork exists.
- `PATCH_COMMIT` is the full immutable commit derived from the reviewed/tested local patch, after commit authorization; `FORK_IDENTITY` is the package identity verified from SwiftPM's metadata for the approved URL, not an assumed `swiftterm` basename.
- Task 5 cannot start adoption/pinning until the owner-approved destination contains that reviewed published commit and the exact plugin fingerprint has explicit approval.
- Local patch work in Tasks 2–4 may precede publication after local execution authorization. Remote creation and publication are separate explicit permissions, never implicit commit/push steps; no main/force-push operation is planned.
- Each task ends with evidence and independent review. Allow at most two implementer-fix/re-review rounds; stop for remaining material findings or changed ownership, behavior or deadlines. Ordinary compiler iterations are not review rounds; a compile failure is not a behavioral RED.
- Suggested commit boundaries follow task titles, but staging/committing requires separate authorization and exact-path staging. Never include pre-existing work implicitly. The planner performs no implementation or commits; `general` is not a routine executor.

## File Map

SwiftTerm paths below belong exclusively to the separately owned `WORK_DIR/SwiftTerm` repository, never a SwiftPM cache:

| Paths | Responsibility / task |
| --- | --- |
| `Sources/SwiftTerm/TerminalIOPipeline.swift`, `Tests/SwiftTermTests/TerminalIOPipelineTests.swift` | Start-failure invalidation ordering and exactly-once closure; Task 2. |
| `Sources/SwiftTerm/LocalProcess.swift`, new `Tests/SwiftTermTests/LocalProcessPrimaryDescriptorTests.swift` | Public locked acquisition, publication/lifecycle and checked primary flags; Tasks 3–4. |
| `Tests/SwiftTermTests/LocalProcessLifecycleTests.swift` | Existing real-child/relaunch/write-alias cleanup regression coverage; read/run, do not restructure. |
| `Package.swift`, `Plugins/SwiftTermBuildInfoPlugin/plugin.swift`, `Sources/SwiftTermBuildInfoGenerator/BuildInfoGenerator.swift`, `Sources/SwiftTermBuildInfoGenerator/TerminfoSource.swift`, `Sources/SwiftTermBuildInfoGenerator/XtgettcapTableGenerator.swift` | Read-only package/plugin/build-input review before fingerprint approval. |

MuxHaven paths:

| Paths | Responsibility / task |
| --- | --- |
| `Packages/MuxHavenHost/Tests/MuxHavenHostTests/PTYTerminationTests.swift` | Safe old-API RED, Host cleanup/acquisition and silent descendant tests; Tasks 1, 5–6; pre-existing draft gate below. |
| `Packages/MuxHavenHost/Sources/MuxHavenHost/Terminal/HostedTerminal.swift` | Eager API adoption and removal of ambiguous master state; Task 5. |
| `Packages/MuxHavenHost/Tests/MuxHavenHostTests/PTYReadEOFTerminationTests.swift` | Existing silent EOF/final-handoff guards; run unchanged in Task 6. |
| `Package.swift`, `Package.resolved` | Root remote, revision and package product identity; Task 5. |
| `release/project.yml`, `release/MuxHaven.xcodeproj/project.pbxproj` | Native remote and immutable revision; Task 5. |
| `MuxHavenRelease.xcworkspace/xcshareddata/swiftpm/Package.resolved`, `release/MuxHaven.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved` | Remaining two resolved pin sets; Task 5. |
| `scripts/release/cloud-upload.py`, `scripts/release/tests/test_cloud_upload.py` | Exact fork/plugin/fingerprint trust and refusals; Task 5. |
| `scripts/performance/runtime-benchmark.py`, `scripts/release/tests/test_native_project.py` | Current manifest revision and source-closure regression checks; Task 7. |
| `docs/runbooks/release.md`, `scripts/performance/README.md` | Current fork/revision guidance, without rewriting historical evidence; Task 7. |

No dependency-content `hostBuildKey` contract exists at this baseline. Do not create one or make its absence a blocker. Any later integration with separately approved build-key work requires that integration owner's actual owning revision; it is not a task here.

### Task 1: Preserve a safe, compiling old-implementation negative control

**Files:** `Packages/MuxHavenHost/Tests/MuxHavenHostTests/PTYTerminationTests.swift` only, after its ownership gate.

**Interfaces:** Existing State test seam `duplicateMaster: (Int32) -> Int32`; test `acquisitionNeverDuplicatesADescriptorReusingTheClosedPTYNumber() async throws`. No new API is needed for the old-code RED.

- [ ] After execution/directory approval, create fresh private `WORK_DIR` under approved `SESSION_TMP` (0700; refuse existing/symlink/overlapping destinations), or use the owner-approved persistent execution directory. No external writes are authorized by this plan-writing session.
- [ ] Record target HEAD/status, test bytes and full diff in private `WORK_DIR` evidence before editing. The incoming draft is **+112 lines**, SHA-256 `0d78f340ef05cc351138b7915587d2d3c97a16196c759f0de272deb1de65243c`; it is not approved implementation or new test evidence.
- [ ] Obtain the draft owner's reconciliation decision before changing this file: retain separately or explicitly authorize incorporating/revising it. Preserve its original bytes/diff externally; never reset, delete or silently stage it. If unresolved, stop this task rather than overwriting it.
- [ ] Review/prepare that named regression against the old initializer: silent child waits on a private FIFO, test releases it inside the old acquisition seam, observes EOF/close with non-mutating identity checks, and reserves the old number using `F_DUPFD_CLOEXEC` **from its owned unrelated file**. Only the returned descriptor may be duplicated/closed; retry owned reservations or fail setup if another thread takes the slot. Never `dup2` over an unreserved number or duplicate a merely observed free number.
- [ ] Assert the aliases of the unrelated file equal exactly its original descriptor and the test-owned reservation before queued reap delivery; assert `terminationMaster == -1`, eventual `.exited(code: 0)`, no termination error and no remaining Host alias. Record its descriptor flags before/after; the Host must not mutate them. Keep unconditional child/gate/descriptor cleanup.
- [ ] Run from MuxHaven root: `swift test --filter PTYTerminationTests.acquisitionNeverDuplicatesADescriptorReusingTheClosedPTYNumber`. Expected **behavioral RED**: old code compiles and retains an extra unrelated alias. Setup failure, compiler failure, crash or a missing symbol is not this evidence. Do not run the two unsafe old acquisition tests to obtain RED.
- [ ] Independently review the scheduling proof and safe reservation before proceeding; preserve the known RED as the negative control. GREEN belongs to Task 5, not a weakened assertion or an early MuxHaven API call. Commit this test-only checkpoint only if explicitly authorized, identifying its expected RED.

### Task 2: Fix SwiftTerm pipeline startup-failure close ordering

**Files:** SwiftTerm `Sources/SwiftTerm/TerminalIOPipeline.swift`, `Tests/SwiftTermTests/TerminalIOPipelineTests.swift`.

**Interfaces:** Existing `TerminalIOPipeline.init(fd: Int32, delegate: TerminalIOPipelineDelegate)`, `start()`, `shutdown()`, `drainAvailableAndShutdown(timeout: TimeInterval) -> Bool`. For deterministic startup failure, add only an internal initializer parameter `prepareDescriptor: @escaping @Sendable (Int32) -> Bool`, forwarded to the worker, defaulting to its existing `setNonBlocking`; do not expose it publicly.

- [ ] Recheck `SWIFTTERM_SOURCE` is clean at the exact base; record its HEAD/status outside that read-only source.
- [ ] Make the independent **local** copy with `git clone --no-hardlinks --dissociate --no-checkout "$SWIFTTERM_SOURCE" "$WORK_DIR/SwiftTerm"`; refuse an existing destination. `--no-hardlinks` alone does not materialize objects borrowed through the source's alternates; `--dissociate` copies those objects locally. Do not use shared objects/alternates, network clone, or edit/branch/commit inside `.build/checkouts`.
- [ ] Before branching, editing or testing, require `alternates=$(git -C "$WORK_DIR/SwiftTerm" rev-parse --path-format=absolute --git-path objects/info/alternates) && test ! -e "$alternates" && test ! -L "$alternates"` to exit 0. Any alternates file (even empty) or symlink fails this gate: STOP rather than delete it or use a cache-dependent copy.
- [ ] Verify the expected base commit is present in the destination's local object store with `GIT_ALTERNATE_OBJECT_DIRECTORIES= git --no-lazy-fetch -C "$WORK_DIR/SwiftTerm" cat-file -e '37cc25eeb8f3a06a86b2f13179d3c570d61cf478^{commit}'`; require exit 0 before branching, editing or testing. This check disables borrowed environment references and implicit fetching; on failure STOP without fetching or proceeding.
- [ ] Create branch `fix/pty-locked-primary` at `37cc25eeb8f3a06a86b2f13179d3c570d61cf478` in the new copy and verify the source HEAD/status remained unchanged.
- [ ] Add `startupFailureInvalidatesBeforeCloseAndShutdownCompletion() throws`: fail descriptor preparation on an owned PTY, pause the real EOF delegate outside condition/sink locks, start a concurrent shutdown waiter, assert the primary is still valid and shutdown has not completed while invalidation is paused. Release it; require one EOF notification, stopped workers and closed primary. Reserve the former slot from an owned file, repeat shutdown/drain/destruction, and require that reservation survives.
- [ ] Run in `WORK_DIR/SwiftTerm`: `swift test --filter TerminalIOPipelineTests.startupFailureInvalidatesBeforeCloseAndShutdownCompletion`. Expected RED on existing order: descriptor already closed or shutdown completed before EOF invalidation returned, not a timing/setup/compiler failure.
- [ ] Move `sink.reachedEOF()` ahead of zero-worker/completion publication and descriptor close on `start()` failure; invoke it with neither pipeline lock held. Preserve no-worker accounting and all existing shutdown/drain semantics.
- [ ] Add `shutdownBeforeStartClosesOwnedPrimaryOnlyOnce() throws`; repeated shutdown/deferred destruction must not close an owned reservation at the old slot. This standalone pipeline test owns the primary; LocalProcess owner invalidation remains Task 3's boundary.
- [ ] Add `drainBeforeStartClosesOwnedPrimaryOnlyOnce() throws` with the same reservation-survival assertion after drain, shutdown and deferred destruction.
- [ ] Run `swift test --filter TerminalIOPipelineTests` and `swift build` in the fork; expect passing selected tests and successful build. Independently review startup waiter ordering, ordinary EOF callback-before-last-close, deferred destruction and the prohibition on calling back under a pipeline lock.

### Task 3: Add the locked caller-owned SwiftTerm acquisition contract

**Files:** SwiftTerm `Sources/SwiftTerm/LocalProcess.swift`, new `Tests/SwiftTermTests/LocalProcessPrimaryDescriptorTests.swift`.

**Interfaces:** Produce public `duplicatePrimaryDescriptor() -> Result<Int32?, LocalProcessError>` and `.descriptorDuplicationFailed(Int32)`. Keep public initializer unchanged. Internal initializer parameter `duplicatePrimary: @escaping (Int32) -> Int32` controls the syscall in tests, defaulting to real `F_DUPFD_CLOEXEC`; it is separate from existing write-alias `duplicateDescriptor` and is invoked only inside the session transaction. Internal optional `preparePipelineDescriptor: (@Sendable (Int32) -> Bool)?` defaults to nil (unchanged pipeline construction); a supplied test closure forwards to Task 2's preparation seam, without exposing private session state or adding a public callback.

- [ ] Add a Swift Testing suite `LocalProcessPrimaryDescriptorTests`, guarded for supported macOS/Linux process sources, with private channels and real LocalProcess owners. Make the new declarations compile with a safe unpublished, always-nil initial acquisition result; this temporary checkpoint is never published. Missing-API compiler errors do not count as RED.
- [ ] Add `acquisitionWinsEOFRetainsOwnedCLOEXECPrimary() throws`: pause just before the real duplicate syscall under the session lock, request silent-child EOF without waiting for EOF completion, complete duplication, release the lock, then join EOF. Assert same PTY identity, different nonnegative fd, CLOEXEC, valid after EOF/child teardown, and one caller close. Include the `.terminating` acquisition case while the attached child still ignores TERM.
- [ ] Run `swift test --filter LocalProcessPrimaryDescriptorTests.acquisitionWinsEOFRetainsOwnedCLOEXECPrimary` in the fork; expected behavioral RED on the nil checkpoint: an active published primary did not yield an owned descriptor.
- [ ] Implement phase/publication validation, real duplicate and failing errno capture entirely inside `session.withLock`. Return nil for every unpublished/retired phase; do not recheck a borrowed fd outside it or transfer/close the primary.
- [ ] Add `eofWinsAcquisitionNeverTouchesReusedNumber() throws`: complete real EOF invalidation/close, safely reserve the old slot from an owned file, then call the API; expect nil, no duplicate-syscall invocation, no extra alias and unchanged unrelated flags. Use only test-owned returned reservations.
- [ ] Add `unpublishedPhasesReturnNilWithoutDescriptorOperation() throws`: idle and starting (gate delegate window-size setup before fork), exited during a controlled slow drain, and windingDown awaiting callback all yield nil. EOF while otherwise running/terminating yields nil without claiming exit.
- [ ] Add `childExitAndAcquisitionSerializeWithoutForeignAliases() throws`: drive the real reaper/child-exit transaction; accepted results are a still-owned PTY duplicate or nil, never another resource.
- [ ] Add `stalePipelineEOFCannotInvalidateReplacementSession() throws`: after real callback-driven relaunch, an old/foreign pipeline EOF callback cannot retire the replacement's primary.
- [ ] Add `pipelineStartFailureSerializesWithOwnedAcquisition() throws`: through the internal preparation fault, exercise real LocalProcess acquisition-before-failure and failure-before-acquisition. Require respectively an owned surviving PTY duplicate or nil after invalidation, unchanged checked-launch success/EOF semantics, safe reservation after primary close, and no double close or leaked child after owner cleanup. Reuse Task 2's completion-order proof; do not simulate EOF by mutating session state.
- [ ] Add `duplicateErrnoDoesNotTransferOrClosePrimary() throws`: internal syscall fault returns EMFILE, then acquisition succeeds; expect exactly `.descriptorDuplicationFailed(EMFILE)`, original primary still valid, no leaked duplicate and unchanged process/reaper ownership.
- [ ] Add `ownerTeardownWaitsForAcquisitionThenClosesOnlyPrimary() throws`: release the last real owner after an acquisition completes; its duplicate remains valid after asynchronous shutdown/reap. Verify no wait/join/delegate call while session-locked, and no second close of a safely reserved former primary number.
- [ ] Audit each approved close-matrix row against real code: EOF identity invalidates before parse exit; child exit changes phase/publication together before drain; deinit resets publication before shutdown; Task 2 startup failure notifies before completion/close; pre-worker shutdown follows owner invalidation; last-worker destruction closes once; unpublished setup failure remains launch-owned. Preserve generation checks and the private write alias; do not wrap all I/O in a new lock.
- [ ] Run `swift test --filter LocalProcessPrimaryDescriptorTests`, `swift test --filter LocalProcessLifecycleTests`, `swift test --filter TerminalIOPipelineTests` and `swift build` in the fork; expect GREEN. Independently review both linearization orders and absence of lock/queue inversion before Task 4.

### Task 4: Check primary close-on-exec before publication

**Files:** SwiftTerm `Sources/SwiftTerm/LocalProcess.swift`, `Tests/SwiftTermTests/LocalProcessPrimaryDescriptorTests.swift`.

**Interfaces:** Produce `.primaryDescriptorSetupFailed(Int32)` through existing `startProcessChecked(executable:args:environment:execName:currentDirectory:) -> Result<Void, LocalProcessError>`. For checked syscall failure tests, extend only the internal initializer with `primaryDescriptorControl: @escaping (Int32, Int32, Int32) -> Int32`, defaulting to `fcntl`; command/value select F_GETFD or F_SETFD. No public fault hook.

- [ ] Add `publishedPrimaryPreservesFlagsAndIsCloseOnExec() throws`: hold a real silent child on a private gate and inspect published primary flags non-mutatingly, without duplicating its borrowed number; require CLOEXEC. After setup is implemented, also record pre-publication flags through the internal syscall seam and require F_SETFD receives original flags OR FD_CLOEXEC. Assert the primary, private write alias and caller duplicate do not survive a subsequent controlled exec; retain existing `testNextProcessDoesNotInheritPreviousPTYWriteDescriptor`.
- [ ] Run `swift test --filter LocalProcessPrimaryDescriptorTests.publishedPrimaryPreservesFlagsAndIsCloseOnExec`; expected RED: original launch does not set CLOEXEC on the primary.
- [ ] Add `primaryGetFlagsFailureClosesUnpublishedMasterAndReapsChild() throws`: force EIO at F_GETFD, preserve failure errno, expect exactly `.primaryDescriptorSetupFailed(EIO)`, no published handles/termination callback, and a subsequent valid relaunch. A private child readiness/lock channel proves actual owned-child death and lock release, not merely `running == false`; keep unconditional bounded failure cleanup. Review that failure precedes monitor/pipeline ownership without adding public inspection APIs.
- [ ] Add `primarySetFlagsFailureClosesUnpublishedMasterAndReapsChild() throws` with the same assertions for F_SETFD failure after a successful F_GETFD.
- [ ] Perform checked F_GETFD/F_SETFD immediately after fork-helper return and before write-alias creation/publication. On failure capture errno immediately, close the unpublished primary once, SIGKILL via the owned reaper and start its existing waiter; retain checked/unchecked launch-notification conventions and pending-start termination handling.
- [ ] Run the three focused fork suites from Task 3, then `swift test` and `swift build` in the fork; expect GREEN, with platform/native-permission refusals reported rather than silently skipped. If an existing unrelated upstream test fails, preserve/diagnose it; do not alter unrelated code or claim the suite passed.
- [ ] Independently review the final exact-base diff, startup cleanup, all internal seams and plugin/package/build inputs from the file map; require no unrelated changes. Record the remaining forkpty-to-CLOEXEC window. After **commit authorization**, derive `PATCH_COMMIT` from this reviewed/tested patch and retain its full diff and evidence; no publication yet.

### Task 5: Promote one approved source closure and adopt the API eagerly

**Files:** `Packages/MuxHavenHost/Sources/MuxHavenHost/Terminal/HostedTerminal.swift`; `Packages/MuxHavenHost/Tests/MuxHavenHostTests/PTYTerminationTests.swift`; `Package.swift`; all three `Package.resolved` paths in the file map; `release/project.yml`; `release/MuxHaven.xcodeproj/project.pbxproj`; `scripts/release/cloud-upload.py`; `scripts/release/tests/test_cloud_upload.py`.

**Interfaces:** Consume Task 3's public API/errors from exactly `PATCH_COMMIT`. Replace State's raw test seam with internal `acquireMaster: (LocalProcess) -> Result<Int32?, LocalProcessError>`, defaulting to the new API; it runs at the existing eager acquisition point and exposes no borrowed fd. Public HostedTerminal remains unchanged. Release interface `trust_pinned_plugin(repository, home)` is unchanged; exact constants are `FORK_URL`, verified `FORK_IDENTITY`, `SwiftTermBuildInfoPlugin`, `PATCH_COMMIT`.

This is one source-closure deliverable: declarations, three locks, trust approval and its Host consumer must agree. It necessarily spans more metadata files than the normal three-production-file guideline; do not split into a noncompiling Host checkpoint or a releasable mismatched native/root dependency.

- [ ] **STOP at the authorized-input gate** until the owner supplies `FORK_URL` and explicit creation/publication permission, or supplies an existing approved published commit containing the reviewed patch. Do not guess the destination, create a fork, push a branch, change pins or adopt an unavailable API while waiting.
- [ ] If publication is authorized, have the authorized owner/worker publish only the reviewed patch commit to that destination; verify its full immutable commit and exact-base ancestry/diff, package sources and plugin build inputs. Record explicit approval of the exact package identity/target/remote/fingerprint tuple **before** writing pins/trust. Do not use a branch/tag reference, unknown SHA literal, temporary path dependency or validation bypass.
- [ ] Update both build declarations and all three resolved files to the approved fork URL/commit, updating SwiftPM product package references if the verified identity differs; preserve all unrelated pin entries. Update exact plugin trust constants and fixture identity/URL/fingerprint in the same candidate. Do not mutate the dependency cache to supply the API.
- [ ] Before Host replacement **or test-seam migration**, run retained Task 1 command `swift test --filter PTYTerminationTests.acquisitionNeverDuplicatesADescriptorReusingTheClosedPTYNumber`; expected behavioral RED remains the extra alias with matching dependency promoted. Run `python3 -m unittest discover -s scripts/release/tests -p test_cloud_upload.py -v` with new exact fixtures; expect existing positive/refusal tests to pass after constants match. No missing-fork/compiler error counts as RED.
- [ ] Retain Task 1's behavioral assertions, then adapt its orchestration to `acquireMaster`: capture only the diagnostic former number while gated child is live, establish EOF/close and a safe unrelated reservation **before** invoking `process.duplicatePrimaryDescriptor()`. This wrapper is outside the session lock; unlike Task 3's syscall seam it may wait for EOF. New code must return nil and create no alias. Keep old-code RED evidence separate from this interface migration.
- [ ] Replace unsafe `acquisitionRacingEOFHoldsUnsignaledDuplicateUntilReapCallback` with `acquisitionBeforeEOFRemainsOwnedUntilReapCallback() async throws`: require a valid owned PTY until callback, not the removed ambiguous state.
- [ ] Replace unsafe `fastExitDuringAcquisitionDiscardsDuplicateWithoutSignaling` with `eofBeforeAcquisitionUsesNoMasterFallbackWithoutSignaling() async throws`: require nil/no master and correct eventual exit; never duplicate a closed observed number.
- [ ] Strengthen `launchDuplicationFailureUsesOwnedProcessCleanup() async throws` with an EMFILE Result fault and private readiness/lock evidence of actual child cleanup; require `TerminalHostError.launchFailed`, finished changes and no fd/child leak. Review both concrete route removals in the owning error path; do not add route-inspection APIs solely for this test.
- [ ] Adapt `ioctlFailureIsRecordedWithoutInventingAnExit()` using only a deliberately owned `/dev/null` descriptor returned as `.success(fd)`, preserving ENODEV, `.terminating` then real exit 19, and one close.
- [ ] Replace raw-primary acquisition with the Result switch: successful fd becomes `terminationMaster`, nil preserves existing no-master fallback, failure releases `process`, removes control/ingress routes, finishes changes and throws launchFailed. Remove `unsignaledMaster`, raw F_SETFD and post-duplicate childfd recheck; retain terminal-queue closure at real reap/final handoff without retry.
- [ ] Replace `Shell.cleanupMaster` and `pendingOwnerTeardownReleasesStateAfterActualReap` borrowed-primary duplicates with duplicates of an already-owned master on its terminal queue (or the new locked API). Adapt fixture injection to Result; do not change synthetic dataReceived callers or ending code/deadlines.
- [ ] Run `swift test --filter PTYTerminationTests`, `swift build`, and `python3 -m unittest discover -s scripts/release/tests -p test_cloud_upload.py -v`; expect GREEN including alias, errno and ownership assertions. Retain actual-committed-pins, mismatched-pin, foreign-URL, unrelated-pin drift, conflicting/duplicate trust, malformed-file, symlink/nonregular-file and private-mode refusal coverage. Tests use temporary homes only; never invoke CLI trust writes in the developer's home.
- [ ] Independently review the complete source closure and Host/error lifecycle as one candidate; no intermediate Host call may ship without its matching dependency. Authorized commits must not leave partial-pin/trust states as the integration handoff.

### Task 6: Prove silent foreground ending and unchanged EOF fallback

**Files:** Modify `Packages/MuxHavenHost/Tests/MuxHavenHostTests/PTYTerminationTests.swift`; run `Packages/MuxHavenHost/Tests/MuxHavenHostTests/PTYReadEOFTerminationTests.swift` unchanged.

**Interfaces:** Existing State `terminationMaster`, `terminate() throws`, `finish()` and real callbacks, all on the terminal queue. No production lifecycle change is expected; a failure requiring one returns to review, not a deadline/fallback adjustment.

- [ ] Add `silentAttachedForegroundDescendantIsKilledWithoutPTYOutput() async throws` using an isolated private directory/home and a real silent parent plus descendant inheriting ignored HUP/TERM. Use private FIFO/control-file readiness and separate lifetime locks, not stdout/PTY markers; verify both are alive, the descendant still has slave descriptors and the PTY's current foreground group, and eager `terminationMaster >= 0` with CLOEXEC before terminate. Observed PID/group identities are readiness only, never signal authority; failure cleanup owns its channels/master and finite alarm-backed child lifetime.
- [ ] Assert no PTY bytes were required, parent and descendant remain alive before 3 s, then descendant death/lock release through foreground KILL, not just State record ending or a private timeout. Retain the existing escalation observation at 2750 ms and ending window `>= 3 s` / `< 4 s`; descendant cleanup must not be credited to the fixture's later alarm. Exercise repeat terminate and owner-release variants without resetting the original deadline.
- [ ] Run `swift test --filter PTYTerminationTests.silentAttachedForegroundDescendantIsKilledWithoutPTYOutput`; expect GREEN on Task 5. This is a preservation test, not an invented RED claim. If output-free acquisition fails, stop for a real fix; do not add readiness output, direct-child-only assertions or EMFILE fallback.
- [ ] Run `swift test --filter PTYTerminationTests` and `swift test --filter PTYReadEOFTerminationTests`; preserve first-HUP 200 ms, foreground 700 ms, natural exit 17/reap cancellation, repeated deadline `< 4 s`, owner/reap resource assertions and actual descendant death.
- [ ] Verify the silent read-EOF children stay unchanged: 2750 ms still-live observation, 1350 ms final wait, final handoff elapsed `>= 3.5 s` / `< 4.1 s`, lock release within 1 s after ending, 1 s stream completion, and existing 1 s PTY-alias check. Preserve `TestDeadline.progress` (30 s) and final canonical resync/synthetic feed at 3250 ms; no new PTY readiness bytes or timeout relaxation.
- [ ] Independently review test cleanup on assertion failure/cancellation, CLOEXEC/caller ownership and the distinction between attached foreground death and the accepted post-EOF/left-terminal limit. Do not change read-EOF assertions to silence whole-process alias reports; preserve identities and diagnose any remaining failure.

### Task 7: Keep current provenance aligned and validate the integrated candidate

**Files:** `scripts/performance/runtime-benchmark.py`; `scripts/release/tests/test_native_project.py`; `docs/runbooks/release.md`; `scripts/performance/README.md`. Existing verification scripts below are run, not modified.

**Interfaces:** Add narrow `swiftterm_revision() -> str` in runtime-benchmark.py, reading the root Package.resolved entry matching both approved `FORK_IDENTITY` and `FORK_URL` and returning its 40-character lowercase-hex revision; missing/duplicate/malformed selection raises `ValueError`, never a default. Existing `build()` uses that value for manifest field `swiftterm`; no benchmark lifecycle changes or new configuration layer.

- [ ] Add `NativeProjectSourceTests.test_swiftterm_build_inputs_match_reviewed_fork_and_revision`: compare root declaration, YAML/native project, three pin files, and explicit plugin tuple to the reviewed URL/identity/commit; require unrelated resolved entries to remain equal. Retain `test_each_native_target_compiles_all_and_only_its_current_swift_sources`.
- [ ] Add `NativeProjectSourceTests.test_runtime_manifest_uses_current_swiftterm_pin`: import benchmark definitions without calling main/build/run, use a temporary root/pin fixture for the real revision reader, assert the current revision is returned, a changed valid revision changes the returned manifest input, and missing/duplicate/malformed selections refuse. Do not launch GUI, PTYs or build variants in this metadata test.
- [ ] Run `python3 -m unittest discover -s scripts/release/tests -p test_native_project.py -v`; expected RED for stale metadata/missing revision reader, not native workload activity.
- [ ] Implement the narrow reader and replace the old hard-coded manifest SHA; keep dependency identity selection exact to the approved fork, not a generic provider registry.
- [ ] Rerun `python3 -m unittest discover -s scripts/release/tests -p test_native_project.py -v`; expect GREEN without running a native benchmark.
- [ ] Update current release/plugin and performance guidance to the reviewed fork/commit and retained limitations, including non-atomic forkpty creation. Do not change frozen build-manifest.json files, historical acceptance counts or old performance/release evidence.
- [ ] Run from MuxHaven root: `swift test`, `swift build`, `swift build --product MuxHavenMac`, and `swift test --no-parallel`. The first two satisfy AGENTS; serial also matches README/native release policy. A serial pass does not erase default-parallel failures; preserve/diagnose any crash, alias or timing failure with existing assertions intact.
- [ ] Run `python3 -m unittest discover -s scripts/release/tests -v`, `python3 scripts/app/test-runtime-provenance.py`, and `python3 release/test_source_provenance.py`. Expected all applicable tests pass; these source-provenance suites exist at the target baseline and do not establish a dependency-content build key.
- [ ] Run `bash scripts/app/test-build-app.sh` on macOS only when bundle replacement is safe. On its running-App/Host refusal, STOP and return the blocker; do not kill/quit a personal GUI/Host, force termination, bypass guards, install, or invoke stop-if-idle without separate user authorization. Local ad-hoc verification is not Developer ID/notarization/clean-Mac acceptance.
- [ ] Recheck exact published dependency revision and all metadata, `git diff --check`, and the fork's focused/full test evidence. On an available authorized Linux environment, run fork `swift test --filter LocalProcessPrimaryDescriptorTests` and `swift build`, plus MuxHaven `swift build`; otherwise record unavailable. Linux evidence is not macOS TIOCSIG/window acceptance. No embedded bridge behavior changes: its Node suite is not newly required here.
- [ ] Independently review the whole candidate and evidence. Preserve release runbook same-SHA portable/native Xcode Cloud preflight before any formal tag; Cloud start/signing/release publication are separate authorized operations, not actions to execute as this plan's local verification. Physical keyboard/IME/provider/GUI acceptance remains separate; no captures or live providers are needed for this fix.

## Handoff

Return per-task behavioral RED/GREEN logs, reviewed source diffs, immutable patch/fingerprint approvals and final checks/blocked steps from private execution evidence; do not invent pass counts or expose private payloads/absolute machine paths in tracked reports.

This plan is complete for review without a guessed fork. **Await plan/execution approval, the existing test-draft ownership decision, and later `FORK_URL` plus creation/publication and plugin-trust approvals.** Tasks requiring unavailable authorization stop at their named gate; no product implementation has begun.
