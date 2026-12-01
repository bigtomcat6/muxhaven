# Host generation upgrades — implementation progress (2026-10-31)

Scope: execution of the approved tasks in
`docs/superpowers/plans/2026-10-30-host-generation-upgrades.md`, one task at a
time. This note records the starting state and the one deferred manual check; it
is not a design revision or acceptance claim.

## Starting point

- Base commit: `7597c86ed0e77966ad1c5a0c91be98229da74e30` on
  `feat/host-upgrades-tasks-2-11`, created from reviewed `main`.
- Working tree at start and before the first product edit: clean.
- Fresh pre-edit baseline (before any product change): qualified serial
  `swift test --no-parallel`, `swift build` and
  `swift build --product MuxHavenMac` all exited 0. The serial test printed
  1172 tests / 153 suites, including the 1-test budget child re-report; three
  inherited source-gated skips and 26 inherited cold-build warnings were
  observed. Details are in the ignored task evidence report and receipts for the
  baseline run; this tracked note intentionally omits machine paths.
- The actual base `muxhaven-host` binary was preserved privately for the later
  one-time migration task. It is not part of this implementation, was not
  executed, signed or registered, and must not be committed.

## Deferred manual evidence

The user explicitly instructed the implementation to continue without the
remaining Task 1 Login Items presentation inspection. That concrete manual
row-to-bundle identity observation is **DEFERRED / NOT VERIFIED**, not passed.
The earlier signed native fixture gate remains historical evidence. Automated
code review and required regression checks are not waived. No row in this
implementation may be presented as completion of that manual inspection.

## Execution boundaries

- No service registration, OS authorization, keychain/signing inventory, BTM
  inspection, global configuration, personal Host replacement, live provider or
  real-account action is part of this work.
- Existing isolated worktrees, the personal running Host and unrelated files are
  preserved.

## Task 2 status

Task 2 adds the independent schema-1 Host input manifest/key, optional
`RuntimeBuildIdentity.hostBuild`, and own-bundle `host-build.json` reading. It
does not yet stage or register a support app. Focused Python and Swift tests,
both incremental product builds, manifest/settings privacy checks, and a
qualified serial full Swift suite passed; the detailed receipt index and the one
transient unrelated OpenCode timing retry are recorded in the ignored task
report. No desktop-only change, signing receipt or checkout path is part of the
Host key. Task 1's manual Login Items row identity remains deferred.

Review fix round 1 tightened the production collector without changing Swift
source: it resolves the Host target closure before classifying settings or files,
uses evaluated SwiftPM source membership for reachable external targets (with
C/C++ headers included), and explicitly classifies the SwiftTerm build-info
plugin. The SwiftTerm `swifterm-terminfo` input and effective source-control
values are now part of the Host manifest and key; unknown reachable generators
or source languages fail collection. Unreachable desktop settings no longer
abort generation. The settled Python manifest/provenance suites and a
real-metadata CLI privacy check passed; the full Swift suite was not rerun
because this round changed only Python collector/tests and documentation.
Task 1's manual Login Items row identity remains deferred.

Review fix round 2 kept the same Python/collector boundary. Reachable Clang
targets now record the effective normalized `publicHeadersPath` together with
the package C/C++ language standards, and reject unclassified Clang target
metadata. The SwiftTerm build-info record now stores only the effective
branch/tag/commit/dirty values the generator actually embeds, using the pinned
generator's environment precedence and boolean parsing; raw environment
alternatives and overridden Git fallbacks no longer participate in the key.
Production-metadata regressions cover changed header selection, equivalent
dirty-boolean strings and fully overridden Git fallbacks, while the existing
terminfo-byte and desktop/provenance independence checks remain. Task 1's
manual Login Items row identity remains deferred.

Task 2 review findings were closed in `50cfb8c` and `4c03e68`. Task 3 changes
neither Task 2's collector nor its Swift sources.

## Task 3 status

Task 3 adds the shared service action/registration values, the support
executable's own bounded service command parsing and own-bundle agent
validation, and an actor that verifies, stages and reuses immutable
`Runtimes/<build-key>/MuxHavenHostRuntime.app` runtimes. Local assembly now
builds the nested support app with its own Host manifest, Host/hook and
build-qualified agent; the desktop app retains the guarded legacy Host, hook
and plist during adoption. The running-app guard also blocks mapped nested
runtime/helper code while allowing a managed Host staged elsewhere.

Focused deployment/command/helper tests, the packaging relocation/signature
checks and the existing manifest/provenance/running-app suites passed. The
qualified serial Swift suite passed at 1188 tests in 155 suites with 0 failures
and the three inherited skips; `swift build` and
`swift build --product MuxHavenMac` exited 0. One earlier full-suite attempt
hung in the pre-existing `LocalTerminalHostTests` fixture; that test passed
alone and the qualified full-suite retry passed, with the failure and retry
preserved in the ignored Task 3 report.

The real Developer ID-signed production support-app registration/relocation/
generation variant is **NOT RUN / BLOCKED_VALIDATION**: it requires a real
signing identity, keychain and ServiceManagement/BTM approval outside this
task's authorization. It is not claimed as passed. Task 1's signed fixture
gate remains historical evidence, and its manual Login Items row-to-bundle
inspection remains **DEFERRED / NOT VERIFIED**.

### Task 3 review fix round 1

The five material review findings were corrected without changing the approved
architecture. Production candidates now require the running desktop's verified
Apple-anchored Developer ID Team ID and an exact build-qualified Security signing
requirement, including both nested executables; certificate display text such as
`Authority=` is no longer evidence. Local ad-hoc support builds use the distinct
`org.muxhaven.local.app.development` namespace consistently in the bundle,
agent, launch arguments and development storage, and production-namespace
ad-hoc candidates are rejected at publication and at the executable service
boundary. Staging, existing-runtime reuse, publication and service invocation
now preserve and recheck a full filesystem tree identity across every await, so
replacement during verification cannot publish or invoke another tree. Runtime
assembly creates private `0700` directories, `0600` metadata and owner-executable
`0700` binaries before signing, and validation rejects public modes.

Task 1's harness gained an opt-in `--layout production-layout` variant. Its
offline driver exercises signed support app publication, same-key reuse with no
registration mutation, desktop replacement, signature/resource preservation and
unchanged running generation using the generated test namespace and existing
owner/cleanup rules. The real Developer ID run remains blocked, as above.

Checks for this fix round: focused deployment/command/helper tests passed (16
deployment tests plus 1 hook-packaging test and 3 service-process cases); the
qualified serial suite passed at 1195 tests in 155 suites with 0 failures and
the same three inherited skips; both Swift builds and the macOS product build
exited 0; packaging passed with private mode assertions and relocated
signatures/resources; Python manifest (15), provenance (2), running-app (2) and
Host-layout offline (70) suites passed. The real new native production-layout
invocation is **BLOCKED_VALIDATION / NOT RUN** and is not claimed.

### Task 3 review fix round 2

The second review found four remaining boundaries. The service runner now carries
the verified full-tree identity alongside the mutable executable URL, and the
production launch worker revalidates that identity immediately before
`Process.run()` with no suspension between the check and launch. A controlled
test suspends the handoff, replaces the published runtime and proves the launch
is rejected with no execution. The native fixture parser recognizes the support
agent's namespace-only grammar as its marker-writing serve mode while retaining
the generated test-namespace and own-plist guards; an offline test compiles and
executes the real fixture parser rather than only the fake compiler shell.
Production-layout process ownership now accepts only the exact published
`muxhaven-host --namespace <this-run-namespace>` argv, and retained-history
validation accepts the exact published plist path or file URL for side A while
rejecting neighboring, foreign and old-layout paths. UID, identifier, parent,
disposition and ambiguity checks are unchanged.

Checks for this round: genuine tests-first RED runs failed against the previous
implementation for all four findings (four Python test cases across findings
2–4 and a Swift compile failure showing the missing identity-carrying handoff),
followed by focused GREEN; Host-layout offline passed 74 tests, Python manifest/
provenance/running-app passed 15/2/2, the qualified serial Swift suite passed
1196 tests in 155 suites including the 1-test budget child (net 1195/154) with
0 failures and the same three inherited skips, both Swift builds and the macOS
product build exited 0, and two local ad-hoc packaging runs passed with the
identical Host key and manifest hash. The real Developer ID production-layout
run remains **BLOCKED_VALIDATION / NOT RUN**; Task 1's manual Login Items
identity remains **DEFERRED / NOT VERIFIED**.

### Task 3 review fix round 3

The remaining review finding was that the verified identity still ended at a mutable
pathname: the launch worker compared the tree, then Foundation's `Process.run()`
resolved the path later, so a same-UID replacement in that window could execute
unverified code. The service runner now carries the `HostSupportBundleTrust` from the
same static verification, including the Host executable's explicit arm64
`kSecCodeInfoUnique` CodeDirectory hash. The new `HostServiceProcessLauncher` spawns
only the exact published absolute executable with `posix_spawn` and
`POSIX_SPAWN_START_SUSPENDED`, uses `/dev/null` stdin, drains stdout/stderr
concurrently with 1 MiB bounded retention, and is the single owner of the child's
cancellation, deadline, signals and `waitpid`. Before `SIGCONT`, Security obtains the
guest by PID, applies the same production/development requirement, and matches the
loaded code's CodeDirectory hash to the pre-spawn identity. A mismatch, unverifiable
child, cancellation or deadline before resume takes the SIGKILL/reap path and never
resumes; after resume, bounded SIGTERM/SIGKILL escalation and reaping use the same
owner. Authorization never comes from re-reading the post-spawn pathname.

Controlled native Mach-O tests compile and ad-hoc sign A and B with the same signing
identifier but different CodeDirectory hashes; B's earliest constructor writes a
marker. The tests cover deterministic replacement after the final tree inspection,
path replacement after spawn, cancellation and deadline while suspended and after
resume, bounded excess output, unchanged `Bundle.main`/argv, and rejection of a signed
non-Mach-O host with no launch identity.

Checks: focused serial deployment/command/helper tests passed at 26 deployment tests
plus 4 hook/service-process tests; the final qualified serial suite passed at 1205
tests in 155 suites including the 1-test budget child (net 1204/154) with 0 failures
and the same three inherited skips; `swift build` and
`swift build --product MuxHavenMac` exited 0; Python manifest (15), provenance (2),
running-app (2) and Host-layout fixture (74) suites passed; local ad-hoc packaging
passed with the existing inherited warnings only. Two earlier full-suite attempts
stopped at the same buffered suite boundary and were cleaned up; a stack sample from
the second identified the pre-existing `LocalTerminalHostTests` termination race.
The named test passed in isolation and a final fresh qualified serial run passed
with the totals above. The real Developer ID-signed
production-layout native run remains **BLOCKED_VALIDATION / NOT RUN**; Task 1's
manual Login Items identity remains **DEFERRED / NOT VERIFIED**.

### Task 3 review fix round 4

The round-3 re-review left two security/concurrency findings. First, the exact
executable CodeDirectory hash was compared only after `SecCodeCheckValidity` had
evaluated a publisher/identifier requirement; the later
`SecCodeCopyStaticCode`/signing-information read is a filesystem-origin mapping,
not secure proof of the loaded image. The dynamic requirement now conjoins
`cdhash H"<canonical arm64 CDHash>"` with the existing class/publisher/identifier
clauses before `SecCodeCheckValidity` is called on the exclusively owned
suspended child. The Host executable is verified through
`SecStaticCodeCreateWithPathAndAttributes` with an explicit `arm64` architecture
attribute, and its `kSecCodeInfoUnique` value is normalized to Security's
canonical 20-byte requirement form; malformed hashes fail closed. The later
static-signing read remains only a class/team consistency check and is not the
authorization predicate.

Second, cancellation could arrive after the last `Task.checkCancellation()` and
before `SIGCONT`, resuming the child. Cancellation and the final resume decision
now share one `OwnedChild` lock: a cancellation handler records cancellation, and
`resumeIfAllowed` holds the same lock while checking cancellation, deadline and
sending `SIGCONT`. Cancellation that wins the lock is killed and reaped without
`SIGCONT`; cancellation after a successful resume is observed by the bounded
supervisor and terminates through the same owner. The class documents its locked
state invariant and the narrowly required `@unchecked Sendable` use; there is no
second reaper, and timeout/output-drain behavior is unchanged.

Controlled native tests build and ad-hoc sign complete A and B support bundles with
the same bundle/signing identifiers and different arm64 CDHashes. A policy-checker
test proves B satisfies its own exact requirement while A's requirement rejects the
same loaded B; the launcher test replaces the whole valid B bundle after final tree
inspection, restores A on the pathname before dynamic validation, and requires B's
constructor marker to remain absent with the recorded child reaped. A deterministic
cancellation test cancels after dynamic validation but before the final resume
decision and requires `CancellationError` with no initializer marker and a reaped
child. Existing unchanged-A, path-replacement, cancellation/deadline before and
after resume, and bounded concurrent-drain tests remain green.

Checks for this round: pre-fix RED failed behaviorally for both findings (the exact
requirement accepted same-identifier B, and cancellation after validation resumed
and executed the marker); focused serial deployment/hook/service-process tests
passed 29/1/4; the qualified serial suite passed 1208 tests in 155 suites including
the 1-test budget child (net 1207/154) with 0 failures and the same three inherited
skips; `swift build` and `swift build --product MuxHavenMac` exited 0; Python
manifest (15), provenance (2), running-app (2) and Host-layout fixture (74) suites
passed; local ad-hoc packaging passed with only the existing 12 inherited warnings
(3 kinds). The real Developer ID-signed production-layout native run remains
**BLOCKED_VALIDATION / NOT RUN**; Task 1's manual Login Items identity remains
**DEFERRED / NOT VERIFIED**.

### Task 3 native production-layout continuation

The previously blocked real production-layout variant was then run once by the
user in the foreground on macOS 26.7.1 arm64 with a Developer ID timestamped
support signature. It returned the gate's PASS line with exit 0. The support app
self-registered, reached `enabled`, and served one record. Across desktop
replacement, the published runtime kept the same build key, inode, signature,
generation, PID and registration count, with its heartbeat still advancing.
Explicit unregister reached `not-registered`. Cleanup left the service
unregistered and intentionally retained disabled historical service data.

The assertions above are the user-returned structured stdout of that run; the
read-only follow-up audit did not re-execute the gate or reconstruct the BTM
snapshot, and disk state alone cannot establish the continuity deltas. The
independent audit is `task-3-native-gate-audit.md`; it found no failure and no
reproducible PASS line. Earlier failed identity-preflight and blocked-attempt
records remain historical evidence. No notarization, reboot/login persistence,
Login Items UI, provider or production-identity acceptance is claimed. Task 1's
manual Login Items row identity remains **DEFERRED / NOT VERIFIED**.

## Task 4 status

Task 4 adds the Foundation-only Host lifecycle, routing, allocation and upgrade
values to Core, plus the Host-owned private SQLite directory actor. Directory
schema 1 stores registered runtimes, per-channel distribution ordering with the
actual selection channel, current record routes with attempt history, durable
allocation outcomes and capacity slots, upgrade plans/phases/source-end receipts,
explicit recovery reviews and retirement receipts. It stores no terminal output,
credentials or full environment, and it does not open or migrate the existing
per-Host session catalogue. The unreleased schema-1 `directory` layout gained the
internal `selection_channel` column; the pre-amendment layout fails closed as an
incompatible schema without a user migration.

Activation is an atomic revision-checked selection with automatic numeric ordering
only within one distribution channel and the persisted selection channel; an
unchanged key with a higher desktop tuple updates the accepted order without
draining or restarting the runtime. Only an explicit selection, or the first
verified automatic selection while no key is active, establishes channel authority.
An explicit selection records its order's channel even when the same key is chosen
with an equal/older tuple, or clears the channel when no order is supplied.
Automatic same-key provenance may retain or advance another channel's high-water
mark but never changes the current authority, including a cleared one; a
provenance-only change increments the directory revision without draining,
restarting or changing the active key, and never lowers the per-channel high-water
mark. Automatic promotion of a different key cannot use a historical tuple in
another channel after reopen. Re-registration
refreshes only the immutable build's bundle path; lifecycle phases remain owned by
activation and retirement transitions. The directory enforces the global
32-live-or-uncertain capacity across managed runtimes, persists reservations before
external work, keeps uncertain outcomes reserved, and atomically moves an
acknowledged source slot to a pending shared upgrade/recovery rather than permitting
a thirty-third attempt. Route commits use per-record revisions, retain prior
attempts, and create commits require the exact started Host ID and generation.
Reviewed context revisions remain independent of route ownership: source-end
receipts must echo the reviewed plan context, while terminal failed/cancelled plans
cannot reacquire newer ownership. Upgrade and explicit recovery authorization remain
distinct; mere unreachability cannot create one.

Managed socket/catalogue paths are scoped by namespace and the actual 64-hex
build key while the legacy namespace-only paths remain unchanged. Tests use two
independent SQLite connections against temporary stores and cover activation,
allocation and upgrade races, capacity transfer after acknowledged source end,
interrupted writers, unknown/pre-amendment schemas, path substitution, disk-full
rollback and managed-path identity. After the independent reviews, the round 3
focused run passed 49 tests in 2 suites; the qualified serial full suite on the fix
diff (the same blobs as commit `4adebe6`) passed 1257 tests in 157 suites including
the 1-test budget child (net 1256/156) with 0 failures, the same three inherited
skips and 0 warnings. `swift build` and
`swift build --product MuxHavenMac` exited 0. The review-fix code/test commits are
`0fac5a0` (round 1), `68859d5` (round 2) and `4adebe6` (round 3); details and
receipts are in the ignored task report. No native provider, service registration,
installation, GUI, personal Host or Task 3 native gate was executed by Task 4.

## Task 5 status

Task 5 adds the managed Host policy actor and enforces it at the actual
catalogue/process boundary. A managed create persists its request-ID intent and
new terminal ID first, reserves the directory activation/capacity slot, and only
then starts the PTY. Same-ID retries return the recorded attempt; reserved or
unknown attempts are never replayed. The managed session catalogue migrates its
schema 1 to schema 2 transactionally in the sole owning build, adding durable
operation outcomes, transferred-attempt markers and an independent
upgrade-context revision. That revision advances for changed reviewed target
metadata (eligible harness, launch directory, configuration, resume identity,
name/group/pin), never for heartbeats, output, read acknowledgements,
`observedAt`, or other status updates. Old-wire create/recover requests are
rejected before launch on ready, draining, stale, foreign, maintenance-gated or
full-capacity Hosts. Managed startup derives its own signed build key, claims
per-build ownership before catalogue migration, verifies its staged runtime,
registers a ready identity and refuses allocation until activation.
`HostHello`/`HostRuntimeInfo` advertise optional lifecycle and transfer revision
1 only for managed Hosts; legacy decoding and nonmanaged/demo behavior are
unchanged. Managed same-Host recovery remains an explicit Task 6/8 acknowledged
route-transfer handoff and is rejected without a new PTY.

The initial qualified serial `swift test --no-parallel` passed 1275 tests in 158
suites including the 1-test budget child (net 1274/157) with 0 failures, the same
three inherited skips and 0 warnings. `swift build` and
`swift build --product MuxHavenMac` exited 0 without warnings. Initial
code/test commit: `bff5cde523e964930d92b3930f6b590a9a8ce0be`.

Independent review round 1 (`1687b02`) found six load-bearing gaps. Fix
`ec57c8c0676fef33744c3b45624fe6a63bd0154a` now rejects managed serve path/base
overrides before ownership or catalogue open and derives only the signed
build's canonical socket/catalogue; restart repair uses the catalogue attempt's
original generation instead of the new policy reference (missing evidence stays
unknown); an observed exit is held until the first managed route is published,
so an immediate exit cannot release capacity or strand the record; maintenance
is rechecked inside the create-reservation transaction with the activation
revision and capacity; metadata mutations reload the latest catalogue record
after ownership validation and recheck the current attempt/transfer marker; and
managed schema 1/2 verification of HostID, namespace, columns, constraints and
index semantics completes before WAL/configuration or migration writes, leaving
rejected bytes/user_version/columns/sidecars unchanged. Legitimate legacy
desktop overrides and nonmanaged behavior remain unchanged.

Test-only refinements (`13d3534`, `400a13b`) exercise a supported-but-foreign
managed namespace before migration and metadata/forget after an immediate-exit
route. The fix-round qualified serial `swift test --no-parallel` passed 1284 tests in
158 suites including the 1-test budget child (net 1283/157) with 0 failures, the
same three inherited skips and 0 warnings. The focused filter passed 94 tests in
6 suites. `swift build` and `swift build --product MuxHavenMac` exited 0 without
warnings; tests-first RED referenced only the not-yet-landed regression APIs.
Detailed receipts and the ignored Task 5 report hold the exact source dirty
hash, argv and log hashes. No packaging file or bundled-helper interface
changed, so no app bundle was rebuilt, replaced, installed, registered or
launched. No native service/registration, Developer ID/keychain, BTM/launchctl,
provider, personal Host, install, release, Xcode, push, PR or merge action was
taken; Task 3's retained history and the legacy executable were preserved.

Independent review round 2 (`74e62af`) left two material gaps. Fix
`53d3099ce2e41a8134940d7b01676fdf149b9f48` reloads the exact durable managed
attempt when the bounded runtime ended-record cache evicts the known entry
before the independently scheduled finalization callback, preserving a pending
initial-publication identity until its route commits and otherwise requiring
matching catalogue record, operation, owner route, transferred marker and
durable started generation before recording the acknowledged end. A storage or
directory failure leaves the operation and counted capacity unresolved instead
of claiming success. Managed schema-1/2 preflight now also pins the exact owned
table and named-index definitions by tokenizing their stored DDL, so CHECK,
COLLATE, STRICT and other unrecognised table options fail closed before
WAL/configuration or migration. Tests drive the real runtime retention path with
owned processes before delayed finalization (both before route publication and
after it) and reject actual CHECK, STRICT and collation fixtures with unchanged
version, columns, byte hash and sidecars. Round-2 RED logs showed the unended
operation/counted capacity and the pre-fix acceptance of CHECK/collation tables.
The final focused filter passed 50 tests in 4 suites; the qualified serial
`swift test --no-parallel` on exact dirty diff
`9e69fc4e2bf8c7af059cb17e4042f20ce4ec25425270e512af652d0841ff5d8f` passed
1287 tests in 158 suites including the 1-test budget child (net 1286/157) with
0 failures, the same three inherited skips and 0 warnings. `swift build` and
`swift build --product MuxHavenMac` exited 0 without warnings. No packaging
interface changed; receipts and the ignored Task 5 report hold argv, times,
exit codes and log hashes.

## Task 6 status

Task 6 adds the negotiated `HostLifecyclePeer` boundary and the acknowledged
source-end, target-import/status and retirement operations. Managed Hosts expose
lifecycle and record-transfer revision 1; older Hosts remain readable and refuse
these calls before any effect. `reviewForUpgrade` returns only the owning
catalogue's minimal record metadata, validated restoration and independent
context revision, rejecting invalid/relative roots and unsupported restoration
before termination. `endForUpgrade` rechecks the reviewed plan/route/phase and
current context, persists a durable source-end intent, joins bounded PTY and owned
OpenCode cleanup, marks the old attempt transferred, and stores the exact receipt
locally and in the directory before replying. A partial end still ends and
persists the selected TUI but returns no successful receipt and remains visible
as `cleanupUnconfirmed`.

Target import validates the directory's exact reviewed plan/receipt or recovery
review, pins a fresh target attempt before spawning, preserves the logical record
ID/name/group/pin, uses a fresh process identity and existing OpenCode recovery,
and commits the target route atomically. Repeated calls, lost replies and Host
restart return the same durable target attempt; a pinned target without owner
evidence never replays a spawn. Reviewed interruption is accepted only from a
read-only verified source catalogue record with committed `.interrupted`
evidence, not from mere unreachability. Retirement CAS-gates allocations, resumes
an exact existing intent on retry, refuses live/pending/cleanup/ended-attachment
work and persists a durable receipt before the reply.

The unreleased managed schema 2 adds verified `transfer_ends` and
`transfer_attempt_cleanups` tables; the latter records the exact attempt's
PTY-plus-owned-cleanup acknowledgement so a generic catalogue `.ended` row or a
new operation ID cannot launder failed cleanup. A later review/end/retirement
blocks on an unconfirmed attempt across Host restart. Nonmanaged schema 1 and
the legacy sentinel remain unchanged; no source catalogue is opened for writing
and no old argv/environment/output/bridge/lease is transferred. Recorded history
also changed: source review/end validate the actual root/configuration/session,
metadata and independent context counter again at the destructive admission
under a mutation fence, and the postcheck compares the full context rather than
forcing the old restoration. A partially published `startingTarget` retries only
the exact pinned target/attempt from owner-written catalogue evidence and the
original generation; a reserved/unknown start is never replayed. Same-build,
same-HostID reviewed recovery is accepted only with committed old-generation
interruption evidence, while a new-generation-only review remains refused.
Recovery reserves pin the then-active recipient/HostID and require that exact
recipient plus an active/draining allocation phase, so a later default switch
cannot retarget the operation and a merely-ready runtime cannot spawn. Retirement
now persists its receipt before the real clean stop and the existing RPC server
invokes its controlled `onIdleStop` callback after the reply or bounded lost
reply; a durable lookup, not disconnect inference, answers retries. The
fix-round code/test commit is `f66e8948dbca7bd9279fd5d11a50f0aaf1d1ed76`.

The first fix round's qualified serial `swift test --no-parallel` passed 1315
tests in 159 suites including the 1-test budget child (net 1314/158) with no
failures and the same three inherited skips; the untouched
`HarnessLocatorTests` sendable-capture warning remains inherited and is not from
a Task 6 file. `swift build` and
`swift build --product MuxHavenMac` exited 0 without warnings.
The final focused filter (231/15) and the 27-test Task 6 RPC suite passed, as did
`git diff --check`. No packaging interface changed. No native provider, service
registration, Developer ID/keychain, SMAppService, launchctl/BTM, OS approval,
captured data, personal Host, install, release, Xcode, push, PR or merge action
was performed; Task 3's retained history and legacy executable were untouched.
Detailed RED/GREEN receipts are in the ignored Task 6 report.

Fix round 2 (`b014d319a59cb0d77ca5fdc7c0de906ad9f63ee0`) closes the three
remaining re-review findings. Metadata mutations now recheck the source-end
record fence after the ownership await and after the production
mutation-validation barrier, so an already-inflight mutation cannot write a new
context after admission. While the fence is held, status/process snapshots still
persist but `received`, `finalized` and `markEnding` retain the admitted harness,
root, configuration and recovery context; managed `recover` refuses the fenced
record. `endForUpgrade` revalidates the exact route/phase, catalogue
attempt/generation, restoration, independent context counter and cleanup proof
after the `operationOutcome` await and after the post-admission barrier, before
termination; an early stale review leaves the source live and records
`staleReview` with no receipt.

Retirement now closes a local attach/launch admission gate before its async
obstruction check and keeps it closed through the durable receipt and stop.
`create` and both attach paths refuse the gate, in-flight launches and
attachments count as obstructions, and ended-screen attachments are checked
atomically with live/pending/cleanup state. A pre-receipt failure opens the gate;
a durable receipt never does. A saved receipt whose runtime is still `retiring`
resumes the local stop and `finishRetirement` before the RPC server's controlled
exit callback, while a failed teardown or final publication returns
`cleanupIncomplete` and cannot cause an early exit. A pinned same-build reviewed
recovery retry now treats the exact target pin as the durable corroboration that
the pre-effect interruption check passed; it no longer rereads the CURRENT
catalogue row that its own target spawn may have replaced. Only an
owner-written `.started` attempt repairs publication, retaining the original
target terminal ID/generation without respawn, while altered/foreign reviews
remain refused.

The fix-round-2 behavioural RED run recorded 12 issues across 33 Task 6 RPC
tests. The final 33-test Task 6 RPC suite and the broad 240-test/16-suite filter
passed, as did qualified serial `swift test --no-parallel`: 1321 tests in 159
suites including the 1-test budget child (net 1320/158), no failures, the same
three inherited skips and 0 warnings in the final log. `swift build`,
`swift build --product MuxHavenMac` and
`git diff --check` exited 0 without warnings. The tested tracked tree hash
`36ed89d39c4708b73bf81e7ef7b2a77f10a60157aadaee19db2857798f86285e`
reproduces as `git diff --binary 842f11f b014d31`. No schema, wire, capability,
capacity or packaging interface changed; the same safety exclusions and Task 3
retained history/legacy binary boundary remain.

Fix round 3 (`685435eda7a4c523c7a6636691dcc88df46f5685`) closes the remaining
Task 6 re-review findings. `received`/`finalized` no longer project away a
genuinely new verified OpenCode binding, root or configuration while the
source-end fence is held: the facts are committed, `SessionStore` advances the
owning context revision, and valid status/process evidence is retained. Metadata
mutations remain fenced. `endForUpgrade` now rechecks the exact route, phase,
current attempt/generation, restoration, full context/revision and cleanup proof
from a typed admission after managed owner validation and again after owned
OpenCode cleanup, before PTY destruction. A changed admission is persisted as
`staleReview` (or an explicit cleanup proof as `cleanupUnconfirmed`) with no
receipt; it is not misreported as a cleanup failure and does not terminate the
PTY under the stale target. Every throwing pre-receipt retirement path now
releases a locally owned admission gate, including an obstruction store-read
failure; a durable receipt still keeps it closed. The regression suite covers a
production binding change after admission, during owner admission and during
owned cleanup admission, and a real catalogue read fault followed by a
successful attachment to the retained ended screen.

The fix-round-3 behavioural RED run recorded 13 issues across 36 Task 6 RPC
tests. The final 36-test Task 6 RPC suite and the broad 243-test/16-suite filter
passed, as did qualified serial `swift test --no-parallel`: 1324 tests in 159
suites including the 1-test budget child (net 1323/158), no failures, the same
three inherited skips and 0 warnings. `swift build`,
`swift build --product MuxHavenMac` and `git diff --check` exited 0
without warnings; the product command was an incremental confirmation after the
same-tree test build. The tested tracked tree hash
`df3bbafa11ab812bb74e2391634ba27935492eb7f1a35a8f7bae4c580c175c53`
is the code commit's tree. No schema, wire, capability, capacity, layout or
packaging interface changed; the same safety exclusions and Task 3 retained
history/legacy binary boundary remain. A target change after owned cleanup began
leaves the source live under the existing unconfirmed-cleanup blocker pending an
explicit later retry/resolution path; no old receipt is issued.


Fix round 4 (`dec0d5dac9de18b3393c325355586bd454299a15`) closes the actual-owner
publication gap. A narrow revocable attempt permit now binds the exact source
operation, record/terminal lifetime, Host generation, reviewed context revision
and a monotonic live-fact stamp. The owning `HostedTerminal` queue advances that
stamp and revokes the permit before publishing an accepted recovery-fact change;
review and every admission read and persist the actual terminal facts rather than
a throttled Local/catalogue copy. PTY destruction checks the permit and submits
`State.terminate` in one terminal-queue turn; owned OpenCode cleanup checks it
immediately before each interrupt and each lease release/drain. A binding that
wins before the first effect therefore submits zero destructive work; a binding
during already-admitted cleanup leaves only the partial effect, stops remaining
effects and produces no old receipt. Final live facts are persisted before a
receipt is refused, older publications cannot roll the live fact back, and A→B→A
stays invalid after the permit is armed. Expected harness shutdown still follows
the existing shell appearance fallback but does not by itself replace the
verified recovery target.

The round-4 behavioural RED run recorded 19 issues across the 43-test Task 6 RPC
suite using real HostedTerminal status ingress and controlled PTY/synthetic
OpenCode process boundaries. The final 44-test Task 6 RPC suite and the broad
266-test/17-suite filter passed, as did qualified serial
`swift test --no-parallel`: 1332 tests in 159 suites including the 1-test budget
child (net 1331/158), no failures, the same three inherited skips and 0 warnings
in the final log. `swift build`,
`swift build --product MuxHavenMac` and `git diff --check`
exited 0 without warnings. The tested tree hash
`a1d6946d11632d6c8ab7d3dce1cb73a50afb50b58a3e80c21493592ae006ce57`
reproduces as `git diff --binary e32705a dec0d5d`. No wire, capability, schema,
capacity, layout or packaging interface changed; the same safety exclusions and
Task 3 retained history/legacy binary boundary remain. Detailed RED/GREEN
receipts are in the ignored Task 6 report.

Fix round 5 (`08c3bbe05f98bf33ac47596dab8abf95e8dcd153`) and the carried
prerequisites of Task 7. `08c3bbe` closed the synchronous-permit/effect-submission
findings: admission, registry and HostedTerminal now check the revocable attempt
permit and submit the accepted PTY/HTTP/lease effects inside one leaf-lock
boundary, with no lock across an await. The fifth Task 6 re-review found two
remaining Important actor-writer data-integrity defects and a new ended-history
context gap; under the five-round breaker both were carried as blocking
prerequisites of this dependent Task 7 implementation. Those two corrections are
implemented and proved below. The controller review of `df47e8c` independently
closed both Task 6 carried findings; **Task 6 acceptance is no longer blocked by
those defects**. Task 7's first independent review returned six Important facade
findings, corrected in round 1 below and pending re-review; this report does not
claim Task 7 acceptance.

The carried repairs (`d3d2dc702c3a40cdec1285f5c28828b97bb6e6b8`) replace every
pre-await record/watermark capture in the catalogue writers with one synchronous
commit boundary that reloads the latest durable row and current watermark inside
the same actor turn. The watermark never decreases; an observation below it
contributes only status/process facts; reviewed recovery facts and durable
metadata come from the current row; a forgotten/replaced terminal fails closed.
The durable ended-history receipt branch now fences the record, re-reads presence
under the fence, reloads the exact current attempt/restoration/full context and
context counter, requires confirmed cleanup, and repeats the validation after the
remaining directory awaits. A metadata edit in that gap yields `staleReview` with
no receipt, no transfer row and no transferred marker.

Genuine RED used the old writer logic with only inert suspension seams: a stale
publication and a direct reconciliation each rolled back a newer writer's facts,
metadata and context counter (with a lowered watermark), an exit finalization
rolled back metadata committed in its presence gap, and the durable-history
branch issued a receipt for a stale context. The four deterministic regressions
are
`suspendedStalePublicationCannotRollBackSecondWriterOrLowerWatermark`,
`suspendedDirectReconciliationCannotRollBackNewerWriterOrMetadata`,
`suspendedFinalizationCannotRollBackNewerFactsOrMetadata` and
`metadataMutationInsideDurableHistoryPresenceGapRejectsReceipt`; all pass after the
fix (70-test/3-suite focused Task 6/common run, exit 0).

Task 7 (`c74e387e40acd0aeeb5c7b9ceb543fa454a83fc5`) adds the owner-qualified
facade. `MultiplexedTerminalHost` keeps one handshake-validated connection per
registered build, routes new work to the directory's active runtime and every
existing operation to the Host that owns the attempt, and merges catalogues by
directory route so one logical record has one current row. Handshake HostID must
match the discovery record; duplicate terminal identities across owners are
refused rather than resolved; a superseded attempt never replaces the current row
or replays attention. Attachments are facade-owned virtual IDs mapped to one
owner's real child attachment, so a grant cannot cross owners. Retired history is
read only from each build's canonical catalogue with no service start. An
unreachable owner leaves healthy catalogues visible, records a local problem and
blocks new work until the retained selection is explicitly accepted; there is no
automatic older-build create and no second create on reconnect. Core adds
`HostRuntimeSummary`; `TerminalHost` adds `runtimeInfo(for:)` and `disconnect()`
with safe single-peer defaults, and `RemoteTerminalHost` supplies its async
`disconnect()` witness. Task 8 consumes `peer(for:)`, `runtimeInfo(for:)` and
`runtimeSummaries()`; cross-owner recovery remains its reviewed-import extension.

The facade suite was exercised against a temporary naive router variant
(UUID-only lookup, no conflict refusal, no route merge, automatic fallback): it
failed `staleSourceCannotReplaceNewRecordAttempt` and
`duplicateTerminalIdentityIsRejected` (3 issues), demonstrating the ownership
assertions are discriminating. The final `MultiplexedTerminalHostTests` (11
tests) and the 183-test/9-suite facade/common filter pass, as do the existing
lost-reply repository, RPC, native-tab and upgrade suites.

Final same-source qualification at clean tracked HEAD `c74e387` with the exact
ten `env -u` names: serial `swift test --no-parallel` exited 0, printing 1352
tests in 160 suites including the 1-test budget child (net 1351/159), 0 failures,
the same three inherited skips and 0 warnings in 973 s; `swift build`,
`swift build --product MuxHavenMac` and `git diff --check` exited 0 without
warnings. No wire, schema, capacity, layout or packaging interface changed, so
packaging was not rerun and the running-bundle guards remain intact. The later
commit on this branch changes only this tracked report: `git diff` from the
checked code commit through the Documentation commit names no Swift source or
`Package.swift`, and `git diff --check` still exits 0. Task 6's final
acceptance, Task 7 acceptance, Task 8–12, native UI/provider evidence,
signing/notarization and release remain outside this result.

### Task 7 review round 1 (`234f2d9`)

The first independent Task 7 review found six Important defects. Fix commit
`234f2d9767d259a1f39785c4747b946ac2d2c8a5` addresses them; Task 7 remains pending
re-review, while the Task 6 carry findings are independently closed.

1. **Lifecycle resurrection.** Connect/attach completion is now admitted only
   while the `disconnect` lifecycle epoch is current. Owner and joined connect
   callers share one token-fenced admission; a late peer is closed. Attach checks
   stopped/cancellation after the real owner grant, detaches it and refuses the
   virtual identity. `disconnect` clears streams/routes, cancels pending work and
   closes peers without waiting for cancellation-ignoring work; PTYs stay live.
2. **Managed identity / fail-open route.** Connection requires HostID, the
   negotiated `host-build.json` build key and an executing generation. Live PTY
   control re-reads current owner info and requires the route's exact generation;
   durable metadata remains valid across an older executing generation, and
   read-only history stays separate. Directory snapshot/route errors propagate
   and never become "no route"; managed current work fails closed. Tests cover
   matching HostID with wrong build, wrong live generation, and a real SQLite
   route-query failure delivering zero control.
3. **Retired pagination.** Read-only catalogues advance through successive
   bounded 200-row pages up to the requested window, with total-based exhaustion
   and read failures treated as "more available", not exhaustion. A 450+210-row
   two-owner regression passes through 400 → 610 → 660 rows.
4. **Retired operations.** `routedOwner` branches on the retired phase before any
   connect factory call. Preview/forget/input/attach/metadata/terminate/take-
   control are refused with zero connections and no second writer; catalogue
   history remains read-only.
5. **Lost-owner health.** The facade no longer treats `RemoteTerminalHost`'s
   cached `sessions()` return as health. It requires explicit
   `availabilityProblem() == nil` and current HostID/build info, keeps stale rows
   with a local problem, exposes no info, returns nil from per-terminal/runtime
   info, and keeps healthy owners usable.
6. **Current attempt / merge.** One transactional directory route read feeds the
   merge. A missing current target becomes an explicit `.unavailable`
   projection with durable logical metadata/order; source attention, tabs,
   activity, resume, harness session and retention proof are never substituted.
   Earliest observed `createdAt` keeps logical order. A merge epoch prevents a
   superseded overlapping merge from committing after a newer route read.

Genuine RED before the fixes: 22 facade tests / 34 issues, exit 1, across all six
groups (plus an isolated overlap RED, 1 issue). The final same-source qualified
serial run (exact ten `env -u` names, base `df47e8c` + dirty hash `edaf7263…`)
passed 1364 tests in 160 suites including the 1-test budget child (net
1363/159, 0 failures, same 3 inherited skips) in 783 s, with 2 pre-existing
`HarnessLocatorTests` warning lines surfaced by test recompilation;
`swift build` and `swift build --product MuxHavenMac` exited 0 with 0 warnings,
and `git diff --check` exited 0. No wire/schema/capacity/layout/packaging
interface changed. Full root-cause, contract and receipt detail is in the
ignored Task 7 report; Task 7 re-review and all native/release acceptance remain
open.

### Task 7 review round 2 (`1a22a5e`)

The Task 7 re-review returned five remaining Important items plus a rejected-
identity connection leak. Fix commit
`1a22a5e5135c7f7d3356782c9d1b3b3e8fa3822b` resolves them in the shared facade
boundaries; Task 7 acceptance remains pending re-review and the Task 6 carry
findings remain independently closed.

1. **Post-appearance admission.** The per-build connect task now owns the whole
   admission, applies stored appearance before publication, and rechecks
   stopped/epoch/cancellation after every remaining await. Owner, joined and
   new-work callers cannot receive a peer after teardown; an unpublished peer is
   closed exactly once.
2. **Rejected-identity cleanup.** HostID/build/generation rejection, missing
   runtime info, admission revalidation and lifecycle changes close a newly
   opened peer. A real-RPC regression opens 18 mismatched connections and proves
   the healthy Host's 16-client budget still admits a fresh handshake.
3. **Retired read faults.** A read-only open/page failure retains the last valid
   visible page, reports an owner-local problem and leaves exhaustion unknown;
   a later successful read clears it without a restart. Count-based exhaustion
   was replaced by one bounded next-row probe. The regression covers a missing
   catalogue file and a real page-decode fault across two retired owners.
4. **Retired admission and appearance.** `owner(for:)` and `peer(for:)` refuse a
   retired phase before any connect; `healthyInfo` refuses retired records; and
   appearance forwards only to cached peers whose current directory phase is not
   retired. Fresh-hook and previously-connected-then-retired regressions show
   zero new connections or forwarding while history stays readable.
5. **Bounded merge final result.** The final computation after three superseded
   attempts now takes an epoch and applies the same newest-committed-result rule
   as every other return. A deterministic three-supersession test commits a newer
   live target while the final computation waits and verifies the returned and
   published current record, attention and order.

Genuine RED before the fix: 29 tests, 15 issues, all confined to the five new
regressions. Focused GREEN passed 29/29; the facade/common filter passed 201
tests in 9 suites. Final same-source qualification at head `5b07aad` + dirty hash
`660e00ee…` passed serial `swift test --no-parallel` with 1370 tests in 160 suites
including the budget child (net 1369/159), 0 failures, the same 3 inherited
skips and 0 warnings; `swift build` and `swift build --product MuxHavenMac`
exited 0 with 0 warnings, and `git diff --check` exited 0. One earlier full
attempt hit the unrelated timing-sensitive `BudgetIsolationTests`
overflow/deadline assertion under unrelated host load; an isolated rerun passed
and the unchanged second full run passed. No wire/schema/capacity/layout/
packaging interface changed. Full root-cause and receipt detail is in the ignored
Task 7 report; native UI/provider, signing/notarization and release acceptance
remain outside this result.

### Task 7 review round 3 (`e07d35d`)

The second Task 7 re-review left one Important defect in final admission:
the initiating owner returned the shared connect task's value without a
post-await stopped/epoch/caller-cancellation check, while a cancelled new-work
caller could still launch after the stored-appearance await and, for the joined
path, poison `newWorkBlock` with a cancellation-derived failure. Fix commit
`e07d35d239e387f1b4effdf474842fc81a8b08d0` closes that boundary; the five
round-2 dispositions and Task 6 carry findings remain closed.

- The initiating and joined paths now use one `admitted` boundary: a stopped or
  superseded epoch throws `notRunning`, while caller cancellation throws
  `CancellationError`. The initiating await is outside the failure catch, so a
  caller-local refusal records no owner problem; real connect failures still do.
- `newWorkPeer` rechecks stopped and caller cancellation after the owner await,
  including the cached-owner path. Cancellation cannot block new work; a genuine
  transport failure still records its candidate problem.
- A published connection is rechecked after the final publication boundary.
  Teardown closes it exactly once; a losing admission never disconnects the
  shared peer, cancels the connect task joiners need, or terminates a PTY. An
  inert test-only publication barrier makes that boundary deterministic.

Genuine RED with only the inert seam and new tests: 31 facade tests, 6 issues,
exit 1 (the 29 prior tests passed). Failures were the cancelled initiating
create launching, the joined cancellation surfacing as `notRunning` and blocking
new work, and the owner reporting success after publication/teardown. Focused
GREEN passed 31/31. Final same-source qualification at head `b6e9562` + dirty
hash `527b6041…` passed serial `swift test --no-parallel` with 1372 tests in 160
suites including the budget child (net 1371/159), 0 failures, the same 3
inherited skips and 0 warnings; `swift build` and
`swift build --product MuxHavenMac` exited 0 with 0 warnings, and
`git diff --check` exited 0. No wire/schema/capacity/layout/packaging interface
changed. Full root-cause and receipt detail is in the ignored Task 7 report;
native UI/provider, signing/notarization and release acceptance remain outside
this result.

## Task 8 status

Task 8 is implemented at `7f0f14aab984b01c33882f0b09e0a25da81fd7df`
(`feat(host): recreate individual records on the active Host`). Round 1 review
corrections are commit
`9aa7aa4` (`fix(host): harden individual record recovery`); round 2 corrections
are commit `514f8ac2b064f1885212bcd21ce3d18b98a8bcb6`
(`fix(host): preserve upgrade cleanup and retry proof`); round 3 corrections are
commit `c0dc6272d27cd01b87555e3f897b9a2e21b063d3`
(`fix(host): revalidate upgrade destinations on retry`); round 4 corrections are
commit `143cfcd37578ab1c56ce8173c081ab50d70e7672`
(`fix(host): fence retry validation to durable instances`); round 5 corrections
are commit `c56917eb00de25f91af45140917851deb61c1082`
(`fix(host): fence source-end admission to durable authority`). Task 7 and
Task 8 independent reviews are closed. Task 9 is **pending independent review**
and is not accepted by this note. The initial implementation added the durable
coordinator, retained-history recovery review/import, directory
retry/cancel/attempt queries, target-side reviewed authorization and the facade
recovery join. Its full contract, fault matrix and initial receipts are in the
ignored `task-8-report.md`; this tracked note records the durable boundaries and
the review corrections.

### Task 8 round 1 review fixes (five findings)

1. **Ended history requires affirmative cleanup.** Ended/retired recovery now
   requires the exact canonical `transfer_attempt_cleanups` row for the record,
   terminal, original HostID and original generation to be `confirmed` on both
   the coordinator and target Host. A missing row, an `unconfirmed` row, a
   mismatched record/terminal/Host/generation or a read error fails closed. The
   ordinary managed `terminate` path now persists the unconfirmed intent before
   the destructive step and confirmed cleanup only after the local PTY plus
   owned-execution cleanup succeeds, so missing cleanup cannot be laundered by a
   new operation ID. Explicit committed interruption remains a distinct reason
   and is still authorized by its own committed retention/new-generation proof,
   not by absence or a new generation alone.
2. **Independent clients join one owner effect.** The source Host now joins a
   duplicate `endForUpgrade` for the exact same plan on its owner side, and the
   target Host joins a duplicate `importForUpgrade` for the exact same
   authorization. A losing independent facade/directory/coordinator therefore
   receives the winner's result instead of treating a pending fence or
   unconfirmed reply as its own failure. A different plan/authorization for the
   same operation remains `wrongOwner`. The directory's exact same-phase
   `advance` is idempotent only when source, target and issue all match; changed
   source/target or a different phase still follows the existing CAS rules.
   Failed explicit retry, unknown-no-replay and capacity/ownership semantics are
   unchanged.
3. **New conversation wins over the form's target.** The public facade checks
   `newConversation` before an explicit `OpenCodeResumeContext`. The fresh choice
   uses the selected launch directory and configuration as
   `.freshHarness(harness, ...)`, accepts an empty conversation ID, and never
   invents a resume or copies the old saved resume. A separate configuration
   argument overrides a saved resume configuration, while an explicit target keeps
   its own configuration when no override is supplied. A public
   `recover(target:newConversation:true)` regression covers the empty-ID case.
4. **Destination repair stays distinct from source proof.** Retained recovery
   keeps the immutable source attempt (record, terminal, original Host generation,
   metadata and independent context counter) as its authorization anchor. The
   explicitly reviewed destination may differ from the old saved descriptor:
   a confirmed child->parent, root/storage or configuration change is validated by
   the existing target OpenCode native proposal/recovery rules and target
   preflight; the regression covers a confirmed parent, relocated native storage
   and configuration replacement. Live source-end upgrades keep the strict exact
   reviewed-source
   equality; this relaxation applies only to explicit retained recovery. Source
   facts changed after the review still fail as stale.
5. **Public retry resolves the bound operation first.** `recover(oldID,
   operationID:)` now reads and validates an existing recovery review and its
   exact terminal before requiring the old visible CURRENT row or preparing a new
   source context. The same bound operation returns a committed target, or repairs
   the original pinned `startingTarget` after a lost reply or same-build source
   row overwrite, with one target attempt. A different terminal, record or changed
   request cannot consume that operation. Committed outside-known outcomes remain
   observable; an unknown pinned target is never replayed and no new target
   generation is rewritten.

The target's ended-history check now also requires the exact confirmed cleanup;
the previous host-wide "no unresolved row" check was insufficient. The target
still refuses transferred attempts and unresolved transfer ends, and its
same-build interruption branch remains separate.

### Task 8 round 2 review fixes (three findings)

1. **Failed cleanup proof stays sticky through the producer.** Ordinary
   managed `terminate` now reads the exact attempt-qualified cleanup row before
   destructive work. An existing `unconfirmed` row is never overwritten by a
   retry whose owned lease/cache is already empty: the local end is still
   submitted for an explicitly selected TUI, but the call fails
   `sourceEndUnconfirmed` and `.confirmed` is never written. A clean end persists
   the intent, submits termination, then requires the owner to positively observe
   every selected terminal present and non-live before confirmation; a
   still-`.terminating` process, a missing cache row or an empty list is not an
   end. `terminateForQuitAdmitted` applies the same rule per terminal, still
   persists the acknowledged partial ended state after an owned-cleanup failure,
   and leaves the unresolved attempt cleanup visible to historical recovery,
   transfer and retirement gates. A later operation/retry cannot launder it
   through lease or process-list absence.
2. **A pending effect's observer joins instead of failing it.** The coordinator
   runs its pre-effect source/target review only while the durable phase is
   `prepared`. An independent observer that sees `endingSource` joins the exact
   owner-side `endForUpgrade` flight; the owner admission still revalidates route,
   attempt/generation, full reviewed context and the independent counter before
   any destructive step, so a truly stale/changed source still fails closed
   without a replacement. The directory's exact same-phase `advance` no-op now
   requires full source, target and issue equality, including `nil` CURRENT target
   versus a supplied target; a rejected self-transition writes no row and changes
   neither ownership nor capacity accounting.
3. **Public fresh retry uses the initial configuration precedence.** Initial
   `newConversation` stores `configuration ?? target.configuration`, and stored
   request validation now applies that same effective value for both fresh and
   OpenCode restorations. An exact repeat with target A plus override B returns
   the committed target or repairs the pinned attempt; a changed override C or
   foreign terminal still fails. Fresh-flag precedence, empty conversation IDs,
   explicit destination repair and live-upgrade exact review are unchanged.

### Task 8 round 3 review fix (one finding)

**A receipt-less explicit retry validates the destination before ending the
source.** `retryUpgrade` previously reopened a failed, receipt-less operation as
`.endingSource` with `issue: nil`, indistinguishable from a fresh executor's
already-reviewed cleanup intent. `execute` therefore skipped its `.prepared`-only
preflight and retried the end with an unchanged-invalid destination, ending a
live source before the target import failed.

A receipt-less reopen now retains the failure issue as a durable retry marker; a
malformed failed row without one fails closed as `staleReview`. For that marked
`.endingSource` the coordinator runs a nondestructive target-only preflight
(pinned target identity/capabilities/phase plus working-directory, configuration,
native-recovery and fresh-harness checks) without rerunning source cleanup
review, then durably CAS-clears the marker through
`confirmUpgradeRetryTarget` before the owner-side end. An observer that arrives
after the marker is cleared sees an ordinary, destination-validated
`.endingSource` and joins the exact owner-side `endForUpgrade` flight without
repeating either review. Independent coordinator/directory actors share the
durable marker and CAS; the owner admission still revalidates route, attempt,
generation, full context, counter and sticky cleanup proof before destruction.
No uncertain end, pending cleanup, pinned outcome or receipt is reset or
replayed, and no schema/wire/capacity interface changed.

The regression prepares a valid operation, removes its controlled private target
directory, observes `execute` fail `.recoveryUnavailable` with the source live
and zero owner effects, retries the same operation through an independent
coordinator/directory while still invalid (source live, zero end/import calls,
no transfer-end/cleanup intent, no target record, same durable operation), then
recreates the directory and completes that exact retry with one end, one import
and one target session.

### Task 8 round 4 review fixes (two findings)

1. **Stale retry validation was marker-based.** `confirmUpgradeRetryTarget`
   matched only plan, `.endingSource`, a non-nil issue and absent receipt, so a
   validator paused before confirmation could consume a later fail→reopen retry
   that repeated the same phase/plan/issue text. `retryUpgrade` now also creates
   a private per-operation `retry_validations` row with a new UUID token for each
   receipt-less reopen. The coordinator reads that exact instance before target
   preflight and consumes it with a durable CAS; a replaced/failed/absent token
   returns stale and never authorizes the source end or target import. A same
   consumed token may join its owner operation.
2. **Losing validation could fail a winner's cleanup.** The old failure path
   called phase-only `markFailed` after another validator consumed the marker and
   began owner cleanup, which could abort the transfer with an ended source.
   `failUpgradeRetry` is now an exact-token transaction: pending fails the row and
   operation atomically; consumed joins without mutation; replaced/absent/failed
   is stale and writes nothing. The coordinator no longer catches retry-validation
   errors into a shared-phase failure.

The directory layout is now **user_version 2** with the private
`retry_validations` table. Version 1 is rejected intact before journal/schema
mutation; no issue marker is converted into validated/consumed proof. The former
strict writer (round-3 source `c0dc627`) admits only version 0/1, so it rejects
this representation without bypassing the fence. File/UID/0700/0600 checks and
the 32-slot capacity/source-slot rules are unchanged.

### Task 8 round 5 review fixes (two findings)

1. **Source-end authority survives submission.** A retry token was confirmed and
   then discarded before the source-peer await/RPC, while the source owner
   admitted only the durable phase. A delayed observer could therefore fail a
   pre-forward transport call, let a new retry reopen, and then deliver the old
   admitted plan under the newer phase. The directory now adds the private
   `source_end_admissions` row before any possible source-end submission. The
   transaction requires the exact plan/route/current source and, for a retry,
   the exact already-consumed validation instance; it refuses a pending/failed
   retry or any changed plan/context. The row is idempotent for the same admitted
   operation and is never rewritten, revoked or downgraded.
2. **The owner requires that admission.** `endForUpgrade` refuses a phase-only
   `.endingSource` row, even a direct call, before cleanup intent, PTY
   destruction or a receipt. Every initial, joining and retry caller uses the
   same boundary. After admission, transport failure, timeout, cancellation,
   silence or restart leaves `.endingSource` with no retry marker rather than a
   failed/reopenable successor: a locally pre-forward error does not prove the
   admitted call cannot arrive. The same exact plan may rejoin that admitted
   operation; an explicit failed→reopened successor is refused. A committed
   receipt still supports the existing pinned-target reconciliation and never
   spawns twice.

The directory layout is now **user_version 3** with
`retry_validations` and `source_end_admissions`. Both private authority tables
are checked as exact owning DDL (columns, nullability, key shape and constraint
variants) before journal/WAL or schema mutation. Version 2 and version 1 layouts
are rejected intact; no old consumed retry marker is converted into admission,
deleted or migrated. The round-4 writer admitted only version 0/2, so it rejects
this representation without bypassing the boundary (source-level guard evidence;
no old binary was executed). Normal fresh creation, data preservation, 0600 mode
and the 32-slot capacity/source-slot rules are unchanged.

### Task 8 validation and receipts

The pre-fix exploratory RED run used the new behavioral tests against the
unmodified production code: 68 tests in 3 suites, 10 issues, exit 1. It exposed
missing-row ended recovery, the independent-facade shared `endingSource.failed`
write, target-first new-conversation handling, exact saved-descriptor rejection
for a reviewed parent/config repair, and public old-ID retry failing after commit
or same-build publication. Log SHA-256 `854d0689…`; start/end were not captured
for that exploratory run.

Focused GREEN after the fixes: 68 tests in 3 suites passed, exit 0, log SHA-256
`9149ef33…`. The previously loaded four OpenCode-service timing failures and the
earlier wrapper-error history remain historical evidence and are not claimed
fixed by this round.

One final same-code qualified serial `swift test --no-parallel` used the exact
ten child-only `env -u` names from `validation-environment.md`:

- Base HEAD `7f0f14aab984b01c33882f0b09e0a25da81fd7df`; code/test commit
  `9aa7aa4`; code diff SHA-256
  `8a81c3fb448585d9f939294dd6068a02758d0ae4e618eca931ed67b2416ddfdf`.
- Start `2026-11-02T17:05:29Z`, end `2026-11-02T17:16:32Z`, exit 0; log SHA-256
  `4e4a19a8932331f57dde438c2d2add3afd2265324074a7dbc21d19f69e76d8dc`.
- Nested runs: 282/37, 37/7, 1/1 budget child, 911/88, 167/29 →
  child-inclusive **1398 tests / 162 suites**, net 1397/161, **0 failures**, the
  same three inherited skips (`childWaitDoesNotBlockCooperativeProgress`,
  `runningLookupDoesNotBlockCooperativeProgress`,
  `nativeResumeAndConfigSurviveHostLoss`), and **0 warning lines**.
- `swift build`: exit 0, 4.0 s, log SHA-256 `8648078d…`; `swift build --product
  MuxHavenMac`: exit 0, 1.0 s, log SHA-256 `ef213ded…`; both used the same exact
  ten `env -u` names and had no warning lines. `git diff --check` exited 0.

The round-2 corrections were RED/GREEN under the same exact ten child-only
`env -u` names. New behavioral tests first failed against the unmodified
production: 124 tests in 4 suites, 11 issues, exit 1 (log SHA-256
`d78f4910…`). After the fixes the four directly affected tests passed (4 tests
in 3 suites), then the focused coordinator/owner/directory filter passed 124
tests in 4 suites, and a 14-suite related filter passed 297 tests; all exit 0.
The final same-code serial `swift test --no-parallel` on code diff SHA-256
`cf32ab41…` (commit `514f8ac`) passed 914 tests in 88 suites, with nested runs
282/37, 37/7, 1/1 budget child and 167/29 → child-inclusive **1401 tests / 162
suites**, net 1400/161, **0 failures**, the same three inherited skips and
**0 warning lines** (log SHA-256 `41d74f1c…`). `swift build` and `swift build
--product MuxHavenMac` exited 0 with no warnings. `git diff --check` exited 0;
the staged binary diff SHA-256 equals the tested dirty diff and the code commit.
Packaging and Node checks were not rerun because no bundled helper, bridge,
resource layout or packaging interface changed; their guards remain intact.

The round-3 retry regression first failed against the unmodified production:
1 test, 6 issues, exit 1 (log SHA-256 `1f173f16…`): the identical retry ended
the live source and attempted one target import/spawn. After the fix the direct
test passed, the final focused coordinator/owner/directory filter passed 125
tests in 4 suites, and a 15-suite related filter passed 305 tests; all exit 0,
with the existing independent-observer test unchanged. The final same-code
serial `swift test --no-parallel` on code diff SHA-256 `e19bbc92…` passed 915
tests in 88 suites, with nested runs 282/37, 37/7, 1/1 budget child and 167/29 →
child-inclusive **1402 tests / 162 suites**, net 1401/161, **0 failures**, the
same three inherited skips and **0 warning lines** (log SHA-256 `0de7cf3a…`).
`swift build` and `swift build --product MuxHavenMac` exited 0 with no warnings;
the first product wrapper invocation did not reach the build because zsh did not
split a loop variable (`unable to invoke subcommand: swift-build --product
MuxHavenMac`), and the literal-argv rerun is the receipt. `git diff --check`
exited 0; the code commit reproduces the tested diff. Packaging and Node checks
were not rerun because no bundled helper, bridge, resource layout or packaging
interface changed.

The round-4 fixes added two deterministic concurrency regressions before the
production change. The final genuine RED run used the exact ten child-only
`env -u` names: 2 tests in 1 suite, 21 issues, exit 1, start
`2026-11-02T18:52:55Z`, end `2026-11-02T18:53:09Z`, log SHA-256
`9ffa5e5a…`. It showed the paused stale validator A ending the source and
importing a target after instance 2 was reopened, and the losing validator B
writing the shared `.endingSource` to failed after the winner consumed the same
instance and persisted the source-end intent. After the fix the two schedules
passed, then the five direct regression/authority/layout tests passed (5 tests
in 2 suites), the focused coordinator/directory/upgrade filter passed **130
tests in 4 suites** (log SHA-256 `e826ed91…`, 0 warnings), and the related
15-suite filter passed **315 tests in 15 suites** (log SHA-256 `d97b1679…`,
0 warnings), all exit 0.

The first same-code full serial attempt exited 1 with one existing real-clock
timing issue in `OpenCodeMonitorTests.realClockStartupBudgetIsBoundedToFifteenSeconds`
(`hanging: false`); the isolated rerun of that exact test passed both arguments
after 31.5 s. This timing failure is retained as history, not treated as a
product pass. The corrected same-code attempt then passed: start
`2026-11-02T19:15:36Z`, end `2026-11-02T19:25:50Z`, exit 0, log SHA-256
`9f1814d2…`; nested runs 282/37, 37/7, 1/1 budget child, 920/88, 167/29 →
child-inclusive **1407 tests / 162 suites**, net 1406/161, **0 failures**, the
same three inherited skips, **0 warning lines**. `swift build` and
`swift build --product MuxHavenMac` exited 0 with no warnings (log SHA-256
`f91fbd61…` and `381f66c7…`). The tested dirty diff SHA-256
`369923fa…` is reproduced by code commit `143cfcd3`; `git diff --check` exited
0. No packaging or Node run was needed: no bundled helper, bridge, resource
layout or packaging interface changed.

The round-5 code/test fix is commit `c56917e` (tested diff SHA-256
`dc10125d…`). Before the production change the seven behavioral tests recorded
21 issues (exit 1) against the unreviewed phase-only/token-dropped behavior and
schema acceptance; after the fix they passed 7/3, the focused
coordinator/directory/upgrade/multiplexed filter passed 166/5, and the related
coordinator/recovery/upgrade/directory filter passed 267 tests across its nested runs (all exit 0). The final
same-code serial run used the exact ten child-only `env -u` names, start
`2026-11-02T20:28:08Z`, end `2026-11-02T20:36:55Z`, exit 0, log SHA-256
`f527a11f…`; nested runs 282/37, 37/7, 1/1 budget child, 925/88, 167/29 →
child-inclusive **1412 tests / 162 suites**, net 1411/161, **0 failures**, the
same three inherited skips and **0 warning lines**. `swift build` and
`swift build --product MuxHavenMac` exited 0 with no warnings (log SHA-256
`3268cc6e…` and `f1d2ce47…`). A first full foreground run was terminated by the
execution environment after 5m06s (exit 143, no failure line); a prior full pass
on the same production before the warning-only test cleanup exited 0; a broad
full run observed one unrelated controlled OpenCode-service fixture race
(`failedReadinessReapsChild` redirect, 1 issue), and the exact isolated test
passed. All are retained as history; the final run above is the qualification.
The round-5 layout is **user_version 3** with exact-validated
`retry_validations`/`source_end_admissions`; versions 1/2 are rejected intact
with no migration or marker conversion. The round-4 writer admitted only 0/2, so
it rejects version 3 by its source-level guard (no old-binary execution claim).

Rounds 1–3 did not change wire messages, capabilities, schema versions/columns
or packaged layout. Round 4 added only the private directory `user_version 2`
plus `retry_validations`; round 5 advances that private layout to version 3 with
the source-end admission table. The wire protocol, capability set, capacity (32),
source-slot transfer rule, source catalogue writer and bridge interface are
unchanged. The test fixture is a private
`sessions.sqlite` and a synthetic v1 OpenCode executable in temporary
directories; no user provider, account, global shell file, personal Host,
service registration, keychain/Developer ID, BTM/launchctl, native gate, install,
reboot, release, Xcode, push, PR or merge action was performed. Task 3's retained
fixture and the legacy base binary remain untouched.

### Task 8 concerns / open boundaries

- Owner-side joining is per Host owner process and is backed by the durable
  directory CAS after restart. Independent GUI/directory/client actors converge
  in the tested path; a crashed owner with a pending fence still fails
  conservatively and requires explicit recovery.
- Retry destination validation is point-in-time. A receipt-less reopen now also
  has a private durable per-operation token: a status reader can see the retried
  failure issue while the phase is again `endingSource`, but the token, not the
  issue text, authorizes the first end. A destination changed after that
  validation/token consumption can still fail after an irreversible source end,
  matching the pre-existing initial-path window; validation is not continuous.
  Version 1 directory layouts are rejected intact and require a separately
  approved migration if a real deployment is ever discovered.
- `startingTarget`/`committed` still do not claim provider-confirmed conversation
  restoration; Task 11 must present that distinction only from target Host
  evidence.
- The synthetic native provider covers the v1 proposal/recovery boundary, not a
  live OpenCode TUI, GUI interaction, signing/notarization or release acceptance.

## Task 9 status

Task 9 is implemented at `4969aa7099ed99c101deb79500a5920403bd4596`
(`feat(host): safely adopt and retire the legacy singleton`) and
`6cfb3c915769642416bbaed91419f458d0b47bd9`
(`fix(host): keep legacy adoption Darwin-only`) and
`98d2eaba6d3cba6f11cb2571fec408e35523953d`
(`test(host): bound actual legacy child cleanup`). It is **pending independent
review** and is not accepted by this note. The task adds the
single-use source lock/archive/import/sentinel flow, the Mac lifecycle chooser
and exact published-runtime inspection; the detailed contract, receipt hashes and
open boundaries are in the ignored `task-9-report.md`.

Host adoption is private `LegacyHostAdoption` plus schema-4 directory
`legacy_adoption`. The exclusive original instance lock is held across a
WAL-consistent SQLite backup, exact legacy schema/integrity/digest validation,
idempotent target import, atomic `user_version=2147483647` sentinel publication
and the final adoption-marker commit. `prepared`, `archived`,
`sentinelPublished`, `imported` and `adopted` are durable phases; the single row
sets the directory maintenance gate from the beginning and clears it in the
commit transaction, so a crash at any phase blocks managed allocation until the
same adoption resumes. The archive remains under the private directory and is
never deleted; a missing legacy database still receives the durable marker, while
a substituted archive, unknown schema, busy source or permission failure is
refused without importing or manufacturing a live attempt/route/cleanup receipt.

Mac `HostLifecycleController` selects legacy while no adoption row exists, blocks
during a pending adoption, and selects the verified managed runtime after
adoption. `BackgroundHostService.ensureRunning()` uses that choice before any
top-level legacy registration and never re-registers the old singleton after the
marker. Registration/status and service commands remain injected external
boundaries; no ServiceManagement, signing or launchd action was performed.

The new adoption/controller/service tests and the affected deployment checks
passed under the exact ten child-only `env -u` names. The final same-code serial
suite at combined code diff SHA-256 `1da4f923…`/HEAD `98d2eab` exited 0 with
child-inclusive 1427 tests / 164 suites (net 1426/163), the same three inherited
skips (`childWaitDoesNotBlockCooperativeProgress`,
`runningLookupDoesNotBlockCooperativeProgress`,
`nativeResumeAndConfigSurviveHostLoss`), no new skip and no warning lines.
`swift build` and `swift build --product MuxHavenMac` exited 0. The preserved
actual legacy binary (`9bf92f8d…`, 20,597,040 bytes) was executed only against
the production sentinel in a private disposable namespace/HOME and exited at the
marker before reconciliation/spawn. This is not
ServiceManagement/BTM/signing/native-UI evidence. AppModel/facade attachment
after adoption remains Task 11; packaging was not rerun because no
assembly/bundled interface changed. The internal directory layout is now version
4; versions 1–3 are rejected intact with no migration.

### Task 9 round 1 review fixes

Review round 1 (seven findings) is addressed by code/test commit `77b4d95`
(`fix(host): preserve legacy adoption authority and durability`) on top of
`331876e`. The code diff SHA-256 is `a0f0b775…`. It adds complete
WAL-visible archive/source row comparison before sentinel replacement, archive
file/new-directory/source fsync before phase commits, imported-record directory
route authority, target ownership through exact validation and final commit,
immutable post-commit provenance checks, exact legacy schema reuse in read-only
opening/archive checks, and the corrected three-skip narrative. The behavioral
RED (26 tests/2 suites, 53 issues, exit 1, log `d275f0e7…`) covered the changed
same-count source, sync faults, route absence, target-lock release, tampered
partial/complete imports, post-adoption count changes and unknown legacy DDL.
Final focused/affected checks passed 20 and 176 tests; the same-code serial suite
(`2d7c2d29…`, exit 0) passed child-inclusive 1439 tests/164 suites (net
1438/163), with the same three inherited skips and 0 warnings. Builds
`224aa6fa…`/`2954a72b…` exited 0. Task 9 remains **pending re-review**; Task 8
remains independently closed. Details and receipts are in the ignored
`task-9-report.md`.

### Task 9 round 2 review fix

Re-review finding 5 (exact stored import verification) is addressed by code/test
commit `62cd4d6` (`fix(host): verify every stored legacy import projection`) on
top of `bf82d8c`; the code diff SHA-256 is `7e046972…`. The stored-import verifier
now reads every `records`/`attempts` row through a raw typed row path instead of
`compactMap`-filtered identifier blobs. It rejects any NULL, non-text or
non-canonical identifier, compares every persisted projection (`terminal`,
`active`, `generation`, `updated`, payload and the save-produced
`context_revision`/`context_fingerprint`), and requires exact record/attempt
pair subsets. The expected context columns reuse the production save helper.
Crash-resume tests cover both pending and complete-before-commit boundaries with
projection-only terminal/context corruption and malformed extra NULL or invalid
UTF-8 identifiers, without overwriting foreign rows, archive, sentinel or the
maintenance gate. Unchanged canonical terminal lookup and legitimate partial
resume completion also pass.

The behavioral RED (`22 tests/1 suite`, 60 issues, exit 1, log `b3ae634e…`) had
12 of 16 corruption cases accepted by the old verifier. Focused GREEN was
`6/1` Mac plus `22/1` Host; affected checks were `6/1` Mac plus `178/8` Host.
The final same-code serial suite (log `91e6bd63…`, exit 0) passed
child-inclusive 1441 tests/164 suites (net 1440/163), with the same three
inherited skips and 0 warnings; the actual preserved legacy binary
(`9bf92f8d…`) passed its sentinel-refusal test. Builds `c0b28009…`/`b8e46b10…`
exited 0. Task 9 remains **pending re-review**, not accepted. Literal
invocation/environment/source/timing/exit metadata and the exploratory filtered
run that hung in `HostRuntimeDeploymentTests` (those tests passed in the full
suite) are recorded in the ignored round-2 receipts and `task-9-report.md`.

## Task 10 status

Task 9 remains closed by independent review. Task 10 is implemented at
`ba4daacf353fdc270086437087308df22163535a`
(`feat(app): retire drained Hosts and coordinate explicit full updates`) and
`ccf738c7de47fe15c09deb3b5efd4ee1585744de`
(`fix(app): keep mapped removed runtimes deferred`); its combined diff SHA-256 is
`6bbaaff9…`. It is **pending independent review** and is
not accepted by this note. The detailed contract, RED/GREEN and qualification
receipts are in the ignored `task-10-report.md`.

The private Host directory is now schema 5. A new exact `update_reviews` row
persists the confirmed `HostUpdateReview`, phase and typed `HostUpdateResult`;
the allocation gate is set/cleared in the same directory transaction and is
distinct from legacy adoption's maintenance ID. Exact current route attempts and
operation authority are revalidated instead of trusting the directory revision.
Task 8 unknown outcomes and source-end admissions are never reset or reclaimed.

Mac `HostLifecycleController` now exposes `retireEligibleRuntimes()`,
`reviewUpdateAll()`, `updateAll(_:)` and `recoverInterruptedUpdate()`. Idle
non-active builds retire through a real owner receipt, exact-generation check,
successful unregistration, positive unmapped lock observation and exact verified
bundle identity; unknown/mapped/unregister-failed resources stay deferred with
history intact. Explicit End all includes detached/multiowner attempts, returns
truthful ended/retired/unresolved evidence rather than a success Boolean, skips
target activation on partial failure, activates/registers only the verified
target, and releases a crashed maintenance gate without continuing destruction.
AppModel/facade/UI wiring remains Task 11.

The new 15 Mac maintenance tests, 5-service/mapping/removal checks, Task 8
authority test and schema checks passed under the exact ten child-only
`env -u` names. The same-code serial suite (`4a73108e…`, exit 0) passed
child-inclusive 1460 tests / 166 suites with the three inherited skips plus the
absent private legacy-fixture skip, 0 warnings and 0 failures; the preserved
actual legacy binary (`9bf92f8d…`) passed when supplied that fixture
(`71e8a975…`). Builds `1778bb0c…`/`268ce3df…` exited 0. The broader run that
hung in an unrelated `HostRuntimeDeploymentTests` Security wait is retained as
historical, not a pass; those tests passed in the full suite and an isolated
serial run. Packaging was not rerun because no app-assembly/bundled-interface
guard changed. Native UI/provider/signing/distribution acceptance remains
unverified.

## Remote qualification attempt, 2026-11-05

### Scope and method

The user's later handoff supersedes the earlier qualification tooling. This
attempt used ordinary repository commands and existing tests only: no
`.superpowers/` capsule, `qtest` wrapper, budget ledger, receipt manifest or new
verification framework, and the four untracked 2026-11-05 version-probe
documents were left untouched. Backing up the branch to its upstream, running
the checks on the remote arm64 machine and repairing the entry-file rename were
explicitly authorized. The authorized backup `git push -u origin
feat/host-upgrades-tasks-2-11` succeeded and left the remote branch at
`17d72fa`; the squash sync described below then committed locally as `4b79695`
on top of that pushed commit. Nothing after that backup was pushed: the three
local fix commits and this report append have no remote counterpart, and no PR,
no merge into `main`, no install and no publishing were performed. **Task 12
remains excluded**. Task 11 (AppModel/facade/UI wiring) and the final
whole-branch review are **not started**.

The branch was synchronized from `main` by squash merge and committed as
`4b79695` (`chore(host): sync main into host upgrades`). That commit also
contains the user-approved byte-identical rename `Apps/MuxHavenHostService/main.swift`
→ `Apps/MuxHavenHostService/MuxHavenHostService.swift` plus its project/YAML
references: a Swift 6.2 build rejected the old entry file name. SwiftPM treats a
file named `main.swift` as an implicit top-level entry point, while the same
`@main` service module is also compiled as an importable executable module for
tests, so the compiler reported that `@main` cannot be used in a module that
contains top-level code. The rename removes the implicit entry-point file; the
file content is unchanged (both forms hash to
`d87173e8df144f326fbe4ae99d28cf1285280307`). The renamed tree
(`0d8fe75`) was then tested; its directed source-provenance and host-build
manifest checks passed. Three narrow fixes from this attempt were
committed locally on top of it (see the commit inventory below); their tested
implementation tree `cdc93889…` is the tree this section reports, and it is
identical to final implementation `HEAD` before this documentation-only append.
Every change was reviewed once independently; the reviews found no findings in
the five fix files or the app delta. They are not re-reviewed here.

### Environment and prerequisites

Remote host, later observed after a reboot and OS update that this work did not
perform: macOS 26.7.2 build 25G332, arm64, Swift 6.2.4, Xcode 26.3, Python
3.12.10, Node 26.3.0, 18 cores, swap free and no competing builds. Earlier entry
observations were macOS 26.4.1 and Swift 6.2.4/Xcode 26.3. Paths below use the
normalized `$ROOT` (the isolated task directory), `$PYTHON` (3.12.10) and `$NODE`
(26.3.0) variables; absolute machine paths are deliberately omitted. `$ROOT` is
not the source checkout: the task-owned source checkout is `$ROOT/src`, while
the scratch and cache directories used by the commands below are its siblings,
`$ROOT/build-repair` and `$ROOT/swiftpm-cache`. Every `swift test`/`swift build`
command below runs from `$ROOT/src`, with those two directories outside the
repository so the tested tree stays clean.

The task-owned source checkout needs a temporary git repository for portable
`cloud_upload` fixtures, and its `.build` is a symlink to a task-owned scratch
directory so bundled helpers resolve exactly as in a normal checkout. A first
full run before that link existed was invalid (128 issues from missing-path
fixtures); only the task-owned link was restored, with no source change, and the
authoritative run below is a separate rerun. An earlier shared SwiftTerm cache
miss and a poisoned module cache were false starts resolved in fresh task-owned
scratch directories without source changes. The default full run in the plan's
earlier section and the run below used `swift test` without `--no-parallel`;
Swift Testing's internal parallelism was left at its default.

### Version-probe fixture repair

The historical hypothesis that the eight `.timedOut` failures came from Python
start-up under memory pressure was **not reproduced or proven**. The
deterministic regression instead injects a 2.5s interpreter start-up stall,
longer than the probe's 2s bound, and asserts that a snapshot does not wait on
interpreter initialization. Against the previous single-file fixture it failed
as intended: `snapshotDoesNotWaitForServiceInterpreterStartup` at
`OpenCodeServiceSnapshotTests.swift:90`, `timedOut`, exit 1, 2.013s. With the
launcher answering the exact `--version` probe in `sh` and only then `exec`ing
the Python service, it passes in 0.012s and the same focused run is 6 tests/1
suite, exit 0. The fixture keeps the controlled stdin pipe, the PID and the exit
status; the slow-startup variable is test-only.

The production probe is unchanged: `Packages/MuxHavenIngress/Sources/MuxHavenIngress/OpenCodeVersionProbe.swift`
still clamps the deadline to `min(requestedDeadline, .now + .seconds(2))`, polls
at 5 ms and rejects output above 16 KiB, and
`OpenCodeVersionProbeTests/probesExactExecutableAndBoundsOutputAndTime` plus the
other version tests keep their assertions. `final-exitcheck-snapshot-probe.log`
reports 14 tests/2 suites exit 0 for the snapshot and probe suites. The quiet
exact filter before the fix was 99 tests/3 suites exit 0, and after it is again
99/3 exit 0; the earlier 8-test timeout signature did not recur, so its
relationship to this change is unproven. No `cleanup was inconclusive` line
appears in any of the focused, exact-filter or combined logs, and
`shutdownJoinsHeldEndingOperationAndPreservesFailure` passes there (0.625s).

### Native signing gates

The 13 `HostRuntimeDeploymentTests` cases that compile or sign real bundles or
reach the real Security/ServiceManagement boundaries, plus
`BackgroundHostUpdateTests/refreshWaitsForUnregistrationAndBlocksCompetingRegistration`
(which calls no-argument production `ensureRunning()`), now carry
`.enabled(if: NativeSigningTests.enabled, NativeSigningTests.reason)`. The
shared helper in `HostRuntimeDeploymentTests.swift` enables them only when
`MUXHAVEN_NATIVE_SIGNING_TESTS == 1`. That variable was never set and no gated
test was executed, so a default `swift test` performs no real signing, Security
or service registration. `gated-native-skips-trueexit.log` reports 38 declared
tests in 2 suites, the same 14 skip reasons naming the variable, 24 executed,
exit 0.

### Focused and combined checks

| Check | Result |
| --- | --- |
| `swift test --filter 'OpenCodeServiceRegistryTests\|OpenCodeServiceServerTests\|HostUpgradeRPCTests'` | 99 tests / 3 suites, exit 0 |
| Combined Task 7 filter: 16 listed suite names run as one `swift test --filter` (below; 20 suites matched) | 477 declared, 14 skipped (the same 13 native plus absent legacy), 463 executed, exit 0 |
| `final-exitcheck-snapshot-probe.log` | 14 tests / 2 suites, exit 0 |
| `SessionControlTests` focused | 4 tests / 1 suite, exit 0 (0.453s) |
| `HostRetirementTests` focused | 28 tests / 1 suite, exit 0 (6.776s) |
| `HostLegacyAdoptionTests` focused | 8 tests / 1 suite, exit 0 (0.175s) |
| `swift build` (same scratch/cache flags) | exit 0 |
| `swift build --product MuxHavenMac` (same flags) | exit 0, product build complete |
| `$NODE --test scripts/opencode-bridge/bridge.test.mjs` | 127 tests, 0 fail, 0 skipped, exit 0 |
| `$PYTHON -B -m unittest discover -s scripts/release/tests -v` | 142 tests, exit 0 |
| `$PYTHON -B release/test_source_provenance.py -v` | 4 tests, exit 0 |
| `$PYTHON -B scripts/app/test-host-build-manifest.py -v` | 15 tests, exit 0 |
| `$PYTHON -B -m unittest -v scripts.release.tests.test_native_project` | 1 test, exit 0 |

The combined Task 7 filter was this ordinary command, run from `$ROOT/src`
(parameter order is as invoked and does not affect the result):

```
swift test --filter 'HostMaintenance|HostUpdateAllTests|HostRetirementTests|HostRuntimeDeploymentTests|HostLifecycleConnectionTests|HostLegacyAdoptionTests|HostDirectoryStoreTests|HostUpgradeRPCTests|LegacyHostAdoptionTests|ManagedHostPolicyTests|ProcessEndProvenanceTests|HostOrdinaryEndTests|HostRecordUpgradeCoordinatorTests|OpenCodeServiceServerTests|OpenCodeServiceRegistryTests|HostShutdownLifecycleTests' --scratch-path "$ROOT/build-repair" --cache-path "$ROOT/swiftpm-cache" --manifest-cache local
```

The inherited skips are **three in total**, not three cooperative-pool skips
plus another fixture: two cooperative-pool tests
(`BudgetIsolationTests/childWaitDoesNotBlockCooperativeProgress`,
`HarnessLocatorTests/runningLookupDoesNotBlockCooperativeProgress`) and the one
isolated native OpenCode fixture
(`NativeOpenCodeRetentionTests/nativeResumeAndConfigSurviveHostLoss`). The
absent private legacy fixture `LegacyHostAdoptionTests/sentinelBlocksAnActualLegacyBinary`
is a fourth, separate skip. The full-run arithmetic is therefore 18 skips = 14
native-signing gates + 3 inherited + 1 legacy fixture, and the combined filter's
14 = 13 native gates + 1 legacy fixture. No gate was added or removed here and
none of the skipped tests was forced. The legacy sentinel stays **BLOCKED**: the
actual preserved legacy binary was not supplied, no fixture variable was set and
no actual legacy launch occurred. Focused coverage is not equivalent to
integrated acceptance.

### Authoritative default full run

Command, run from the task-owned checkout with the scratch and cache directories
outside the repository so the tree under test stays clean:

```
swift test --scratch-path "$ROOT/build-repair" --cache-path "$ROOT/swiftpm-cache" --manifest-cache local
```

Result: exit 1, **1711 tests in 175 suites**, 18 skipped, **5 issues across 4
failing test functions**, 1689 passing outcomes derived from the printed summary,
123.369s (`final-full-swift-test-cdc93889-rerun.log`). The 18 skips are the 14
native-signing exclusions, the 3 inherited skips above and the absent legacy
fixture; no other test was disabled. The earlier run of the same tree in the
invalid environment (`final-full-swift-test-cdc93889.log`) reported 128 issues
and is retained as invalid, not as a pass or a failure baseline.

The four failing functions were:

| Test | Observed in the full run | Focused result |
| --- | --- | --- |
| `SessionControlTests/onlyTheCurrentAttachmentOwnerMayChangeReadOnlyPresentation` (`OpenCodeTabsPresentationTests.swift:86`) | `await condition()` at 2.493s, over the 2s settle bound | 4/4 pass, 0.453s |
| `HostLegacyAdoptionTests/managedSelectionFallbackRefusalRetainsStaticReport` (`HostLegacyAdoptionTests.swift:271-272`) | `report == (await controller.lastReconciliation())` failed after the last reconciliation carried foreign keys/evidence consistent with a shared global being overwritten | 8/8 pass, 0.175s |
| `HostRetirementTests/originalGuardHeldFromUnregisterThroughRemoval` (`HostRetirementTests.swift:482`) | `originalLockHeld` error | 28/28 pass in the suite run |
| `HostRetirementTests/reconciliationRequiresAffirmativeServiceAndProof` (`HostRetirementTests.swift:1039`) | expected `.retired`, got `.deferred(…, .unavailable)` | same 28/28 pass |

Each of the four started exactly once in the authoritative log and none was
retried. This attempt did not modify `HostRetirementTests` at all: the opt-in
gates were added only to `HostRuntimeDeploymentTests.swift` and
`BackgroundHostUpdateTests.swift`. That absence of edits in the retirement
suite source does **not** prove the retirement failures are unrelated to this
task, and there is **no pristine default-full baseline for the same
environment**. The relationship therefore remains **unproven**; they are
reported as unresolved, not as pre-existing and not as caused. Their exact
causes for the
retirement pair remain unconfirmed; the adoption failure is consistent with a
shared global overwritten by a concurrent test, but that root cause was not
proven. No further full-suite run and no additional fix followed this
observation, and no `--no-parallel` diagnostic run or waiver was used. **Final
Task 7 qualification and Task 10 integrated acceptance are therefore BLOCKED by
the default full suite.**

### Release-suite repair

An earlier release run of the same tree failed 3 of 142 tests: the native project
membership check and two watchdog timing assertions. The membership failure was
real: the native Xcode targets omitted `HostServiceCommand.swift`,
`HostLifecycleController.swift`, `HostRuntimeDeployment.swift` and
`HostServiceProcessLauncher.swift`, fixed as 16 `project.pbxproj` insertions, with
the Python membership test RED before and GREEN after. The watchdog failures were
not flaky and not a product bug: on Apple's Python 3.9.6 the watchdog asserts
`time.monotonic() - started < 2` across a process boundary
(`scripts/release/tests/test_native_test_watchdog.py:81`), and a process-relative
`time.monotonic()` cannot be subtracted across processes. That workflow already
requires Python 3.11 or newer, so the supported existing 3.12.10 was used; no
interpreter was installed, and neither the assertion nor the source was changed.
The final run passes all 142. The earlier watchdog failure is retained as a real
failure under an unsupported interpreter, not as machine-timing noise and not as
a pass.

### Task 10 twelve findings: conclusion per row

Existing requirements, not new ones. The source coverage named in the approved
fix plan is unchanged; each row below is the current conclusion from that code
and the focused checks above, and every row's test passed in the authoritative
full run. Integrated acceptance still fails as a whole because of the unresolved
failures above.

| # | Production coverage | Test evidence | Conclusion |
| --- | --- | --- | --- |
| 1 Lock mistaken for unmapping | `HostRuntimeDeployment.swift:157-158` types the deletion proof and `:179` defaults it to `{ _, _ in false }`; `retire` accepts deletion only at `:349`/`:400` through that proof callback, and `deleteVerifiedBundle` (`:523`) is the private leaf | `HostRetirementTests/idleRuntimeLockIsNotMappingProof` (:254), `unknownMappingProductionPolicyAlwaysDefers` (:775) | Covered: an idle lock is not proof and unknown mapping always defers. No native mapping inventory exists, so this is fake-boundary evidence only. |
| 2 Old receipt unregisters unknown newer generation | `requireCurrentAuthority` (`:456`) rechecks runtime/phase, active exclusion, selected target, exact receipt and persisted executing generation after every await; `retirementEvidence` (`:422`) revalidates it before service effects | `unreachableNewGenerationBlocksUnregister` (:279), `generationChangesBeforeUnregisterDefers` (:314) | Covered: an unreachable newer generation blocks unregister and generation changes defer. |
| 3 Revoked/duplicate driver still destroys | `claimMaintenance` (`HostDirectoryStore+Maintenance.swift:389`) returns `.observer` to a duplicate or no-longer-authorized caller (`:397-401`); `admitMaintenance` (`:443`) rechecks review, attempt, terminal, exact executor and driver, then the authority revision (`:467-478`) before inserting. In process, `PersistentTerminalHost.endForMaintenance` joins the recorded flight for the same effect (`PersistentTerminalHost+Maintenance.swift:8-18`) and installs the permit with no preceding await (`:20-27`); `revokeMaintenance` (`:667`) writes `revokedBeforeAdmission` (`:693`) | `revocationWinsBeforeOwnerAdmission` (`HostMaintenanceDirectoryTests.swift:997`), `duplicateOwnerRequestsJoinOneInvocation` (`HostMaintenanceOwnerTests.swift:818`), `recoveryWhilePeerInfoAwaitsPreventsLateEnd` (`HostUpdateAllTests.swift:887`) | Covered: revocation wins before admission, duplicate owners join one invocation, late peer-info does not resurrect an end. |
| 4 Stale selection/default/target authority | `admitMaintenance` rechecks active authority, the exact maintenance gate and `directory.revision == stored.authorizedRevision` before validating review authority (`HostDirectoryStore+Maintenance.swift:467-475`); submission requires an active matching gate (`HostLifecycleController.swift:712-723`) and revalidates active build, target generation and publication (`:544-569`) | `selectionAwayAndBackInvalidatesAdmission` (`HostMaintenanceDirectoryTests.swift:9`, `HostUpdateAllTests.swift:1003`), `selectionChangeDoesNotRefreshCAS` (`HostUpdateAllTests.swift:957`) | Covered: away-and-back invalidates stored authority and a selection change does not refresh the CAS. |
| 5 Ended operation mistaken for cleanup success | `activateMaintenanceTarget` requires each effect to be `.admitted` **and** `pty == .ended` **and** `cleanup == .confirmed` before any target activation, else `cleanupIncomplete` (`HostDirectoryStore+Maintenance.swift:741-750`); `recordUpdateResult` re-derives allowed ended terminals from `aggregateEvidence` and rejects anything else (`:937-961`); `maintenanceEvidence` keeps PTY end and cleanup as independent facts (`PersistentTerminalHost+Maintenance.swift:200-226`) | `endedOperationIsNotMaintenanceCleanupSuccess` (`HostMaintenanceOwnerTests.swift:676`), `endedPTYWithCleanupFailurePreventsActivation` (`HostUpdateAllTests.swift:1180`) | Covered: ended state and cleanup success are separate positive facts and cleanup stays sticky. |
| 6 Target usability checked after end | `HostLifecycleController.swift:478` preflights required owners/target/capabilities, called from `updateAll` (`:256`, `:273`) before any end and rechecked at activation | `targetApprovalFailurePrecedesAnyEnd` (`HostUpdateAllTests.swift:1042`), `mixedCapabilitiesFailBeforeFirstEnd` (:1071) | Covered: preflight failure or mixed capabilities produce zero ends. |
| 7 Adopted history without operations rejected | `reviewMaintenance` (`Maintenance.swift:273`) admits authenticated historical terminals (`:370`); unknown operations cannot be promoted to history | `adoptedHistoryWithoutOperationRemainsReviewable` (`HostMaintenanceDirectoryTests.swift:57`), `unknownOperationCannotBecomeHistorical` (`HostUpdateAllTests.swift:1210`) | Covered: authentic history stays reviewable and uncertainty is never laundered into cleanup. |
| 8 Adoption target used as current selection | `preparedTarget` (`HostLifecycleController.swift:882-896`) prepares the **current bundled** target from verified publication evidence and ignores adoption provenance; `hostSelection` (`:96-121`) resolves `.managed` from the durable snapshot's active runtime, not from the adoption argument; `BackgroundHostService.ensureRunning(using:)` (`:37-52`) uses that selection to start | `HostLegacyAdoptionTests/adoptionAThenBundledBUsesCurrentSelection` (:342) | Covered: after adopting A and installing B the controller selects B while A's provenance is retained. |
| 9 Inspection bypasses deletion authorization | `inspectForRetirement` (`HostRuntimeDeployment.swift:294`) is read-only; deletion exists only inside `retire` (`:303`) below the proof callback | `HostRuntimeDeploymentTests/inspectionCannotAuthorizeRemoval` (:1559), `replacementPublicationCannotBeRemoved` (:1622) | Covered: no callable inspect-to-remove path, and a replaced publication yields zero removals. |
| 10 Reconnect overstates retirement | `reconcileRetirement` (`HostRuntimeDeployment.swift:372`) requires a verified `notRegistered` status plus a valid proof and never unregisters or deletes | `retirementReceiptAloneIsNotFullCleanup` (`HostRetirementTests.swift:449`), `reconnectReceiptWithoutServiceCleanupStaysDeferred` (`HostUpdateAllTests.swift:1263`) | Covered: a receipt alone is not cleanup and an unregistered-but-unproven reconnect stays deferred. |
| 11 No production reconciliation call | `ensureRunning(using:)` → `reconcileConnection` (`BackgroundHostService.swift:56`) → `reconcileOnConnection` (`HostLifecycleController.swift:165`) → `recoverMaintenance` (`:311`) → guarded `retirementPass` (`:335`) before any selection/start | `productionConnectionInvokesRecoveryThenGuardedRetirement` (`HostLifecycleConnectionTests.swift:1024`), `savedReceiptConnectionResumesUnregisterWithoutOwnerStart` (:1096), `failedRevocationBlocksRetirementContinuation` (:1176) | Covered on the production sequence with injected boundaries: recovery and guarded retirement run before selection/start, a saved receipt resumes unregister without an owner restart, and revocation failure blocks continuation. |
| 12 Storage read failure becomes empty list | `retireEligibleRuntimes` (`HostLifecycleController.swift:152`) stores a typed report; `recoveryIssue` (`:408-416`) maps non-typed storage failures to `.storageUnavailable` instead of success | `HostRetirementTests/snapshotFailureIsNotEmptySuccess` (:1121) | Covered: a dropped `runtimes` table yields an empty result list plus `.storageUnavailable`, not empty success. |

Overall Task 10 conclusion: all twelve rows have current source coverage and
passing focused evidence, but **integrated Task 10 acceptance remains BLOCKED**
by the default full-suite failures, with the retirement group materially
affected. The row-level results above are not a substitute for integrated
acceptance.

### Evidence limits and remaining gates

- `bash scripts/app/test-build-app.sh` was **not run**: packaging invokes signing
  and the user's explicit approval for it is still pending. It is not silently
  waived.
- No native GUI, app assembly, provider, real signing/Security, real
  `SMAppService`, mapping inventory, physical-crash or actual-legacy acceptance
  was performed. The personal Host was untouched; no `sfltool`, `launchctl`,
  BTM, install, publish, PR, merge into `main` or global-configuration action
  and no signal to a non-task process occurred. The only push to the Git remote
  was the explicitly authorized branch backup to `17d72fa`; subsequent work was
  written only to the local branch and the isolated remote test directory, with
  no later push.
- The remote machine's reboot and OS update were not performed by this work;
  earlier environment observations are kept separate from the final ones.
- Logs referenced above, relative to the task root's `logs/` directory:
  `red-snapshot-slow-interpreter.log`, `green-snapshot-slow-interpreter.log`,
  `red-trueexit.log`, `baseline-exact-filter.log`,
  `final-exitcheck-snapshot-probe.log`, `final-exact-filter-trueexit.log`,
  `final-combined-task7-trueexit.log`, `gated-native-skips-trueexit.log`,
  `py-release-full2.log`, `final-full-swift-test-cdc93889.log` (invalid
  environment), `final-full-swift-test-cdc93889-rerun.log` (authoritative),
  `final-focused-session-control.log`, `final-focused-host-retirement.log`,
  `final-focused-host-legacy-adoption.log`, `final-swift-build-cdc93889.log`,
  `final-swift-build-muxhavenmac-cdc93889.log`, `final-node-bridge-cdc93889.log`,
  `final-py-release-cdc93889.log`, `final-source-provenance-cdc93889.log`,
  `final-host-build-manifest-cdc93889.log`.
- Local commits for the narrow fixes, each path-limited and reviewed once:
  `b261faf` (`test(host): decouple fixture version probes from Python startup`),
  `9d76266` (`test(mac): make native signing checks opt-in`) and `8881d7c`
  (`fix(release): include host upgrade sources in native targets`). Their tree is
  the tested `cdc93889…`; this report append is documentation only. Those three
  commits and this append were never pushed and nothing was amended or merged
  into `main`; the earlier authorized branch backup stopped at `17d72fa`.

**Status: Task 7 final qualification and Task 10 integrated acceptance are
BLOCKED by the default full suite. Task 11 and the whole-branch review have not
started; Task 12 is excluded.**

## Test-only four-failure repair and one-pass validation, 2026-11-05

This append records a narrow follow-up to the Task 10 conclusion above. It closes only the four
automated failures in the default full suite; earlier red logs and blocked claims remain historical.

### Scope

- Four test functions across three suites failed: `SessionControlTests/onlyTheCurrentAttachmentOwnerMayChangeReadOnlyPresentation`,
  `HostLegacyAdoptionTests/managedSelectionFallbackRefusalRetainsStaticReport` (now
  `...RetainsControllerReport`), and HostRetirementTests' `originalGuardHeldFromUnregisterThroughRemoval`
  and `reconciliationRequiresAffirmativeServiceAndProof`.
- Edits were confined to three test files. The SessionControl failure was repaired through the shared
  `OpenCodeTabsPresentationTests.settle` helper in `OpenCodeTabsPresentationTests.swift`;
  `SessionControlTests.swift` did not change.
- No production behavior, source file, package manifest, script or project file changed; the repair is test-only and adds no product contract.
- The helper deadline changed from 2 to 30 seconds, matching the same 30-second progress cap used for
  the earlier #67 HostTestDeadline repair. Its condition and `Task.yield` success path are unchanged.
  A healthy run settles immediately; the larger bound applies only during parallel start-up release.

### Controller-owned report

- `managedSelectionFallbackRefusalRetainsStaticReport` became
  `managedSelectionFallbackRefusalRetainsControllerReport`. It reads
  `await controller.lastReconciliation()` and keeps the same empty `issues`, nil `update`, empty
  `retirements` and zero effect assertions.
- The old test read the process-wide static mirror and compared it with the controller: a cross-suite
  stability assumption plus self-equivalence. Parallel suites can call `ensureRunning(using:)` and
  overwrite that static despite per-suite `.serialized`; the report belongs to the controller that
  performed the refusal.
- The static `BackgroundHostService.lastLifecycleReconciliation` mirror stayed unchanged to keep the repair minimal and test-only; production has no reader, so no UI-reader reason is invented.

### Lock contention proof

- `independentOriginalLockDescriptionDefersReconcileUntilReleased` uses the real
  `HostServiceOwnership.acquireExistingForRetirement` to create an independent open file description
  of the exact original `l` lock, and the real read-only `HostRuntimeDeployment.reconcileRetirement`.
  The proof comes first: only after the second acquire refuses with the exact `.originalLockHeld` does the test assert deferral.
- A phase-1 diagnostic run, intentionally exit 1, observed exactly
  `HostServiceOwnershipError.originalLockHeld` and `.deferred(sourceKey, .unavailable)`; the positive
  phase-1 run then exited 0 with one test. Earlier compile-only diagnostic errors and focused-call
  label corrections were pre-final syntax false starts, not passing proof.
- While held, the test asserts zero unregister, removal, service-action and mapping-proof counts and a
  preserved bundle. After release it observes `.free`, then one reconcile returns `.retired(sourceKey)`
  with the same zero unregister/removal effects and preserved bundle.
- This proves contention is sufficient for a design-safe read-only deferral, not that a forked PTY
  descriptor caused the historical manifestation; that causal uncertainty remains explicit.
  Production lock behavior and limits were not changed to fit the test.

### Bounded test wait

- `acquireReleasedOriginalLock` waits at most 30 seconds with 10 ms polls, only after observed
  `.originalLockHeld`; it retries only that error, while a missing or unsafe identity throws
  immediately. The no-contention path is immediate.
- `observeReleasedOriginalLock` waits only while `.held`; other states return immediately and fail the
  exact `.free` assertion. Positive clear reconciliation runs exactly once after an actual free observation, with no generic `.unavailable` retry.
- Negative `enabled.cleanupIncomplete` and absent-bundle unavailable checks are unchanged. The new
  proof's initial holder uses the narrow acquire, and all while-held assertions are immediate and exact.
- The original guard assertions are unchanged: receipt < guard < unregister < proof < remove < release,
  plus unchanged original-lock-held events, removal count and target state; it still requires the
  specific error and a retired result with no effects.

### Review and validation

- Independent round 1 found two P2 issues, both about the test wait: a generic unavailable retry and
  acquisition of the initial independent holder. The implementer removed the generic retry and used
  the narrow lock wait. Bounded second verification by the same reviewer found both resolved and no material issue; no requirement was added and no specification changed.
- Focused run: 51 tests, 5 suites, 0 skipped, exit 0 (`review1-focused-137c2286`). Phase-1 logs:
  `phase1-red-independent-original-lock-6718f2e0.log` (exit 1, intentional diagnostic) and
  `phase1-green-independent-original-lock-ef2a5046.log` (1 test, exit 0).
- Final source commit `c37fbdbead508fdd811737fc940ce96853021cf3` has tree exactly
  `137c22861972c7d0eb3fb05c96d08aefab405d63`, matching the remote ephemeral checkout's clean source
  tree and the local commit tree. `src/.build` was a verified symlink to the task build scratch, and the helper existed before the full run; no invalid-environment rerun was needed.
- Quiet Mac preflight (`mac-m5`): macOS 26.7.2 build 25G332 arm64, 18 cores, Swift 6.2.4
  (swiftlang 6.2.4.1.4), Xcode 26.3 build 17C529, swap 0, load 2.82-3.71, no competing
  Swift/Xcode/clang/Go/test processes observed. `MUXHAVEN_NATIVE_SIGNING_TESTS` and
  `MUXHAVEN_LEGACY_HOST_FIXTURE` were unset for all runs. Full-run window: 2026-11-05T12:20:07Z
  through 12:24:14Z.

### Final commands and counts

All three ordinary final commands were serial, each invoked once, with no `--no-parallel`, `--filter`
or `--skip`:

1. `xcrun swift test --scratch-path "$ROOT/build-repair" --cache-path "$ROOT/swiftpm-cache" --manifest-cache local` exited 0: 1712 declared tests, 175 suites,
   18 skipped, 1694 non-skipped executed and passed, 0 failures, 121.651 s.
2. `xcrun swift build --scratch-path "$ROOT/build-repair" --cache-path "$ROOT/swiftpm-cache" --manifest-cache local` exited 0 in 2.38 s.
3. `xcrun swift build --product MuxHavenMac --scratch-path "$ROOT/build-repair" --cache-path "$ROOT/swiftpm-cache" --manifest-cache local` exited 0 in 1.42 s.

`ROOT` is the isolated task temporary directory; sources were under `ROOT/src`, and build/cache
output under `ROOT/build-repair` and `ROOT/swiftpm-cache`. No machine-specific absolute path is
recorded.

- The 18 skips were 14 native opt-in, 3 inherited (2 cooperative-pool `childWait...`/`runningLookup...`
  and 1 isolated native OpenCode fixture), and 1 absent legacy fixture. Gated bodies never ran; no new
  skip was added.
- All four original test functions and the new proof passed in the same default full run. Observed
  durations: original guard 0.282 s, reconcile 0.267 s, new proof 0.207 s, controller 1.659 s,
  SessionControl 4.214 s. The 4.214 s is observed state, not proof that duration alone caused the
  earlier failure.
- The nested one-test summary from the test-owned budget child is not a second parent full invocation
  or a 1713-test count; the full count is 1712, recorded once.
- Logs relative to `ROOT/logs`: `four-failures-full-test-137c2286.log`,
  `four-failures-build-137c2286.log`, `four-failures-build-mac-137c2286.log`. All three report exit 0.
  The test log has 18 skip markers (16 `skipped:` plus 2 `skipped.`) and no failure marker; colon-only counting undercounts. Original raw old full red logs were retained and not rewritten.

### What this closes

- This closes only the four automated default-full-suite test failures; it is not automatic acceptance
  of broader Task 10, native, legacy, provider, GUI, physical, packaging or integrated behavior. No unrelated failure is claimed fixed and no pre-existing failure is waived.
- No bridge or release checks ran in this narrow test-only follow-up; the user requested the three
  Swift commands. `bash scripts/app/test-build-app.sh` was not run and still requires explicit approval.
- No push, amend, Task 11 or whole-branch review occurred. No personal Host, real service,
  Security/signing, global configuration, installation or PR action occurred, and no signal was sent
  to a non-task process.
- No further fix or rerun followed the three green commands. This append is documentation only.

## Backup and single-pass packaging verification, 2026-11-05

This append records the authorized branch backup and the one packaging check performed after the
test-only validation above. It adds no requirement, repair or broader acceptance claim.

### Branch backup

- From the worktree, `git push origin feat/host-upgrades-tasks-2-11` exited 0 and updated only
  `refs/heads/feat/host-upgrades-tasks-2-11` from `17d72fa` to `c517527`. That range contains the
  nine local commits ending at `c517527e48526823209c68301e55c8ad018f0972`.
- `git ls-remote`, local `HEAD` and the upstream branch all reported
  `c517527e48526823209c68301e55c8ad018f0972`. No force push, PR, `main` update, installation or
  other ref update occurred. The four untracked diagnostic documents were not included.
- This push was authorized; after this append there will be one new local documentation commit that
  is not pushed. No second push was approved or performed.

### Source and environment

- After the push, a fresh isolated checkout was made on SSH host `mac-m5` from a Git bundle of the
  task-owned feature branch, not from the old debug source. Its `HEAD` was `c517527` and its tree
  `cecd2a03f02cdd6e820dcb9b37a34155e24c3cab`; `git status` was clean before and after the run.
- The pinned task-owned SwiftTerm checkouts and repositories under the real ignored `.build` were
  reused; no old compiled products were reused. The script rebuilt all three release products from
  source.
- Remote environment: macOS 26.7.2 build 25G332, arm64, Swift 6.2.4, Xcode 26.3, 18 cores, load
  3.73 and swap 0, with no competing build or test process observed.
- Personal Hosts were left untouched with all built-in running-bundle guards active. There was no
  app quit, `--stop-if-idle`, guard bypass or real service registration. The script used its
  disposable `HOME` and written `PATH` isolation, with no install flag or global change.
- Ad-hoc signing was explicitly approved for this packaging pass and did run. The 14 native opt-in
  Swift tests were not enabled or rerun (`MUXHAVEN_NATIVE_SIGNING_TESTS=1` was not set), and no
  actual legacy fixture was present.

### Single command and result

- The only top-level test command was `bash scripts/app/test-build-app.sh`, invoked once from the
  checkout. It ran from 2026-11-05T12:53:28Z through 12:54:56Z (88 s) and exited 0. An SSH shell
  preflight aborted before launching the script or creating its log; it did not invoke the script,
  and the command was not retried.
- Internal fixture-builder refusal invocations belong to the script, not to independent retries.
  No script repair, default Swift or release or bridge extra check, or product-code change ran.
- Observed phases were Python running-app guard tests (2 tests, 4.832 s, OK), release builds of
  `MuxHavenMac` (72.47 s), hook (1.91 s) and host (2.11 s), runtime assembly, manifests, private
  permissions, namespace identity, ad-hoc codesign and verification, relocation and resources,
  the real Strings resolver Foundation-only probes in English and zh-Hans, icon and metadata, and
  hook-isolation, short-`PATH` and safe-refusal fixtures.
- The exact final sentinel was
  `PASS: standard release layout, immutable nested Host runtime, relocated signatures/resources, owner Strings in both languages, icon, metadata, hook isolation, short PATH and safe refusals`.
  Per-language PASS lines were observed for the English Home new shell and for zh-Hans
  `首页新建 Shell`. This resource probe does not establish a real GUI application launch.

### Provenance and retained limits

- The generated desktop `Contents/Resources/runtime-build.json` contained
  `{"commit":"c517527e48526823209c68301e55c8ad018f0972","dirty":false,"schema":1}`.
- The artifact was retained at `ROOT/packaging-src-c517527/build/MuxHaven.app` and was not
  installed; the source `HEAD`, tree and clean status were unchanged afterward. The log is
  `ROOT/logs/packaging-c517527.log`. Nonblocking compiler warnings about deprecated
  `posix_spawn_file_actions_addchdir_np` and an unused accept result were observed; no errors and
  no fixes were attempted.
- `ROOT` denotes the isolated task temporary directory. This fulfills only the previously pending
  packaging command. It is not Developer ID signing, notarization, release or distribution, GUI or
  provider acceptance, real service or Host or mapping acceptance, or actual legacy acceptance,
  and it does not mean the 14 gated native tests ran.
- No Task 11, whole-branch review or Task 12 work started, and no install, publication, PR, global
  harness change or non-task signal occurred. No personal session was stopped. The next action is
  to wait for the user's Task 11 decision.

**Status: the packaging command passed once for commit `c517527`; Task 11 and whole-branch review
remain unstarted and await the user's decision. Task 7 final qualification and Task 10 integrated
acceptance were not broadened by this packaging evidence.**

## Task 11 test-first restart and remote validation block, 2026-11-06

### Scope and first-attempt rejection

- The first Task 11 agent drafted tests and implementation together and admitted no genuine
  pre-implementation RED, only post-hoc behavior reversions; the attempt was rejected as
  noncompliant. Its own 22 uncommitted paths were discarded (18 restored, four new files deleted),
  not retained as an implementation reference.
- Baseline `HEAD` is `a668f8cc97abe7d3e40f0a1f4f7e376d8c97bd1f` and the index tree is
  `2a9a114cf05ccd8bc007450fb76cbdffa5cd91a0`; the four user documents were unchanged. Old
  non-qualifying focused green (86) and diagnostic red (5/8) logs are not acceptance evidence and
  must not green new code.

### Corrective phase A seed RED

- Before new product logic, the only new test file was a 69-line
  `Tests/MuxHavenMacTests/HostUpgradePresentationTests.swift` with the initial
  `desktopOnlyReleaseShowsNoHostUpdate` case. It uses the baseline `AppModel` capture identity and
  runtime info with the same host key but a different desktop version, build and source. It
  asserts `model.hostBuildDiffersFromApp` is false while the actual value is true.
- The RED tree was staged as `2a9a114cf05ccd8bc007450fb76cbdffa5cd91a0` with no production diff.
  The run from `ROOT/task11-red-src` used:

  `xcrun swift test --scratch-path "$ROOT/build-repair/task11-red-a668" --cache-path "$ROOT/swiftpm-cache" --filter 'HostUpgradePresentationTests|RetainedWorkbenchTests|RecoveryFormModelTests|SessionOrderTests|SessionControlTests|BackgroundHostUpdateTests'`

- Build completed in 41.95 s; 33 tests were declared across six suites, with one expected failure
  and one issue, and the command exited 1. One native gate was skipped, not failed. The failure was
  `HostUpgradePresentationTests.swift:48` reporting `true == false`. Log:
  `ROOT/logs/task11-real-red-20261106-022149.log`. An earlier run using unsupported CLI options
  (`ROOT/logs/...022132`) ran no tests and is not a valid RED.

### Phase B expansion without a new RED

- After the true seed RED, a fresh phase B agent drafted tests and new production files but
  obtained no GREEN run and no behavioral RED for the new behavior. The expanded test file and
  bundled-identity case were written before their corresponding production files per the agent,
  but not executed before implementation; adapter changes after production expectation
  adaptations were also not RED.
- The draft removes a dead static mirror and adds controller-owned UI reports, a facade, review and
  localization source, and a namespace guard. These files are draft, uncompiled and unreviewed;
  they are not completed claims.

### Remote compile attempts A and B

- Two focused remote compile attempts ended before any `MuxHavenMacTests` ran. Both reported the
  normalized invocation
  `env -u MUXHAVEN_NATIVE_SIGNING_TESTS -u MUXHAVEN_LEGACY_HOST_FIXTURE swift test --manifest-cache local --filter '<same six-suite filter>'`
  with no explicit `--scratch-path`; `.build` pointed at
  `ROOT/build-repair/task11-red-a668`.
- Attempt A used `ROOT/task11-impl-src`, an rsync snapshot excluding `.git` with no exact tree
  hash captured. It exited 1 at pinned SwiftTerm `37cc` `MacTerminalView.swift` and
  `FrameDriver.swift` with `error: type 'OperationQueue?' has no member 'main'` and a `fatalError`.
  Log: `ROOT/logs/task11-tdd-red-20261106-0300.log`; the agent did not later list that file again.
- Attempt B used `ROOT/task11-red-src` with the same unknown byte identity. Its local tool timed out
  at 900000 ms and the local command exit was not captured. A later log,
  `ROOT/logs/task11-tdd-focused-20261106-0318.log` (44983 bytes, mtime 03:35), showed the same
  compiler errors and no test summary.
- Both attempts are non-qualifying: there was no GREEN and no behavioral Task 11 RED. A stale or
  invalid module cache is only suspected, not proven. No dependency source repair was applied or
  authorized, and there was no code review.

### SSH loss, local checks and current limits

- SSH became unreachable with timeouts and network-unreachable errors. Reconnect attempts did not
  execute additional tests and were stopped. The last successful process inspection after B found
  no Swift build or test process; current remote process state is unknown.
- One independent read-only probe,
  `ssh -T -o BatchMode=yes -o ConnectTimeout=10 -o ConnectionAttempts=1 mac-m5 'printf SSH_READY;uptime;sysctl vm.swapusage'`,
  produced no output and the tool timed out at 20 s. It was not a test execution and does not show
  that the remote host shut down. No further network attempts were made.
- Last verified remote environment in phase A: Swift 6.2.4, Xcode 26.3, arm64, 18 cores, swap 0,
  no external Swift jobs; it cannot be reconfirmed. `ROOT` is a normalized isolated task directory;
  no machine-specific absolute path was recorded.
- Local non-Swift worker checks were `git diff --check` exit 0; `plutil -lint` OK on both
  `Localizable.strings` (no explicit exit captured) and `project.pbxproj` (exit 0); and `$PYTHON`
  3.12.10 (last known) `-m unittest discover -s scripts/release/tests -v`, whose observed output
  reported 142 tests OK twice (28.280 s, 27.703 s). The output was piped through `tail`, had no
  separately captured exit and left no log, so it is not a qualified final gate. The literal key
  check reported 421 missing keys and zero duplicates, static only. None was rerun.
- The default `swift test`, `swift build` and `swift build --product MuxHavenMac` were not run for
  this Task 11 work. There is no feature GREEN, full acceptance, review, feature commit or push.
  Step 6 manual validation was not run. Human acceptance proposal is pending because Task 11 has
  no qualified build or commit yet; the old `c517527` packaging artifact is not Task 11 GUI
  evidence.
- No new design, specification or plan was created for Task 11. All Task 11 source remains
  uncommitted in the working tree and awaits SSH restoration, proper tests and review; it is not
  advertised as complete. No personal Host, service registration or unregistration, install,
  release, PR, `main` update, global harness change or non-task signal occurred.

**Status: Task 11 remains unqualified and uncommitted; only the seed RED is verified, phase B has no new RED or GREEN, both remote compiles are non-qualifying, and acceptance, review, commit and human proposal remain outstanding.**

## Task 11 scope decision and final independent verification stop, 2026-11-07

### Bounded reporting scope

- This append is documentation only. It changes no production, test, project, package,
  specification, plan or localization file; it starts no fix or review round 3, test, build, SSH,
  network, runtime, GUI or packaging action; and it stages, commits or pushes nothing. The four
  untracked 2026-11-05 diagnostic documents and the staged code are unchanged.
- The report records the user's scope decision and the final independent review stop. It reports
  evidence and adds no requirement or implementation plan to the approved design or plan.

### User scope decision

- Design §6 offers an explicit target correction or a separately selected new TUI. For this task
  the user chose the latter: an explicit `.freshHarness(.opencode, …)` or login-shell
  alternative. No target correction is in this round; changing post-termination or recreation
  authorization is left to an independent follow-up after this branch is merged and a separate
  small design is made then.
- The planner proposal for a new correction case or `recordTransferRevision` v2 was rejected, and
  no file was changed by that proposal. Per the user, `recordTransferRevision` does not exist on
  `main`; v1 exists only on this unmerged, unreleased branch, so there is no published v1
  source-Host compatibility problem. A future correction before the first release would be defined
  into v1 per the user, not a new v2. Existing typed source guards remain unchanged.
- This is the accepted scope resolution of review 1 finding 4. It is not an unresolved defect and
  needs no specification change.

### Review history and remaining material findings

- Review 1 used candidate `24b50d44` and reported five findings. The implementer fixed findings
  1/2/3/5 in `eedb0717ea846c212e4e01fd99a6dccfc46c4817` with the previously reported focused
  tests. A fresh reviewer (`ses_e4f02356dffefS5POLtprPeXpJ`) then reviewed the exact `eedb` tree
  in review 2. The root read the connected source and confirmed five material issues remain; no
  further fix round is allowed without a new user direction.
- P1: a pending retained operation cannot be resumed or reconciled.
  `Apps/MuxHavenMac/AppModel+HostUpgrades.swift:73-79` permits retry only for a failed phase;
  `:246-284` restores the review presentation; `:411-437` guards retry. In
  `Apps/MuxHavenMac/Views/HostUpgradeReview.swift:86-98` confirmation is disabled whenever
  progress exists. A GUI lost in `.sourceEnded`, `.importingTarget` or `.startingTarget` is stuck
  with no query or resume action. No automated test was executed for this finding and no fix was
  made.
- P2: a cold managed connection bypasses bounded reconciliation.
  `Apps/MuxHavenMac/BackgroundHostService.swift:237-245` supplies only `ensureManaged` as
  `ensureService`; `:430-443` does not run a lifecycle pass in the managed switch, and
  `Packages/MuxHavenHost/Sources/MuxHavenHost/Service/RemoteTerminalHost.swift:67-92` sets
  `reconcilesAfterHello` false on that path. An interrupted maintenance gate could remain blocked
  or a required retirement could fail to run. The owner/global distinction must be preserved when
  this is later addressed; no fix plan is recorded here.
- P2: a fresh session selects the wrong harness on legacy recovery.
  `Apps/MuxHavenMac/Views/RecoveryForm.swift:85-94` sends `newConversation: true` for unsupported
  Claude or Codex recovery; `Apps/MuxHavenMac/BackgroundHostService.swift:438-441` and `:532-537`
  route legacy records, while
  `Packages/MuxHavenHost/Sources/MuxHavenHost/Persistence/PersistentTerminalHost+Recovery.swift:49-72`
  forces OpenCode when that flag is set. The user's new-TUI alternative decision does not approve
  this ordinary `RecoveryForm` bug.
- P2: recovery bypasses the failed-candidate new-work gate.
  `Apps/MuxHavenMac/BackgroundHostService.swift:433-436` sets the facade new-work block, but the
  record-backed path
  `Packages/MuxHavenHost/Sources/MuxHavenHost/Service/MultiplexedTerminalHost.swift:353-364`
  calls `prepareRecovery` directly; `newWorkPeer` at `:780-789` checks the block. A retained A can
  therefore be recovered or freshly spawned before the explicit chosen A is used. The existing
  operation query and healthy controls are not the issue.
- P2: a reconciled partial update loses its result presentation after a GUI restart.
  `Apps/MuxHavenMac/AppModel.swift:162-166` and
  `Apps/MuxHavenMac/AppModel+HostUpgrades.swift:156-159` store only the controller report; the
  Settings section `Apps/MuxHavenMac/Views/HostRuntimeSettings.swift:120-167` renders
  `model.hostUpdateResult` and not `report.update`. Actual ends, unresolved effects and target
  activation stay hidden unless the previous in-memory confirmation remains. This is a code
  finding, not a new requirement.

### Final verification state, 2026-11-07

- This staged candidate has no full suite, final Swift build command, packaging, native UI,
  provider or service operation, commit or push. `swift test`, `swift build` and
  `swift build --product MuxHavenMac` were not run and are not qualified final gates pending a
  clear review. Native opt-ins are unset and `--no-parallel` was not used. The earlier focused
  logs are historic: the implementer reported 37 tests in 6 suites, 461 in 20 suites and 9 in 3
  suites green on 2026-11-06, but the root did not refresh those logs and they are not new gate
  evidence.
- The environment preflight was read-only and administrative only. The actual root command was
  `ssh -T -o BatchMode=yes -o ConnectTimeout=10 -o ConnectionAttempts=1 mac-m5` with read-only
  `date`, `uname`, `sw_vers`, `swift --version`, `xcodebuild -version`, `uptime`, `sysctl`, `ps`
  and a `git -C "$OLD_SRC"` query. It found 18 cores, arm64, macOS 26.7.2 build 25G332, now Swift
  6.4.2 and Xcode 27.2 build 27B52 versus the prior 6.2.4 and 26.3; load 0.99/2.07/2.28, swap
  3.39 GiB and no active Swift, Xcode, clang, Go or test process. Memory pressure reported 69%
  free and disk 355 GiB free; this preflight does not substitute for a final gate.
- `git -C "$OLD_SRC" rev-parse HEAD "HEAD^{tree}"` failed with a permission-denied message and
  exit 128 before any test. A read-only tester preflight reported local `ssh -G` exit 0 and remote
  `ssh -T` exit 0. No `chmod`, `chown`, `sudo`, bypass or old-log read occurred. The ownership
  failure does not prove when or by whom ownership changed; it only distinguishes the current
  agent from the old source owner. A current-agent-owned `$TMPDIR` could support a new isolated
  copy in future, but no directory was created and none ran because the material review blocks
  new execution. Only Xcode 27.2 is installed, with CLT 6.3.3 also available. No whole-machine
  exhaustive tool search is claimed.
- The local date is 2026-11-07 with UTC still 2026-11-06, consistent with UTC+11 and not clock
  drift. Machine-specific home and temporary paths are normalized as `$OLD_SRC`, `$ROOT` and
  `$TMPDIR`; none is recorded here. No toolchain, dependency or global configuration changed.

### Stop state

- Task 11 is unaccepted. The local uncommitted source and old `HEAD` are preserved: there is no
  feature commit, ordinary push, PR, `main` update, Task 12 work or whole-branch review. No manual
  step 6, registration, install, personal Host, app action or global harness change occurred.
- Human acceptance proposal delivery is pending resolution and a qualified build. The old
  `c517527` packaged artifact is not Task 11 evidence. The next action is to ask the user; no
  further test or fix should run. The original four untracked documents and staged code remain
  unchanged.

## Task 11 bounded five-fix continuation, 2026-11-07

This is a documentation-only interim record. It preserves all earlier history and stop states,
changes only this report (which remains unstaged), and leaves the four untracked 2026-11-05
documents and every production, test, resource, package and project file untouched. It stages,
commits or pushes nothing and starts no test, build, SSH, runtime, service, GUI or manual action.
The evidence below is actual but is not accepted or final.

The latest user direction authorizes this bounded five-fix pass; it does not authorize an
automatic third whole-Task-11 review. A fresh scoped reviewer
(`ses_e4e868293ffepeBr5KdhdGuovC`) is currently examining only the diff
`eedb0717ea846c212e4e01fd99a6dccfc46c4817` -> `acf5c421faa10ffebd1accf7d8d35f6f1e1dcf08` and its
direct callers. No result exists yet, so this report does not claim review clearance. No further
fix round is promised. Per the user, only P1/P2 defects introduced by these five fixes can block
this pass; findings outside that boundary are recorded for follow-up. Target correction or
`recordTransferRevision` v2 remains unauthorized; the previously selected fresh OpenCode or
login-shell alternative is unchanged, and revision 1 remains unreleased on this branch.

The five settled semantic fixes are: explicit Continue/Check is query-first with one user execute,
no auto-run/reopen, and no duplicate spawn for an uncertain target; a cold per-runtime ensure
reconciles the owner before service start while preserving global-versus-owner; a new conversation
uses a fresh OpenCode target when supplied and otherwise a fresh record under the original harness,
while the GUI legacy-unrouted path rejects fresh Claude/Codex before spawn; new-record recovery
checks `newWorkBlock` before `prepare` but the stored-review query continues; and Settings
presentation uses `explicit result ?? reconciled.update` so an explicit result is preserved.
Against EEDB, the fix set is 14 files, 611 insertions and 21 deletions, including matching English
and zh-Hans copy strings.

### Root log verification and focused results

The root independently inspected the actual logs over SSH; it did not rerun the tests. Remote
paths are normalized as `$ROOT` (a fresh root owned by the current remote agent, UID 502, with its
own `$TMPDIR`); no machine-specific home or temporary path is recorded.

Phase A used its own source copy and new scratch and cache directories on macOS 26.7.2 build
25G332, 18 cores, Swift 6.4.2 and Xcode 27.2 build 27B52, with no new toolchain or dependency-pin
change. Its RED tree `8baef033ee93b052a900a551695060f22bb630af1`, filtered to
`pendingRetainedUpgradeResumesOnlyOnExplicitContinue`, recorded 4 issues and exit 1 after a
32.65 s build. Pinned SwiftTerm `37cc25eeb8f3a06a86b2f13179d3c570d61cf478` compiled cleanly in the
fresh build with no `OperationQueue.main` error. Parallelism stayed default (`--no-parallel` was
not used) and the native and legacy opt-in variables were unset.

All focused commands used this actual shared prefix:

```
env -u MUXHAVEN_NATIVE_SIGNING_TESTS -u MUXHAVEN_LEGACY_HOST_FIXTURE xcrun swift test --scratch-path "$ROOT/scratch" --cache-path "$ROOT/cache" --manifest-cache local --filter '<filter>'
```

Only the P1 and P2 full filters below are known; for the others the named cases and regression
groups and logs are recorded, without inventing a missing exact filter or reconstructed regex.

- P1 full filter: `pendingRetainedUpgradeResumesOnlyOnExplicitContinue|pendingImportingTargetResumesOnExplicitContinue|unknownStartingTargetStaysFailedWithoutSecondSpawn`.
  RED tree `950109c9cc779d765f2acdf8caa0713b581dc034`, `logs/p1-red.log`: 3 tests, 14 issues,
  exit 1. GREEN tree `a9fe1f531c67d456477c5af3d3e3939fc41ae8dd`, `logs/p1-green.log`: 3 passed,
  0 issues.
- P2 full filter: `managedRemoteEnsureReconcilesOwnerBeforeServiceStart|managedRemoteEnsureRefusesGlobalBlockBeforeServiceStart`.
  RED tree `ffc013454aba23f896a078c0d7692ebb6b2ca0b4`, `logs/p2-red.log`: 2 tests, 6 issues,
  exit 1. GREEN tree `70690dffc001cbd3ed8222b5df7ccf41c679131c`, `logs/p2-green.log`: 2 passed,
  0 issues. The stale `p2-green-run.log` exited 1 at the first cleanup assertion and is not a
  qualified GREEN; the corrected actual `p2-green.log` and the current combined run confirm
  2 passed.
- P3/P4/P5 shared RED tree `a9fe1f531c67d456477c5af3d3e3939fc41ae8dd`,
  `logs/p2p5-red.log`: the log contains two target summaries, 3 tests across 2 suites with 8
  issues failed and 4 tests across 3 suites with 10 issues failed, exit 1. It observed P3's wrong
  harness and legacy fallback, including an actual Persistent launch failing with OpenCode not
  found; P4's blocked prepared state spawning; and P5's persisted result remaining invisible.
  Separate test setup compile or fixture errors are not qualifying RED, and no post-hoc reversion
  is counted as RED.

One `swift test` invocation produced `logs/combined-green.log`. The root read actual "Build
complete 0.39 s", 28 tests in 3 suites passed in 0.841 s, plus 10 tests in 3 suites passed in
1.217 s, exit 0; the worker record is `combined-green-run.log`. Its scope was the full Mac
`HostUpgradePresentationTests` (24 tests), 3 selected `HostLifecycleConnectionTests`, 1 selected
`RecoveryFormModel` test, 2 selected `MultiplexedTerminalHost` tests, 3 selected
`RetentionReview` tests and 5 selected `HostRecordUpgradeCoordinator` tests: **38 focused tests in
6 suites**. It is not the full suite and not all tests in those suites, so it is not a full gate.

An external Swift job later blocked Phase B; the root did not interfere, verified the machine
quiet at UTC `2026-11-06T15:08:50Z` (load 2.64/2.77/2.73, memory 70% free) and resumed.

### Source identity and stop state

The local index code tree is exactly `acf5c421faa10ffebd1accf7d8d35f6f1e1dcf08`. The remote
`$ROOT/src` retained no `.git`; the executor briefly ran `git init`, add/A and `write-tree` before
and after each run, compared the expected tree, then removed `.git` and the `.build` test symlink.
The root's `git -C "$ROOT/src" rev-parse HEAD^{tree}` therefore failed with exit 128 because the
metadata had been intentionally removed; that is not a test failure or a source change. The
executor's reported `write-tree` was `acf5` on both sides (a tree, not a clean `HEAD` commit). A
local archive SHA-256 was
`27bf55bb9087051e84b7bddb302199d5a3d3522ed4541d189d964fdab01439a1`.

This report edit changes only the documentation tree; it is not the tested code tree. Final gates
will use another brand-new task-owned `$TMPDIR` copy and scratch with retained metadata and a
recorded tree, so a fresh final default test, `swift build` and `swift build --product
MuxHavenMac` have **not yet run**. After the gate the root will record the tested code tree
separately from the final documentation-inclusive commit.

No final full suite, two final Swift builds, commit, push, packaging, manual step 6, real provider,
real service, registration, install, PR, `main` update, global harness change or personal-host
action occurred. Final review is pending, the existing old `c517527` artifact is not evidence,
future full commands remain pending, and Task 11 is not complete.

## Task 11 final scoped follow-up and introduced blocker, 2026-11-07

This documentation-only append preserves all earlier history and stop states. It changes only this
existing, unstaged report, leaves the four untracked 2026-11-05 documents and all production, test,
resource, package and project files untouched, and stages, commits or pushes nothing. It starts
no test, build, SSH, network, runtime, service, GUI or manual action.

### Prior scoped review and bounded last pass

The previous five-fix review on `acf5c42` (`ses_e4e868293ffepeBr5KdhdGuovC`) found no introduced
P1 or P2 but reported three existing acceptance holes in requested behavior: the actual direct
legacy UI rejection was unexercised, the committed-source check did not precede the attempt guard,
and the prepared retained upgrade offered no Continue. The user then authorized at most one further
bounded fix pass for those three items, with no new review cycle promised.

The last pass changed four files, 235 insertions and 20 deletions: `AppModel+HostUpgrades.swift`,
`AppModel.swift`, `RecoveryFormModel.swift` and `HostUpgradePresentationTests.swift`. It changed no
Core case or protocol revision, was test-first, and addressed direct legacy rejection,
committed-check ordering before the attempt guard, and prepared Continue. No corrective architecture
for the blocker below is proposed or applied. A fresh final scoped reviewer
(`ses_e4e6883cbffe48CjoXV8VKP8iF`) examined only `acf5c42` -> `72517f1` and direct code, not whole
Task 11; it found the introduced P2 below, so the blocking threshold is met and this pass is
exhausted.

### Source identity and focused validation

The local staged code tree is exactly `72517f15f61cfd4fbfd87b7c90c682d29c61c5c6`. A worker reported
the remote copy equal through an external `GIT_DIR`/worktree hash while `$ROOT/src` contained no
`.git`; no real commit `HEAD` exists for that remote copy, and this report does not claim `git -C
"$ROOT/src" rev-parse` works. The archive SHA-256 was
`557f41c24993293673589ac5a5bb6012f39302053b982ac6091db0eeb00d1291`. The staged source excludes this
unstaged report and the four untracked 2026-11-05 documents.

The root read actual logs independently and did not rerun tests. `$ROOT` is normalized to the
current remote agent's own temporary root; no machine-specific absolute path is recorded. Runs
shared this prefix:

```
env -u MUXHAVEN_NATIVE_SIGNING_TESTS -u MUXHAVEN_LEGACY_HOST_FIXTURE xcrun swift test --scratch-path "$ROOT/scratch" --cache-path "$ROOT/cache" --manifest-cache local --filter '<filter>'
```

The exact regression filter was `legacyHostRejectsFreshOriginalHarnessBeforeRecover|legacyHostStillAllowsExplicitTargetAndCapableFreshHarness|checkFinishesExternalCommitBeforeReplacementSourceGuard|preparedRetainedUpgradeContinuesOnlyOnExplicitContinue`.

- RED tree `0f65c9c81c01ace5aa4d511e2eb92ebc18079b89`, `logs/lastfix-red.log`: Build complete 23.46 s;
  4 functions in 1 suite failed with 14 issues, exit 1. The allowed-paths control passed; the fresh
  Claude/Codex parameter cases reached the old guard with wrong delegation behavior and error, the
  committed-source check lacked its ordering guard, and the prepared case executed no continue. These
  are actual failures, not setup errors.
- GREEN tree `72517f1`, `logs/lastfix-green.log`: 4 functions in 1 suite passed in 0.183 s, exit 0.
- Combined `logs/lastfix-combined.log`: 32 tests in 3 suites passed in 0.759 s plus 10 tests in 3
  suites passed in 1.193 s, **42 focused tests in 6 suites**, exit 0. The worker observed individual
  run exit codes; the root read the summary logs, and no new tests ran for this report.

This is focused validation, not the full suite. The prepared case's first GREEN exposed a fixture
metadata async-apply race; the final test seeds a directory group before reservation. No production
revert is counted as RED. Swift 6.4.2 and Xcode 27.2 remained pinned, including SwiftTerm `37cc25ee`;
native opt-ins were unset, `--no-parallel` was not used, and none of the fresh full default test,
`swift build` or `swift build --product MuxHavenMac` gates has run.

### Introduced P2 blocker

The last fix introduced a P2 at `Apps/MuxHavenMac/AppModel.swift` lines 368-371. The new fresh
Claude/Codex guard requires `await host.runtimeInfo(for: current.id)` to return non-`nil` with both
lifecycle and transfer support before recovery. For an ended record whose owner is retired managed
Host A while a capable active Host B exists, `MultiplexedTerminalHost.runtimeInfo(for:)` lines
159-168 explicitly return `nil` when the owner is retired. The GUI therefore throws unsupported
before the existing directory-backed retained recovery can validate Host B and read its catalogue
without the old Host. `HostRecordUpgradeCoordinator.recoveryEvidence` lines 588-652 and
`validateRecoveryRestoration` lines 813-820 support that path. Fresh same-record harness recovery
regressed although no legacy wire fallback was involved. The root independently read these connected
lines and confirmed the finding; no automatic runtime or native check ran for it, and no fix was
applied.

The final scoped review closure is mixed. Direct legacy rejection and its localization were delivered,
but this retired-managed regression blocks full closure. The committed-status check before the attempt
guard was delivered, as were prepared Continue, cancel and explicit same-plan preflight. Fixes 2, 4
and 5 remain scoped verified only; this is not full acceptance.

### Stop state

Task 11 remains unaccepted with the introduced P2 after the last authorized pass. No further fix or
review loop is authorized here; the root must stop and ask the user. The local uncommitted draft is
preserved. No final unfiltered `swift test`, `swift build` or `swift build --product MuxHavenMac` ran
for this candidate, and there is no feature commit, backup push, PR, `main` update, Task 12 work or
whole-branch review. No manual step 6, human acceptance exercise, service, SM, BTM, install, provider,
global harness or personal Host/App action occurred.

Manual acceptance proposal delivery remains pending a qualified build; the old `c517527` artifact is
not Task 11 evidence. Live correction and v2 remain rejected or deferred by the user; unreleased v1
on the same branch is not a new constraint. The four untracked 2026-11-05 documents and the staged
code remain unchanged. After this append only a local `git diff --check` and identity/status
verification are allowed. The root will ask the user for a decision.

## Task 11 receiver-capability fix and final preflight pause, 2026-11-07

The latest user single-place authorization fixes the previous P2 by receiving
`host.runtimeInfo()` rather than the source-side
`host.runtimeInfo(for: current.id)`. The `nil` receiver is unavailable, and the
non-null receiver lacks both lifecycle and transfer support, so the legacy old
Host cannot fresh-start Claude or Codex as OpenCode. Explicit-target and
capable-fresh allowances are unchanged. The Coordinator preflight stays
authoritative and unchanged. The product diff is only `AppModel.swift` (12
additions, 2 deletions), one `RecoveryFormModel` line mapping existing
`Strings(.unavailable)`, plus a test file and fixture. There is no Core,
protocol, Coordinator or facade change. The main agent line-by-line read and
confirmed the old-Host guard; no further independent review per user direction.

Real RED tree `470b463de850a2281665ef8593368408743e4710` was product exactly
`72517f15f61cfd4fbfd87b7c90c682d29c61c5c6` plus the new test file only
(`logs/receiver-red-final.log`, `logs/receiver-red-final/run.log`). Build
complete 21.16s, 4 functions / 1 suite failed, 5 issues, exit 1, tree
before/after `470b`. Retired A with an actual Codex record to active B was
blocked as unsupported before the fix; the nil-receiver Claude/Codex wrong
unsupported and control legacy groups passed. No compile failure counted as
RED; the earlier parameter RED was superseded. GREEN tree `24ce4da` logs
(`receiver-green-narrow.log` / `run.log`) show 4 functions pass 0.299s exit 0,
tree before/after `24ce`. Combined logs (`receiver-combined.log` / `run.log`)
ran 34 Mac functions in 3 suites plus 10 Host functions in 3 suites, 44
focused functions in 6 suites, all passing; this includes the previous 42 plus
the retired-source Codex and the nil-receiver parameter Claude/Codex cases. The
root independently read the actual logs and exit records rather than rerunning.
The new real case retired A through AppModel/facade/Coordinator to B with a
stable record ID, new terminal ID, harness Codex and the private fake codex;
source A never connects or ends; one import only. No real provider launched.

Shared actual command:
`env -u MUXHAVEN_NATIVE_SIGNING_TESTS -u MUXHAVEN_LEGACY_HOST_FIXTURE xcrun
swift test --scratch-path "$ROOT/scratch" --cache-path "$ROOT/cache"
--manifest-cache local --filter '<filter>'`. Narrow regex
`retiredOriginalHarnessRecoversFreshOnCapableActiveHost|unavailableReceiverRejectsFreshOriginalHarness|legacyHostRejectsFreshOriginalHarnessBeforeRecover|legacyHostStillAllowsExplicitTargetAndCapableFreshHarness`.
Combined scope was Mac full `HostUpgradePresentation` (30) plus 3 selected
`LifecycleConnection` and 1 selected `RecoveryForm`; Host was 2 selected
`Multiplexed`, 3 `RetentionReview` and 5 `HostUpgradeCoord`. No
`--no-parallel`; native opt-ins disabled. Pin
`37cc25eeb8f3a06a86b2f13179d3c570d61cf478` clean, no dependency or toolchain
change, no `OperationQueue.main` error. ROOT normalized; no actual machine
absolute home or tmp paths. The remote TREE used an external GIT_DIR with hash
`24ce`; there is no `.git` in `src`, which is not HEAD proof.

Nonblocking follow-up per the user's inline point 4: the production test native
preflight needs `codex` resolvable from the login PATH; the actual spawn used
only the PRIVATE fake codex and no real provider. A missing installed `codex`
elsewhere could fail the new test. Coordinator injection is explicitly
forbidden here, so this test-portability limitation is recorded for later; it
is not a new requirement and is not fixed or skipped.

Final tester preflight was ONLY `ses_e4dab7795ffeu3MUYAbmLaSIJc`, which found
an external `swift test --filter OpenCodeConversationSurfaceTests` for a
different task on mac-m5 with a dependency fetch. Current agent uid 502 with
its own TMPDIR verified, Swift 6.4.2 / Xcode 27.2 build 27B52, macOS 26.7.2
build 25G332, arm64, 18 cores, 73% memory free, 3124M swap; `codex
command -v` only. Root performed one independent check at 2026-11-06T19:29:36.
No `swift test`, `swift build` or `swift build --product MuxHavenMac` commands
ran here. This is an environment pause, not a code-fix P2 or final failure.
Future work must use a brand-new own TMPDIR plus a NEW scratch record of the
`24ce` tree, three runs once, serial, stopping on any failure without a fix,
dependency or tool switch. No claim of a full gate passing.

Task 11's one-place fix is GREEN and the root checked it inline; full
validation remains PENDING and quiet. No feature commit, push, PR, `main`
update, Task 12 work, package, native UI, provider, service, BTM, real
registration, install, global harness or personal Host/App action occurred.
Step 6 was NOT executed and needs user approval; manual proposal delivery
remains pending a qualified build. Correction and v2 stay rejected; the four
untracked 2026-11-05 documents are preserved.

After this append only a local `git diff --check`, identity and report-header
verification ran; the report is the only changed file, HEAD and index are
unchanged, and the root stops here.

## Task 11 final automated verification and handoff, 2026-11-07

This section records final gates from tester session
`ses_e4dab7795ffeu3MUYAbmLaSIJc` in a new environment and appends to prior
Task 11 history without rewriting earlier stops, proposals or rejections.

### Environment and isolation

ROOT is normalized as `$ROOT` (new root basename `muxhaven-task11-final.0INt5m`;
no machine absolute home or temp path is recorded). The tester used uid 502
with its own private `TMPDIR`. Layout: `SRC=$ROOT/src`, `SCRATCH=$ROOT/src/.build`
as a new, real, ignored directory, `CACHE=$ROOT/cache` new and empty, and
`LOGS=$ROOT/logs`. Source was a `git archive` of tested commit
`24ce4da814a7c139e0d5a5022a81506bad6220b2` unpacked into a new copy; archive
SHA-256 `93ba1826e18b1d00e92790b889ef18529d07cf7239c8954132e9e23b42c4f82a`.

The only remote use was an ephemeral remote-only snapshot HEAD
`8d7fd290eadd85404f41aecb97e657380e1d6081` with tree `24ce4da`, not the
feature commit. It was the tester's own temp repository, not the old host
temp, with no cache or build objects reused; tracked source was clean with
zero status entries before and after.

Toolchain: Swift 6.4.2, Xcode 27.2 build 27B52, macOS 26.7.2 build 25G332,
arm64, 18 cores. `DEVELOPER_DIR` was unset and the toolchain was not changed.
The root's one preflight read at 2026-11-07T05:45:22Z found no active
Swift/XCTest/Xcode/clang/Go process. The tester's quiet log starts about
05:49:05Z and ended 05:52:48Z with load 3.18/3.16/3.02 and 68% memory free;
there was no waiting, retry, kill or other-job interference.

### Exact commands and results

All three commands ran once, serially, with native opt-ins unset and without
`--no-parallel`, a filter, a skip, a fix or a retry. Paths are normalized;
`commands-record.txt` holds the actual return codes, tree and timings:

- `env -u MUXHAVEN_NATIVE_SIGNING_TESTS -u MUXHAVEN_LEGACY_HOST_FIXTURE xcrun
  swift test --scratch-path "$SCRATCH" --cache-path "$CACHE" --manifest-cache
  local` exit 0, 221 s, `logs/swift-test.log`.
- The same `swift build` command exit 0, 1 s (Build complete 0.90 s),
  `logs/swift-build.log`.
- The same command with `--product MuxHavenMac` exit 0, 1 s (Build complete
  0.50 s), `logs/swift-build-MuxHavenMac.log`.

### Test, build and pin summary

Mac had 434 tests in 44 suites pass in 11.173 s; Ingress 38 tests in 7 suites
in 0.082 s; Host 1111 tests in 95 suites in 126.448 s; Core 171 tests in 30
suites in 0.014 s. That is 1754 declared tests, 18 skipped and 0 failures;
1754 is not an executed-test count. A separately spawned internal
budget-measurement child (1 test, 1 suite, 2.555 s) is not an extra final gate
or part of the test total.

The skips are 14 native signing tests, the legacy actual-binary skip
`sentinelBlocksAnActualLegacyBinary`, and three others:
`childWaitDoesNotBlockCooperativeProgress`, `nativeResumeAndConfigSurviveHostLoss`
in the isolated native OpenCode fixture, and
`runningLookupDoesNotBlockCooperativeProgress`. The new
`retiredOriginalHarnessRecoversFreshOnCapableActiveHost` regression started
and passed in 1.230 s.

Build logs 2 and 3 have no warnings. The `swift-test` compile log contains 34
warning lines covering 12 distinct deprecations, test-fixture unused-await and
similar; this is not a zero-warning claim, and no fix was made this round. No
`OperationQueue.main` error appeared. SwiftTerm stayed pinned at
`37cc25eeb8f3a06a86b2f13179d3c570d61cf478`, clean before and after, and
`Package.resolved` is unchanged.

### Must-fix item for whole-branch review

**MUST FIX during whole-branch review before branch acceptance/merge:**
`retiredOriginalHarnessRecoversFreshOnCapableActiveHost` depends on the login
shell finding a REAL installed `codex` during native preflight. This violates
the repository rule that tests must not depend on machine-global environment.
The actual spawn used only the private fake codex and no real provider
launched, but the lookup still consults global state. This is not merely a
portability note. The user explicitly withheld a fix this round, and
Coordinator injection remains rejected. The whole-branch review must remove
this global-environment dependency before acceptance.

No new Core or protocol version changes are authorized; Transfer Revision 1
remains unreleased and branch-only. No old spec or plan is rewritten, and this
user-approved report note is the only new requirement from review. Correction
and v2 remain rejected or deferred.

### Scope and closeout

These results are full Swift gates, not GUI, native-provider, service,
registration, signing, notarization, packaging or release acceptance. No
manual step 6 occurred, and the old `c517527` artifact is not Task 11 GUI
evidence. The manual acceptance proposal will be produced by the planner only
after this push and needs user approval before execution. No Task 12 work and
no whole-branch review were performed.

The current status is automated Swift gates PASS, with manual step 6 NOT
performed and the full-branch review still open. Closeout stages only this
report (Task 11 source is already staged at tree `24ce4da`), creates a commit
subject `feat(ui): manage gradual Host upgrades per terminal` with parent
`a668f8cc97abe7d3e40f0a1f4f7e376d8c97bd1f` and no amend, then performs an
ordinary push to the same feature branch. The four untracked 2026-11-05
diagnostic documents stay unstaged. The resulting commit identity and push
verification are returned in the handoff message rather than embedded here.
## Task 12 packaging integration (2026-11-07)

This append records the authorized Task 12 steps 1-3 packaging change. It is
automated and mock/static evidence, not native acceptance: no Developer ID
signing, notarization, upload, ServiceManagement registration, background activity
or personal Host action ran, and no Task 12 step 4 native A/B or whole-branch
review started.

### Historical Task 11 step 6 blocker (recorded, not repaired by this change)

Task 11 step 6 was `BLOCKED`: `scripts/build-app.sh` produced a desktop with the
production `CFBundleIdentifier` `org.muxhaven.local.app` while its nested
`MuxHavenHostRuntime.app` used `org.muxhaven.local.app.development`, so
`BackgroundHostService.validateNamespaceBinding` correctly refused the mixed
desktop. The release project also had no embedded, signed
`MuxHavenHostRuntime.app`. The unexecuted manual checklist must merge into one
combined Task 12 step 4 native A/B execution, and only after explicit approval;
it is not already done, and these fixes do not constitute native acceptance.

### Local and distribution namespaces

- `scripts/app/Info.plist` (local ad-hoc desktop) now uses
  `org.muxhaven.local.app.development`; `scripts/app/MuxHavenHost.plist` (local
  legacy agent) uses the same development namespace. `scripts/build-app.sh`
  continues to pass only that namespace to the assembler. The retained legacy
  desktop Host/hook paths are unchanged for first adoption.
- `release/Info.plist` plus `release/MuxHavenHost.plist` keep the production
  `org.muxhaven.local.app` identity and agent for the distribution archive. The
  signed support bundle still owns its namespace, build key, bundle identifier
  and LaunchAgent label; the desktop never selects another bundle's plist.
- A future real release keeps the existing Developer ID team, tag, notarization
  and upload policy unchanged. No Developer ID operation ran in this change.

### Independent nested support app

- `release/project.yml` gains an `Assemble independent Host support app`
  post-build phase owned by `release/assemble-support-app.sh`. That short owner
  reads the native target's `ARCHS`, `CONFIGURATION`,
  `MACOSX_DEPLOYMENT_TARGET` and `SWIFT_VERSION`, writes normalized settings
  through `scripts/app/write-host-settings.py`, then invokes the existing Task 2
  Host manifest generator via Task 3's `scripts/app/assemble-host-runtime.sh`.
  There is no second manifest implementation and no new dependency or framework.
- The normalized settings include `compilerFlags: ["-parse-as-library"]`, which
  matches the Host target's effective `OTHER_SWIFT_FLAGS` in both SwiftPM and
  Xcode. Both the local build and release phase call the same helper, and
  `test_swiftpm_and_xcode_equivalent_settings_normalize_to_one_key` now carries
  that shared effective flag.
- The nested support app carries its own `Contents/Resources/host-build.json`,
  build-qualified `CFBundleIdentifier`/agent and `700`/`600` private modes. It
  never contains the desktop `release-source.json` or `runtime-build.json`.
- `release/MuxHaven.xcodeproj/project.pbxproj` was
regenerated through the canonical `xcodegen generate --spec release/project.yml
--project release` path with `postGenCommand` normalization. XcodeGen 2.45.3 is
already installed and was not installed or replaced by this task. Repeated
generation is semantically stable: the same three copy phases (Host executable,
helper, resources) and source inventory are produced. XcodeGen's Swift
dictionary iteration can swap the relative order of the two otherwise
independent helper/resources copy phases, so byte-identical regeneration
requires `SWIFT_DETERMINISTIC_HASHING=1`; the checked-in project is one valid
canonical output and the packaging inventory test verifies its contents.

### Packaging and archive validation

- Both `scripts/release/package-dmg.sh` and its byte-identical
  `ci_scripts/package-dmg.sh` symlink copy sign inside-out: legacy hook, legacy Host,
  nested support hook, nested support Host, nested support app, then the desktop
  app; the DMG signature follows separately. There is no `--deep` signing
  shortcut. The script verifies the support app both as a standalone artifact
  immediately after its own signature and again after the desktop seal and DMG
  copy; the named Python regression executes this actual script against fake
  tool bins and captures the sign order.
- `scripts/release/cloud-upload.py` now validates the exact five expected Mach-O
  files (desktop app, legacy Host and Hook, nested support Host and Hook) instead
  of accepting any three, rejects any extra or replaced Mach-O, and validates the
  nested manifest/key, namespace, build-qualified bundle and agent identities,
  the absence of desktop receipts inside the support app, and the legacy
  production agent. This is not a looser arbitrary-binary allowance.
- Python evidence used explicitly fake Apple inspectors and fake Developer ID
  commands only. The focused new packaging suite passed 7 tests (the five
  required regressions plus the source-inventory and copy-equivalence controls);
  `test_cloud_upload.py` passed 32 tests; the affected
  `scripts/app/test-host-build-manifest.py` module passed 18 tests; and the
  focused static `production-candidate` layout test passed 1 test. `bash -n`,
  `plutil -lint`, the `cmp` copy-equivalence check and `git diff --check` also
  passed. No real signing, keychain, notarization, archive or app-assembly run
  occurred.
- A genuine boundary regression was observed before its fix: the new
  `write-host-settings.py` helper assumed the first `xcrun swift --version` line
  started with `Apple Swift version `, but the actual toolchain prefixes
  `swift-driver version: ...`. The new `WriteHostSettingsTests` failed against
  that real shape, then the helper was changed to locate the marker within the
  first line. Both the local build and the native release phase now accept the
  actual toolchain and still reject unrecognized text.

### Documentation and remaining acceptance

`README.md`, `release/README.md` and `docs/runbooks/release.md` now describe this
layout and its limits. `scripts/app/test-build-app.sh` asserts the local desktop
and legacy agent share the support runtime's development namespace and still
asserts the nested app's independent signature, helper lookup and owner-only
modes after staging; its existing running-bundle, symlink and no-clobber refusal
assertions remain enabled. The layout harness gained a static
`--layout production-candidate` shape/signature check that performs no
registration, status or unregister call; actual native registration, approval,
relocation/reuse, notarization and release acceptance remain **NOT RUN**.

The parameterized native release candidate was not built or executed. Task 12
step 4 native A/B, step 7 whole-branch review, the deferred Task 11
step 6 manual checklist and the unrelated whole-branch `retiredOriginalHarnessRecoversFreshOnCapableActiveHost`
global `codex` PATH dependency remain open. That dependency must be fixed during
the whole-branch review after native acceptance; it was not changed here.

### Task 12 step 2 first-review fix (2026-11-07)

The first fix attempted both material packaging findings from the review of the
`7405910` tree. Its independent re-review of staged tree `a1e461e` marked the
Archive-product P1 **NOT ADDRESSED** because valid product symlinks were still
refused; the signing P2 was **ADDRESSED**. The remaining P1 is addressed by the
second source-fix round below, pending its independent re-review. The approved
single build-phase owner and packaging contract are unchanged.

1. **Archive product root.** `release/assemble-support-app.sh` used
   `TARGET_BUILD_DIR` for both the desktop output and the Host/Hook products. In
   an archive, `TARGET_BUILD_DIR` is the installation root and both tools are
   `SKIP_INSTALL = YES`, so their products are not siblings of the installed app.
   The first fix wrote the nested app beside the desktop at
   `TARGET_BUILD_DIR` but copied the Host and Hook from `BUILT_PRODUCTS_DIR`,
   which is where the existing Xcode copy phases already take the embedded
   copies. No staging framework, second assembler or flattened-product
   assumption was added. That fix did not handle Archive product symlinks and
   is superseded by the embedded-copy input path in round 2 below.
2. **Unsigned nested app.** The new support app was left unsigned before
   Xcode's automatic outer desktop signature; signing the tool executables does
   not seal the containing bundle, and the later Developer ID re-sign in
   `package-dmg.sh` cannot repair an already-failed archive. The phase now signs
   the nested hook, Host and support app inside-out with the current
   `EXPANDED_CODE_SIGN_IDENTITY` (adding `--options runtime` when Xcode requests
   hardened runtime) and verifies each target plus the deep bundle before
   returning. `CODE_SIGNING_ALLOWED=NO` skips that step and leaves the
   Developer ID re-sign required; a signing build without an identity fails
   closed. The future Developer ID re-sign remains separate and this ad-hoc
   Xcode context does not imply published-release qualification.

The first fix's initial pre-fix run used two new regressions that run the actual
production phase with distinct desktop install and tool product roots and only
fake external Apple boundaries (`codesign`) plus fixture copies of the two
toolchain/SwiftPM metadata readers. The first run of both tests against the
unfixed phase failed: `test_xcode_phase_uses_archive_safe_tool_products` with
`Refusing a missing Host executable product`, and
`test_xcode_phase_signs_nested_support_in_current_xcode_context` at the same
earlier product-root boundary. This did not independently establish a pre-fix
signing RED. The findings were then reproduced separately by
reverting one production edit at a time in private variants: with only the
product-root edit reverted the first test failed with the missing Host product;
with only the signing block removed the second test failed because the captured
nested signing sequence was empty. Those private reversions were post-hoc
diagnostics, not a new genuine tests-first RED. A further probe of the new signing block
showed that macOS's Bash 3.2 rejects an empty `"${options[@]}"` under `set -u`
(`options[@]: unbound variable`), so the expansion is guarded and the regression
also covers a build without hardened runtime. After the fix both tests pass,
including nested sign order hook -> Host -> support before a fake outer desktop
seal, sealed-artifact verification, a missing-signing-context refusal and a
refused-sign non-success control.

The checked-in project was regenerated with
`SWIFT_DETERMINISTIC_HASHING=1 xcodegen generate --spec release/project.yml
--project release` (existing XcodeGen 2.45.3, no install); XcodeGen embeds the
phase script body inline, so the regenerated `project.pbxproj` carries the new
body and is otherwise unchanged. `release/README.md` and the release runbook
describe the product root and the in-build seal. Checks run locally: the full
`python3 -m unittest discover -s scripts/release/tests -p 'test_*.py'` suite
passed 151 tests. This response is a first fix pass with focused GREEN only: no
Swift build, native archive, Developer ID signing, notarization, service
registration, native A/B, whole-branch review or commit was performed, and
none is claimed.

### Task 12 step 2 second-review fix (2026-11-07, final source-fix round)

Escalation is limited to the remaining Archive-product P1 from re-review
`ses_e4a474e98ffeKF6C04B3H682tc` of staged tree
`a1e461eeb01c6fa82974f17ca40253ae16bd5c6d`. Apple's
[BUILT_PRODUCTS_DIR reference](https://developer.apple.com/documentation/xcode/build-settings-reference#BUILTPRODUCTSDIR)
permits file or symlink products; both the first fix and Task 3's strict
assembler refused symlink inputs. This round does not relax that assembler or
introduce a symlink resolver, option, manifest path or build product.

**Genuine RED before any production edit.** Only
`scripts/release/tests/test_packaging.py` differed from `a1e461e` in real staged
tree `b603430b7fa79e5347941e8b0b94ce1bebc57b1b`. The phase and shared assembler
were byte-identical to that base (`git show` piped to `cmp`), and the diff
excluding the test file was empty. The new fixture separates the installed
desktop from `BUILT_PRODUCTS_DIR`, symlinks Archive tools to
`UninstalledProducts/macosx`, and supplies the regular executable copies left
inside the desktop by the earlier Xcode copy phases. Distinct synthetic bytes
prove which inputs the phase actually uses. No production code was reverted
after implementation to manufacture this RED.

```sh
PYTHONDONTWRITEBYTECODE=1 python3 -B -m unittest discover -s scripts/release/tests -p test_packaging.py -k test_xcode_phase_accepts_archive_product_symlinks_via_embedded_copies -v
PYTHONDONTWRITEBYTECODE=1 python3 -B -m unittest discover -s scripts/release/tests -p test_packaging.py -k test_xcode_phase_refuses_symlinked_embedded_inputs_without_effects -v
```

- Archive RED: exit 1, one assertion failure, `1 != 0 : Refusing a missing Host
  executable product`; log `red-archive-symlinks.log`, SHA-256
  `ba3971ac93d67151ef8938d412b9acc730a21d1c52f8c5866ee001a30d71d44f`.
- Embedded-input control RED: exit 1, both Host/hook subcases failed with
  `0 == 0 : a symlinked embedded input was accepted`; log
  `red-embedded-symlink-refusal.log`, SHA-256
  `5d8c2669d005af081f83ebbc1f9ef18d61e2e94829e37f196699e263f85688bc`.

**Minimal owning fix.** `release/assemble-support-app.sh` now takes the already
embedded `MacOS/muxhaven-host` and `Helpers/muxhaven-hook` under the desktop's
`TARGET_BUILD_DIR` plus `CONTENTS_FOLDER_PATH`. It validates regular, executable,
non-symlink, current-owner files and their input directories before writing
settings or replacing the incremental output. It copies only those files
(`cp -P`) into one private `mktemp` directory under `TARGET_TEMP_DIR` with the
flat names Task 3 expects, passes it via the existing `--products` interface,
and traps cleanup of only that exact temporary stage. The Archive product
symlinks and original targets are never used or changed. The tests verify their
identity, modes, timestamps and bytes, preserve an unrelated neighboring input
directory, and confirm rejected embedded links leave an existing output runtime
untouched with no settings, temporary inputs or signing effects.

The complete signing block and success line are byte-identical to `a1e461e`:
hook -> Host -> support app with the current Xcode identity, conditional
hardened runtime, Bash 3.2-safe empty-array expansion and strict verification
before the outer desktop seal. Task 3's assembler, manifest/provenance rules,
five-Mach-O inventory, private `700`/`600` layout, namespace plists and separate
future Developer ID packaging policy remain unchanged. No Swift/Core/protocol,
coordinator, dependency or source-product change was made.

**Focused GREEN only.** Local Python 3.12.10 ran:

```sh
PYTHONDONTWRITEBYTECODE=1 python3 -B -m unittest discover -s scripts/release/tests -p test_packaging.py -k XcodeSupportPhaseTests -v
PYTHONDONTWRITEBYTECODE=1 python3 -B -m unittest discover -s scripts/release/tests -p test_packaging.py -v
PYTHONDONTWRITEBYTECODE=1 python3 -B -m unittest discover -s scripts/release/tests -p test_native_project.py -v
```

All exited 0: 4 phase tests, all 11 packaging tests (previous 9 plus 2), and
1 native-source inventory test, respectively. The phase and packaging signing
boundaries used **MOCK Apple tools only**; there was no real signature operation.
The missing-identity, refused-sign, unsigned-build and no-hardened-runtime controls
continue to pass. Source-GREEN staged tree before these documentation updates:
`da0851a44fd5be4cdcc5afb99dc1ae4c235edafa`. Logs
`green-xcode-phase.log`, `green-packaging.log`, `green-native-project.log` have
SHA-256 `5147bce631f5d765cff4f76def2b2c53f01beaa2d94d3ef65814cfe6927aefae`,
`e553eb95e5c07f7fae420d2956d8e3b9f7309211921d294f6264c7717bb95082`,
`8f005dcbf2ec557514c4be0953da0c13c312c86528f51af7cd999e9e23e8ec61`.

The checked-in inline phase was regenerated twice with installed XcodeGen
2.45.3 using
`SWIFT_DETERMINISTIC_HASHING=1 xcodegen generate --spec release/project.yml --project release`
and the existing normalization hook. The decoded inline body equals the actual
helper exactly (5,325 bytes); the second project generation is byte-identical by
`cmp`. The project diff changes only that inline script, not source inventory,
copy phases or products. `bash -n` for the phase, unchanged shared assembler and
release package script, `cmp` of release/CI package scripts, `plutil -lint` of the
project and staged/unstaged whitespace checks exited 0. The release README and
runbook now describe embedded inputs rather than direct product-root reads.

This round ran no final eight-gate sequence, full release suite, Swift build,
native Archive, Developer ID/keychain/notary/upload operation, service action,
native A/B, whole-branch review, install, commit or push. The historical Task 11
step 6 blocker remains recorded above, with its unrun manual checks combined
with the single future explicitly approved Task 12 step 4 native A/B run. Real
Xcode/physical acceptance and the deferred whole-branch global `codex` test fix
remain open. This is the last source-fix round; any material remaining re-review
finding must return to the user, not trigger a third source-fix round.

## Task 12 final command results and protocol deviations, 2026-11-08

Receipts for staged Task 12 tree `78c8eceaf3bcec202ae1136b23e5ce055921be7b`; status
only, no new requirement or design. Times are UTC 2026-11-07 (heading local
2026-11-08). All eight main commands exited 0, but this is **not** an unqualified
8/8 protocol PASS because of the deviations below.

### Source, environment and isolation

HEAD is `c0b000f4aeba952b2dfbb668e61c302cc92d821f`; the index tree is the Task
12 tree above (21 files, 2007 insertions and 100 deletions). No tracked unstaged
changes existed before this append. The four untracked 2026-11-05 diagnostic plans/specs were preserved and
excluded from every validation archive.

`$P` is the normalized report name for the new private validation root owned by
the M5 agent (uid 502); its basename, home and temp paths are unrecorded. Each
gate used a fresh `$P/gateN/src` archive of the tested tree, own Swift
cache/scratch (fresh `src/.build` for Swift) and own logs; ephemeral Git metadata
was honest scaffolding, not a branch/commit. Trees were clean at `78c8ece` before
and after.

Swift 6.4.2, Xcode 27.2 (build 27B52), macOS 26.7.2 (build 25G332), arm64 with
18 cores, Node 26.3.0, Python 3.14.3; no tool switch or dependency/pin change.
SwiftTerm stayed clean at `37cc25eeb8f3a06a86b2f13179d3c570d61cf478`. Root
independently read all eight gate metadata files plus the actual gate 1
summaries, gate 5 skip, gate 7 PASS and gate 8's exact empty log;
those reads were not a new run.

### Commands and results

Shared prefix: `env -u MUXHAVEN_NATIVE_SIGNING_TESTS -u
MUXHAVEN_LEGACY_HOST_FIXTURE -u MUXHAVEN_NATIVE_RECOVERY_FIXTURE /usr/bin/time
-p`; each command ran in its gate's own fresh copy. Serial; no `--no-parallel`,
filter or new skip; no failed command retried; no source changed after freeze.
Logs are `$P/gateN/logs/gateN.log`/`.meta`.

1. `xcrun swift test --scratch-path $P/gate1/src/.build --cache-path
   $P/gate1/cache --manifest-cache local`: exit 0, 209 s, 12:31:49-12:35:18.
2. `xcrun swift build --scratch-path $P/gate2/src/.build --cache-path
   $P/gate2/cache --manifest-cache local`: exit 0, 52 s, Build complete 12.56 s,
   12:36:10-12:37:02.
3. Same build with `--product MuxHavenMac` and gate 3 own paths: exit 0, 52 s,
   Build complete 12.03 s, 12:37:40-12:38:32.
4. `node --test scripts/opencode-bridge/bridge.test.mjs`: exit 0, 127 tests,
   127 passed, 0 failed/0 skipped, 29 s, 12:39:01-12:39:30.
5. `python3 scripts/app/test-host-build-manifest.py`: exit 0, 18 declared,
   1 skipped/17 executed, 18 s, 12:40:02-12:40:20.
6. `python3 -m unittest discover -s scripts/release/tests -v`: exit 0, 153 tests,
   0 skipped/failures, 29 s, 12:41:36-12:42:05.
7. `bash scripts/app/test-build-app.sh`: exit 0, 98 s, 12:42:42-12:44:20; two
   running-bundle guards plus local ad-hoc codesign/layout/relocation/resources/
   mode/refusal checks passed.
8. Exact standard `git diff --check
   3ca53406f9e1cefa671333ec8817628c45e79b56
   78c8eceaf3bcec202ae1136b23e5ce055921be7b`: exit 0, empty, 12:48:12, in
   `gate8.exact.log`/`.meta`; `gate8.log`/`.meta` cover the first variant. Gate 8
   ran twice overall
   (deviation B).

Gate 7 produced local ad-hoc `$P/gate7/src/build/MuxHaven.app` (65 MB), preserved
but not launched/installed. Desktop identifier and support namespace both used
the development namespace; its own Host manifest supplied a 64-hex schema 1 key
with one input, the qualified identifier and agent label. Private `700`/`600`
modes, standalone nested signature and copy relocation were verified.
`TeamIdentifier` unset (ad-hoc only); Node/Python Developer ID boundaries fake.
No real Developer ID/keychain/notary/upload, Archive, ServiceManagement
register/status/unregister, BTM, `launchctl`, `sfltool`, provider, global
harness or personal Host/app write/stop. Earlier App/Host instances were
untouched; no PIDs/private paths are reported. Root did not independently
identity-parse the artifact after D.

### Counts, skips and warnings

Declared: 434 Mac/44 suites, 38 Ingress/7, 1111 Host/95, 171 Core/30 = 1754,
18 skipped, 0 failures (declared, not executed). The spawned budget child (1
test/1 suite) is not another test/gate; do not copy a worker total of 1755.
Skips: 14 native-signing, 1 legacy actual-binary and 3 other
(`childWaitDoesNotBlockCooperativeProgress`,
`runningLookupDoesNotBlockCooperativeProgress`,
`nativeResumeAndConfigSurviveHostLoss`).

Swift compile log: 34 warning lines, no errors; builds 2/3 add 12 warnings, none
new/fixed, so no zero-warning claim. Gate 5's
`test_real_repository_manifest_and_cli` skipped because the fresh Python-only
copy lacks `.build/checkouts/SwiftTerm`: a pre-existing test-owned guard. Coverage
gap, not proof all 18 declared tests ran; all 11 packaging tests passed.

### Deviations requiring user disposition

No automatic rerun, self-fix or silent acceptance.

- **A pre-Gate 7 quiet NOT PERFORMED.** Auxiliary awk failed on the stray `&& &&`
  in `if (n=="node" && && $0 ~ /node.*--test/) print;`. Outer SSH had `-u`, not
  `-e`; the empty capture was found, false `QUIET=yes` was printed and the
  packaging command continued. Its console text is tester-only, absent from
  remote gate 7 logs; root greps found none. The 12:12:30Z root quiet check and
  gate 6/gate 8/post-gate checks do not prove the immediate state; gate 7's
  guard passed but does not substitute. Pre-Gate 7 is not performed/not
  qualified; main gate 7 rc 0 stands.
- **B Gate 8 ran TWICE.** First variant `git -c core.whitespace=nowarn=
  trailing-space,space-before-tab,cr-at-eol diff --check` over the same trees
  at 12:46:14, exit 0/empty. `gate8.meta` omits the actual `-c` flag (outer tool
  context only). The exact standard command ran once at 12:48:12, correctly in
  `gate8.exact.meta`, also exit 0/empty. Not a failing retry, but it breaks
  one-check scope; the metadata mismatch is not washed away. Root did not
  re-execute.
- **C Gate 1 first transfer zero-byte.** The missing archive pipeline was
  detected before the test and restreamed; the test then ran once on valid
  `78c8ece`. No gate ran on empty input; not a product failure.
- **D auxiliary root metadata read failed.** After the gates, a root Python
  reader hit a quoting syntax error while reading artifact identity; not a
  gate/run or source fix, and it did not launch the artifact. The actual
  Host-key identity comes from tester/Gate 7 checks, not an independent root
  parse; no checksum is claimed against the missing read.

### Disposition and stop state

Scoped review is clear: Task 12 steps 1-2 were implemented, round 2 resolved
both archive-product and nested-signing P1 findings, and no material source
finding remains. No whole-branch review. The historical Task 11 step 6 blocker
(namespace mismatch plus absent embedded, signed support app) has source fixes
in the staged change, but no native qualification. Its unexecuted manual
checklist merges into one future approved Task 12 step 4 native A/B run, not run.

Eight main commands exited 0; workflow validation is **COMPLIANCE PENDING** user
acceptance of deviations A-D or new limited rerun authorization. No Task 12
feature commit/push; HEAD unchanged. Root stops and asks the user before commit
instead of silently accepting or retrying. Step 4 needs explicit approval; the
combined proposal requested after a qualified commit is forthcoming, not
executed. Step 7 whole-branch review follows native acceptance and must fix the
real global `codex` PATH dependency in
`retiredOriginalHarnessRecoversFreshOnCapableActiveHost` (violates repository
test isolation; unchanged). No PR, merge, main change, release or install. Not a
requirement or full-compliance claim; history, source and the four documents are
preserved; no further code-fix round is open.

## Task 12 deviation acceptance decision (2026-11-08)

On 2026-11-08 the user selected "accept existing results and commit". This
records user acceptance of the existing Task 12 evidence as sufficient for the
planned exact-subject feature commit and ordinary push, with the procedural
deviations retained. It is not retroactive exact-process compliance, does not
erase the historical **COMPLIANCE PENDING** disposition or deviations A-D, and
does not convert the eight rc-0 commands into an unqualified 8/8 protocol PASS.
The invalid pre-Gate 7 quiet check, double Gate 8 run with omitted `-c` metadata,
manifest 1 skip, Swift 18 skips and native limits all remain as disclosed. No
replacement check or rerun is authorized, and no source change, remote command
or native command has been made for this decision.

Historical Task 11 step 6 remains combined into one future Task 12 step 4 native
A/B run. A merged native A/B proposal is unexecuted and has no acceptance
effect; no Task 12 native acceptance or whole-branch review has occurred. After
approved native acceptance, Task 12 step 7's MUSTFIX real `codex` dependency in
`retiredOriginalHarnessRecoversFreshOnCapableActiveHost` remains outstanding and
is not touched now. No install, service action, Developer ID/notarization/
Archive/release, PR, `main` change, personal Host or global configuration effect
is included.

## First-adoption safe-stop implementation (2026-11-08, Phase B)

### Root cause and TDD

The existing **Adopt Legacy Host…** action called
`HostLifecycleController.adoptLegacyAfterSafeStop()` directly. That transaction
correctly refuses a running/registered source, but the action never performed
design §8's explicit safe stop: no existing `stopIfIdle` RPC, no positive
process/instance-lock exit evidence, no bundle validation, and no legacy-service
unregistration. A reconnect could therefore take the still-`.legacy` selection
and call `legacyEnsure` (register + kickstart) while adoption was being prepared.

Test-only RED used the exact pre-fix controller plus the new regression file:
Mac suite 19 tests, 11 failing tests / 46 assertion issues; the 8 existing
Adoption tests remained green. Focused controls
`busyLegacyHostIsNeverStopped`, `legacyArchiveIsConsistentWithWAL` and
`sourceSyncFaultIsPropagatedAndRecoveredFromSentinel` passed;
`sentinelBlocksAnActualLegacyBinary` remained skipped because
`MUXHAVEN_LEGACY_HOST_FIXTURE` was unset (not claimed executed). RED tree
`53d7f2e21941c0e59bbfc11752947955f126e44f`, exit 1.

The final focused GREEN ran the same filter with the three native opt-ins unset:
Mac suite 19/19 passed; package control suite 3 passed and the actual-old-binary
case skipped; exit 0. GREEN source tree
`6a4b9701c0c4f49be5e18d8f0fe3fa7bc74e5028`. Remote task copy was isolated under
the UID 502 task temp with separate `.build`/`.cache`; no external Swift job was
running before either run. No full `swift test`, `swift build`, product build,
native fixture preparation, service action or real provider interaction was run.

### Source changes

- `HostLifecycleController.adoptLegacyHostSafely()` is the action used by
  `AppModel.adoptLegacyHost()`. It sets an actor-isolated adoption fence before
  its first await, drains any already-entered legacy ensure, and holds the fence
  through stop, exit evidence, validation, unregistration and the existing
  `adoptLegacyAfterSafeStop()` transaction. `ensureSelectedHostRunning()` and
  `hostSelection()` recheck the fence after actor reentrancy, so new
  ensure/register/kickstart calls cannot run during the sequence.
- The sequence checks `HostServiceOwnership.executionState`: idle may proceed;
  held sends only the existing `RemoteTerminalHost.stopIfIdle()` RPC and then
  waits for positive `.idle`; unknown, timeout or cancellation throws before
  unregistration. A busy/`stillRunning` refusal is never retried and never
  unregisters or terminates a PTY. The idle state is rechecked after validation
  and immediately before unregistration.
- `LegacyHostServiceBoundary` is a narrow injected external boundary with
  `validateBundle` and `unregister` closures. Production wiring lives in
  `BackgroundHostService`: the existing bundle validation runs first, then
  `SMAppService` unregister is attempted and its resulting status is checked.
  `BackgroundHostService.refresh` (unregister+register) is not used, so the
  legacy singleton is never re-registered by this action. Only an exact
  `.notRegistered` result allows adoption; `.requiresApproval`, throw,
  `.enabled` and `.unavailable` fail visibly without an adoption row.
- Settings shows the localized button description “Only available when no
  terminals are running.” in English and Simplified Chinese.

### v0.1.15 source-level compatibility

Per the scout-corrected evidence, v0.1.15 is the lightweight tag direct commit
`3bdb4bc3f824045678a58325f67a3a6c6b0bd1e6`. Its `HostHello.version` is 1 and its
existing `stopIfIdle` request/`.ok`/`.failure` framing is compatible with the
current legacy route. Its RPC server awaits Host teardown, sends `.ok`, then
schedules the 100 ms `onIdleStop`/`exit(0)` path; main.swift owns the
`HostServiceOwnership`/server lifetime, so the original instance lock is not
released at the RPC acknowledgement. The implementation therefore waits for
positive `executionState == .idle` before validation/unregistration instead of
treating the reply as exit evidence. No compatibility fallback, new CLI flag,
namespace, signature policy, protocol message or transfer capability was added.

### Native and remaining limits

Native fixture preparation and native adoption flow were **NOT RUN**. No
provider fixture presence/availability was probed or inventoried in this pass.
The actual old-binary sentinel acceptance remains opt-in and unexecuted; the
non-native sentinel controls above ran. All service effects in focused tests
were injected fakes at the RPC/service boundary; no real registration,
unregistration, SMAppService status, launchctl, Developer ID, Archive or GUI
interaction occurred. The mandatory real-`codex` global test repair remains
untouched and deferred to whole-branch step 7 after native acceptance.

## Final validation blocked by SSH preflight (2026-11-08)

The post-implementation final validation pass was blocked before its first
check. Tester session `ses_e48134b17ffe5npnxsPX0R25j2` ran the M5 preflight
`ssh -o BatchMode=yes -o ConnectTimeout=10 -o ConnectionAttempts=1 mac-m5 ...`;
it exited 255 with `Operation timed out` while connecting to port 22. The
attempt was not retried, no remote command ran, and no remote parent, source,
archive, log or scratch path was accessed.

Consequently the final full `swift test`, `swift build` and
`swift build --product MuxHavenMac` were **NOT RUN**. No M5 remote version,
quiet evidence or source identity was confirmed by this failed attempt; the
earlier focused-run version and tree details are historical evidence only. No
reconnect, host-file or network repair is inferred here.

This does not change the scoped first-pass status above: the focused Mac 19/19,
package controls (3 passed, actual-old-binary sentinel skipped) and focused TDD
claims remain limited to that pass. It does not establish a completed bugfix, a
full-suite or product-build pass, native acceptance, or a replacement of the
deferred checks.

Remaining gate: the three final Swift commands, then exactly one independent
review. If that review finds a material issue, work stops without a second fix
round. The root task is stopped; no independent review, commit or push should
proceed until the user resumes it or SSH connectivity is restored.

Before this append the staged tree was
`1c8ec9ce5772408fe392f84e3e04d597ba4b3579`; only this report was appended and
staged afterwards. The other eight staged files and prior report content were
preserved.

## Resumed final validation and independent review stop (2026-11-08)

### Scope

This documentation-only append supersedes only the execution status of the
preceding SSH-blocked section; earlier stops remain history. It starts no fix,
test, build, SSH, network, native, GUI, packaging, commit or push action, and no
second review round is authorized. The parent ran the gates and read their logs,
metadata and the connected source; this append adds no check. The index kept nine
staged paths; tree `8d39649` differs from `1c8ec9ce...` only by this report's
31-line append, and the other eight files were unchanged.

### Disclosed preparation errors

Before any final Swift invocation two assistant auxiliary errors were disclosed.
A tester preflight hardcoded a `TMPDIR` that was not slash-compatible over SSH
and returned a normal exit 1 without usable remote TMPDIR evidence; a valid
remote TMPDIR, UID and quiet observation were then used. A second local
archive-validation attempt forgot to extract the archive and saw an empty tree;
it used no SSH. Neither ran Swift or created a remote source tree. The parent
then used one SSH invocation with validated archive SHA-256
`2db11e6d416af07495e4c59411226355b8e512cb7ab61176fa893be976c1a3a1` on exact
tree `8d39649`.

### Environment and isolation

`$P` is the normalized basename `muxhaven-legacy-adoption-direct.1VWg9N`; no
machine-private absolute path is recorded. Each gate used its own `$P/gateN/src`
copy of tree `8d39649386393d103536c42dd9863cb0de99b65a`, checked as a real Git
tree, with fresh `src/.build` and own cache. The source stayed clean, pinned
SwiftTerm `37cc25eeb8f3a06a86b2f13179d3c570d61cf478` was unchanged, pre-gate
quiet was yes and no SSHD drop occurred. M5 UID 502 ran macOS 26.7.2 build
25G332, arm64, Swift 6.4.2 and Xcode 27.2 build 27B52;
`MUXHAVEN_NATIVE_SIGNING_TESTS`, `MUXHAVEN_LEGACY_HOST_FIXTURE` and
`MUXHAVEN_NATIVE_RECOVERY_FIXTURE` were unset. Commands used `env -u` for those
flags with `xcrun swift`, own `src/.build` `--scratch-path`, own `--cache-path`
and `--manifest-cache local`; each full command ran once.

### Final commands

| # | Command | Exit | Window (UTC) | Duration |
| --- | --- | --- | --- | --- |
| 1 | `swift test` | 0 | 06:27:11-06:30:43 | 212 s |
| 2 | `swift build` | 0 | 06:30:44-06:31:36 | 52 s, Build complete 12.94 s |
| 3 | `swift build --product MuxHavenMac` | 0 | 06:31:37-06:32:27 | 50 s, Build complete 12.47 s |

Logs are `$P/gateN/gate.log` and `gate.meta`. Declared counts were Mac 445/44
suites, Ingress 38/7, Host 1111/95 and Core 171/30: **1765 declared, 18 skipped,
0 failures**. The internal budget child (1 test) is not another unique test. All
19 `HostLegacyAdoptionTests` passed.

The 18 skips are the 14 native-signing gates, the actual-old-binary sentinel
`sentinelBlocksAnActualLegacyBinary`, and three others
(`nativeResumeAndConfigSurviveHostLoss`,
`childWaitDoesNotBlockCooperativeProgress`,
`runningLookupDoesNotBlockCooperativeProgress`). There was no new skip flag,
filter, `--no-parallel`, Swift failure or retry. Deprecation and UI warnings
were observed, not errors; no zero-warning claim is made. These exit-0 commands
do not establish native, physical, service-management, provider, Archive or
signing acceptance; source-level v0.1.15 compatibility was not exercised by a
real old-binary run.

### Independent review

The only independent review is session `ses_e46236137ffeO8WWNa4xxOlHes`; it read
tree `8d39649` against base `52c1cac` with no edits, runs or native actions. The
root read the source and confirmed both material findings exactly.

**P1, cross-process legacy unregistration race.**
`HostLifecycleController.swift:163-177` performs the idle execution-state probe
at `:163-165`, which releases its temporary observation flock before the awaited
`legacyService.unregister` at `:167`; `BackgroundHostService.swift:424-430`
dispatches to the MainActor and `:370-376` performs the actual `SMAppService`
unregister. The per-controller adoption flag is not cross-process. GUI A's
stop-plus-idle-probe can suspend before the unregister effect; GUI B with its
own controller can then legacy-register and kickstart at
`BackgroundHostService.swift:313-328`; the restarted Host can acquire the lock
and may create a PTY; A's later unregister can kill that busy Host. `adoptStopped`
checks afterwards but cannot undo termination or guarantee no data loss. The
test `reconnectCannotEnsureBetweenLockReleaseAndUnregistration`
(`HostLegacyAdoptionTests.swift:1107-1151`) uses the same controller and does not
cover another process. This is material because the user prohibits unregistering
a running agent; it is not fixed and no design requirement has been written.

**P2, busy adoption reports the wrong message.** The busy `.stillRunning`
rethrow from `stopLegacyIfIdle` (`HostLifecycleController.swift:316-324`)
reaches `AppModel.issue(from:)` (`AppModel+HostUpgrades.swift:620-625`), which
maps only `HostLifecycleIssue` and `launchFailed`, not `stillRunning`. The adopt
catch at `AppModel+HostUpgrades.swift:221-222` therefore falls back to
`Strings.hostUpgradeFailed`, rendered at `HostRuntimeSettings.swift:196-198`.
The exact English copy is `The terminal upgrade did not complete. Existing evidence is retained; review the current state before retrying.`; the exact zh-Hans copy is `终端升级未完成。现有证据已保留；重试前请查看当前状态。`
(`Strings.swift:458`, `en.lproj/Localizable.strings:295`,
`zh-Hans.lproj/Localizable.strings:437`). The added description `Only available
when no terminals are running.` / `仅在未运行任何终端时可用。` is separate and
does not state the actual busy reason. The busy test only asserts
`problem != nil`, so it passes with the wrong message; copy and mapping are not
changed now.

### Adoption-entry matrix

`LegacyHostAdoption.adoptStopped` checks registration (`:153-155`), takes the
exclusive flock (`:163-169`) and rechecks registration under it (`:171-178`), all
before the first durable row (`:194-199`). If registration is not
`.notRegistered`, or another Host wins the lock at entry, it refuses without a
new adoption row. Once this Host owns the flock, a cooperating old executable
cannot open the catalogue. This does not protect P1's earlier unregister window
and must not be read as "all failures leave no row": prepared, archived, sentinel
and import phases are intentionally recoverable, with no whole-operation rollback.
No native execution claims cross-GUI acceptance of this matrix.

### Disposition and stop

The three exit-0 commands are not sufficient for acceptance while the two
material findings remain unresolved. No second fix round is authorized: no
source fix, re-review, commit or push. HEAD stays
`52c1cac4836361bb8dac1d3ccf7df42d89983214`; only Task 12 steps 1-3 are accepted.
The native proposal remains **UNTRACKED and UNAPPROVED**; native preparation and
execution remain **DENIED**. No PR, `main` update, release, install, personal
Host action or global harness change occurred. The mandatory real-`codex` global
test fix is unchanged and deferred to step 7 after a future acceptance;
preparation approval must not be requested while this bugfix is unaccepted.

Only this report is staged by this append; the other eight staged paths and the
five untracked documents are preserved.

## User-authorized last source fix pass: owned source lock and busy copy (2026-11-08, Phase B)

### Authorization and scope

The user authorized one last source fix pass after independent review, limited to
P1 (the cross-process legacy unregistration race) and P2 (the wrong busy message).
No design, specification, plan, CLI, protocol, capability, namespace or signing
change was authorized, and none occurred. HEAD stayed
`52c1cac4836361bb8dac1d3ccf7df42d89983214`; the nine staged first-pass paths were
preserved and the five untracked diagnostic documents (Nov 5 plans/specs and the
Nov 8 native acceptance proposal) remained untracked, unmodified and unstaged.

### TDD evidence

PHASE A wrote the tests before any product change. The test-only tree was
`914670686bf1c803300d8d3ada7481410ffed4f1` (one file:
`Tests/MuxHavenMacTests/HostLegacyAdoptionTests.swift`). Focused RED ran on
mac-m5 (UID 502, macOS 26.7.2 25G332 arm64, Swift 6.4.2, Xcode 27.2 27B52) in a
task-owned archive extraction with fresh `.build`, own cache, native opt-ins
unset and quiet process names: `xcrun swift test --scratch-path "$P/src/.build"
--cache-path "$P/cache" --manifest-cache local --filter HostLegacyAdoptionTests`.
Exit 1, `23 tests in 1 suite failed with 13 issues`, 0 skipped; 19 test functions
(expanded cases) passed and 4 functions (7 cases) failed. The failing cases were
two busy-copy assertions, the owned-lock boundary probes at
validation and unregistration, and all four release modes. `$P` is the task-owned
temp parent; the receipt is `$P/red.log` (sha256
`e79a176718a0bf7538f896e8276bfdb8f1b1510306e4c73421b69bb835f012ed`), kept intact
and not reused as a build directory. No machine-private absolute path is recorded
here; the exact path was reported to the parent. `red2.log` belonged to a
superseded parent and was removed with that parent; earlier quoted basenames were
ordinary reporting errors, not evidence changes.

### Source changes

- `HostLifecycleController.adoptLegacyHostSafely()` keeps the existing idle-stop
  RPC and the positive actual-exit wait, then acquires exactly one
  `HostServiceOwnership(paths: legacyPaths)` flock before `validateBundle`. That
  same object is held through validation, the real service unregistration and the
  entire adoption transaction. `defer { withExtendedLifetime(ownership) {} }`
  releases it on success, throw, `requiresApproval` and cancellation; the actor
  stores nothing afterwards. `validateOriginalIdentity()` is rechecked before
  validation, before unregistration and before adoption; the old
  observation-only idle checks are no longer the authority. The per-actor
  ensure fence and drain are unchanged and still cover in-process reconnects.
- `LegacyHostAdoption.adoptStopped` keeps its public entry and its exact lock
  position and behavior by delegating to one shared transaction with an acquire
  closure. A package-only overload accepts the caller's owned lock and refuses a
  foreign directory/namespace, then requires the original descriptor/path
  identity; it never opens a second descriptor, so flock does not conflict with
  itself. Registration evidence is still checked before and, under the lock,
  before a new durable row; all schema, sentinel, archive, import, phase and
  trust checks are unchanged, and partial rows remain recoverable.
- The owned controller path does not re-run inspection as an unlocked-ready
  assumption: `adoptionState()` correctly still sees its own lock as
  `waitingForSafeStop`, so the owned operation proceeds on the borrowed proof and
  derives `.adopted` from the durable row after the transaction. Unlocked
  `inspect` semantics are untouched.
- The busy path now catches exactly `TerminalHostError.stillRunning` and shows
  `The legacy Host still has running terminals. End them, then try again.` /
  `旧版 Host 中还有运行中的终端，请结束后重试。` (new `Strings.hostLegacyHostStillRunning`
  plus both `.strings` entries). Other errors keep their previous mapping.
- The `reconnectCannotEnsureBetweenLockReleaseAndUnregistration` control was
  updated for the new contract: after validation the source is `.held` (owned by
  the action) rather than passively `.available`, and the earlier reconnect is
  still refused by the fence.

### Focused GREEN

The product source tree was `4d91b8e63b734040fdf25c779950e63c53312528` (seven
files differ from the RED tree; six product/resource files plus the one test file).
It was archived (`source.tar`, sha256
`90d09aa0d8f65dc76a05a4fa6f5f5fa217684f2fec9c57145894a91f8aca1020`), extracted
into a new task-owned copy, verified by `git write-tree` as a real Git tree with no
commit, and tested with the same command and isolation as RED (native opt-ins
unset, quiet names, own `.build`/cache). Exit 0, `23 tests in 1 suite passed`
(each `✔ Test …` line for the declared tests and their expanded cases), 0 issues,
0 skipped. Log:
`muxhaven-adoption-last-fix.tPrPES/green.log`, sha256
`bd4376c0e1bb8b718172cb2ab8a28c70a8cbadcb8df99665c9180b3a95770f47`.

That same product tree was archived again after this documentation text was
drafted (`final.tar`, sha256
`a3d0704f5b5d9844876790572fa7e78efb3d7320a4baeb9c49fd7f27014e6eb3`; tree
`e63330de368bfff174fa2a9f09359bfebab7fe35` also contained an earlier draft of
this section). It was re-extracted into a fresh task-owned copy, verified by
`git write-tree`, and the same focused command ran again: exit 0,
`23 tests in 1 suite passed`, 0 issues, 0 skipped
(`muxhaven-adoption-last-fix.3SShpo/green-final.log`, sha256
`8f0648aa92961266c9a549ae279cbcacf2c056f90a51dfe9b128273b1af1a154`).

The then-staged tree including this draft was archived, re-extracted and re-run
twice more while the owned-path blocked-source handling was finalized:
`muxhaven-adoption-last-fix.65AnLR/green-staged.log` (sha256
`578e816d657b6c152ca96fd4576020135f94eb2dfe5975b3ea4bf3f6854e1d45`; tree
`675550997014506fb3759cb2ccea3e81bab430d2`) and the final product tree
`7c1fe2e28ae823ddeb08115f3fe3e13aeca9b879`
(`muxhaven-adoption-last-fix.MJXVeK/green-staged.log`, sha256
`f166eb6f6841dd67cb456f734c90920f6175ba8f4da6ac1019a0806a62b33855`, 33396 bytes),
each exit 0 with `23 tests in 1 suite passed`, 0 issues, 0 skipped,
`git write-tree` matching the archived tree exactly and no commit.
The same extracted copy also ran the package control suite under the same
isolation, `--filter LegacyHostAdoptionTests`: exit 0, `22 tests in 1 suite
passed`, 0 issues, and the pre-existing actual-old-binary case skipped only
because `MUXHAVEN_LEGACY_HOST_FIXTURE` is unset (not claimed executed)
(`muxhaven-adoption-last-fix.MJXVeK/host-package.log`, sha256
`ae2345d1ccb6816234cf594a0c3189339ffe71cb28900b7555a4776d6928d480`).
Only report wording changed afterwards: the staged product and test bytes are
identical to that final tested tree `7c1fe2e…`, so every shipped byte was tested.
The parent's own `git write-tree` of the final index records the exact staged tree.

All previous controls stayed green, including stop-acknowledgement-is-not-exit,
busy refusal without unregistration or PTY end, unregister failure,
`requiresApproval`, validation failure, cancellation, and the durable-phase lock
hold already proven before the fix.

### Evidence paths and limits

The preserved RED receipt is at the task-owned temp parent reported to the parent;
its `red.log` still has sha256
`e79a176718a0bf7538f896e8276bfdb8f1b1510306e4c73421b69bb835f012ed` (41595 bytes,
mtime `2026-11-08 19:27:22`) and its `src` still derives tree
`914670686bf1c803300d8d3ada7481410ffed4f1`; it was not reused as a build
directory. The focused GREEN and package-control logs belong to four task-owned
parents under the same M5 temp directory: `muxhaven-adoption-last-fix.tPrPES`,
`muxhaven-adoption-last-fix.3SShpo`, `muxhaven-adoption-last-fix.65AnLR` and
`muxhaven-adoption-last-fix.MJXVeK`. The first three are superseded; the last is
the tested staged tree `7c1fe2e…`.

Localization tables pass `plutil -lint`; no plist packaging run occurred. No real
`SMAppService` register/unregister/status, launchctl, native fixture, real old
v0.1.15 binary, App, Host, signing, install, capture, provider or global harness
action happened; the v0.1.15 `socketExists`/exit contract is source-level only.
No full three final commands, independent review, commit or push were performed;
the mandatory real-`codex` global test repair stays deferred to step 7.

## Final held-lock validation and cleared re-review (2026-11-08)

This documentation-only append records the completed final validation and the
last independent re-review of the staged candidate. It supersedes only the
closing execution status of the preceding fix-round section; that section's
TDD, source, focused GREEN and limits, and every earlier SSH-blocked,
deviation-accepted, first-review-stop and compliance-pending section remain
unchanged history. It starts no source fix, fix round, product check, build,
SSH, native, GUI or packaging action, and states no design, specification or
plan requirement.

### Candidate, environment and isolation

The candidate was the 10-path staged tree
`5ec9193abfbf4d2faf027548aab2e0a5e8cddfab`, archived as a tar with sha256
`21478616d8f7a3c55a1108b657059fc0e4882876a1f1fda4108d2bf71ab5b47e`. The
archive captured that tree including this report as it stood before this
append; the appended text is documentation only and was not re-tested. Each
gate extracted a fresh copy into `$P/gateN/src`, checked it as a real Git tree,
and used its own cache and fresh `src/.build`. Each gate's source was a real Git
tree equal to the candidate tree; the per-gate ephemeral identities (gate 1
HEAD `2b311de6301593abeea22fe62121584a9cf564f9`, gate 2 snapshot
`2572c5309cd6318da5b6402fcd0f3c75a1a05f65`, gate 3 snapshot
`5ce256a842b8035a20d6ec2ad779b889276be7cc`) are scaffolding, not a branch or
product commit. `$P` is the normalized basename
`muxhaven-adoption-last-final.iGSo3s`; no machine-private absolute path is
recorded.

The M5 agent account (UID 502) ran macOS 26.7.2 build 25G332 on arm64 with
Swift 6.4.2 and Xcode 27.2 build 27B52. `MUXHAVEN_NATIVE_SIGNING_TESTS`,
`MUXHAVEN_LEGACY_HOST_FIXTURE` and `MUXHAVEN_NATIVE_RECOVERY_FIXTURE` were unset.
One healthy SSH session completed with exit 0 and no SSHD drop. Quiet was `yes`
before each gate; after each, the source was clean and the SwiftTerm pin stayed
`37cc25eeb8f3a06a86b2f13179d3c570d61cf478`. All three full commands ran exactly
once, serially, with the shared prefix `env -u
MUXHAVEN_NATIVE_SIGNING_TESTS -u MUXHAVEN_LEGACY_HOST_FIXTURE -u
MUXHAVEN_NATIVE_RECOVERY_FIXTURE xcrun swift`, own `--scratch-path`
`src/.build`, own `--cache-path` and `--manifest-cache local`; there was no
filter, no `--no-parallel`, no new skip and no failed-command retry.

The root task ran the commands directly through that one session and read their
actual stdout, stderr and metadata; the results below are not subagent
assertions and were not re-run for this append. Logs are
`$P/gateN/gate.log`, metadata `$P/gateN/gate.meta`.

### Final commands

1. `swift test`: exit 0, 09:39:47-09:44:17 UTC, 270 s; gate 1 ephemeral HEAD
   `2b311de6301593abeea22fe62121584a9cf564f9`.
2. `swift build`: exit 0, 09:44:18-09:46:52 UTC, 154 s, `Build complete 12.65 s`;
   gate 2 snapshot commit `2572c5309cd6318da5b6402fcd0f3c75a1a05f65`.
3. `swift build --product MuxHavenMac`: exit 0, 09:46:52-09:52:02 UTC, 310 s,
   `Build complete 12.93 s`; gate 3 snapshot commit
   `5ce256a842b8035a20d6ec2ad779b889276be7cc`.

Each gate's tree was the candidate tree, and no source changed between or after
the gates.

### Counts, skips and limits

Unique declared totals were Mac 449 tests in 44 suites, Ingress 38 in 7, Host
1111 in 95 and Core 171 in 30: 1769 declared, 18 skipped, 0 failures. The
internal budget measurement child (1 test) is not another unique test and does
not change the total. All 23 Mac `HostLegacyAdoptionTests` passed inside the
full suite; the package `LegacyHostAdoptionTests` contribute coverage as part of
that same full-suite run, and no separate filtered package run was made. The 18
skips are the 14 native-signing gates, the actual-old-binary sentinel
`sentinelBlocksAnActualLegacyBinary`, and
`nativeResumeAndConfigSurviveHostLoss`,
`childWaitDoesNotBlockCooperativeProgress` and
`runningLookupDoesNotBlockCooperativeProgress`.

Existing warnings were observed as warnings, not errors; no zero-warning
claim is made. The three exit-0 commands establish the Swift
package suite, a package build and the Mac product build for the candidate
only. They do not establish native, physical, GUI, service-management,
provider, Archive or signing acceptance. The v0.1.15 `socketExists`/exit
contract is source-level; no real old v0.1.15 binary ran, and the sentinel
remains skipped, not executed.

### Cleared re-review

The final independent re-review is the same reviewer session
`ses_e46236137ffeO8WWNa4xxOlHes`. It read tree
`5ec9193abfbf4d2faf027548aab2e0a5e8cddfab` against the prior tree
`8d39649386393d103536c42dd9863cb0de99b65a` read-only, made no code, report or
test edit, and ran no native action. Root verified that the candidate differs
from `8d39649` in exactly seven fix paths plus this report: `AppModel+HostUpgrades.swift`,
`HostLifecycleController.swift`, `en.lproj/Localizable.strings`,
`zh-Hans.lproj/Localizable.strings`, `Strings.swift`,
`LegacyHostAdoption.swift` and `HostLegacyAdoptionTests.swift`. By contrast
`BackgroundHostService.swift` and `HostRuntimeSettings.swift` are unchanged,
and the reviewed tree stayed unchanged afterwards. Root independently read the
critical source and confirmed the tree was unchanged after that review.
Verdict: no material finding and no fix-induced regression.

**P1 is resolved.** `HostLifecycleController` 161-202 owns one flock acquired
after the positive actual-exit wait and before `validateBundle`, and holds it
through unregistration and the entire adoption. A `defer` with strong lifetime
across all awaits releases it on success, error, approval and cancellation; the
actor does not store the object. In `LegacyHostAdoption`, the package borrow
path 165-179 matches directory, namespace and the original filesystem identity
and never acquires a second descriptor; registration evidence is checked at
195-197 before the lock and, for phases that can create or extend a row,
rechecked at 211-217 under it before the first durable row at 233-238.
Ordinary `inspect` keeps its strict preconditions; the owned controller path
245-261 does not wait on its own lock and derives committed completion from the
durable row. Cross-GUI, if another Host wins the first acquire the attempt
fails before unregistration; while the lock is held, the legacy service
entry's own ownership attempt returns on `socketExists` without opening the
catalogue or creating a PTY; a re-registration race either refuses before a
NEW row or is blocked by the held lock. Existing recoverable partial durable
phases are unchanged and there is no whole-operation rollback. The real-flock
unit controls at `HostLegacyAdoptionTests.swift` 1517-1691 use a second
descriptor at validation, unregistration and across the durable phases, and
cover all four release outcomes; they satisfy the user-accepted proof and are
not native GUI execution.

**P2 is resolved.** `AppModel+HostUpgrades.swift` 220-224 catches
`stillRunning` and sets `Strings.swift` 354-355; `HostRuntimeSettings.swift`
196-198 displays the actual copy
`The legacy Host still has running terminals. End them, then try again.` and
`旧版 Host 中还有运行中的终端，请结束后重试。`
(`en.lproj/Localizable.strings:328`,
`zh-Hans.lproj/Localizable.strings:470`). The tests assert that concrete copy,
not only a non-nil problem. Other errors keep their previous generic mapping.

### Disposition and stop state

Automated bugfix qualification is clear for the staged candidate: the three
full commands exited 0 and the last re-review found no material finding. The
user-authorized exact subject
`fix(host): stop and unregister idle legacy Host before adoption` and an
ordinary push are available only after the parent verifies this
documentation-only delta. This append performs neither; no commit or push
occurred in this pass, the commit SHA does not yet exist, and the handoff will
report it rather than this report being edited afterwards. HEAD remains
`52c1cac4836361bb8dac1d3ccf7df42d89983214`; Task 12 steps 1-3 remain accepted
there. The forthcoming feature commit includes the initial adoption
implementation and the last P1/P2 fix history.

Whole-branch Task 12 step 7 remains future work after an approved native
acceptance and still has to fix the real global `codex` lookup test in
`retiredOriginalHarnessRecoversFreshOnCapableActiveHost`; that is unchanged and
not optional. This re-review was bounded to the adoption fix, not a
whole-branch review. Native fixture preparation, inventory and execution remain
denied. No GUI, `SMAppService` register/unregister/status, `launchctl`,
provider, physical, Archive, signing, install, capture, release, PR, `main`,
global-harness or personal Host action occurred. The untracked 2026-11-05
diagnostic documents and the untracked native acceptance proposal remain
unchanged and unapproved. The next pause is explicit user preparation
authorization; it is not executed here.

Before this append the index tree was
`5ec9193abfbf4d2faf027548aab2e0a5e8cddfab` with its 10 staged paths. Only this
report was edited and staged afterwards, so the other nine staged blobs remain
identical to the candidate, the five untracked documents remain untouched and
unstaged, and HEAD is still `52c1cac4836361bb8dac1d3ccf7df42d89983214`. A
report-scoped whitespace check was the only check for the documentation delta;
no final command or full check was re-run.

## Task 12 step 5 closure

Prepared artifacts, native skip and current limits (recorded 2026-11-10).

This documentation-only append records the current disposition of Task 12 step 5.
It does not rerun any build, test or runtime check, approve the remaining review
findings, or turn any recorded or native result into a new pass.

- **Prepared A/B/C artifacts (static, as recorded):** A and B Host build keys
  differ; the UI-only desktop C carries B's key. Ad-hoc signing and the
  development namespace (`org.muxhaven.local.app.development`) are consistent
  across the prepared A/B/C desktop and support trees. The parent session's
  independent post-move checks on mac-m5 were relayed as accepted by the user
  on 2026-11-10; this report does not re-verify them.
- **Step 0 process:** execution compliance remains **fail**. The four preflight
  failures were user-classified verifier assertion bugs: HOME `0750` was valid
  (only newly created directories required `0700`), the recipe required a
  detached HEAD, and the two count expectations were wrong. Execution continued
  after those failures without authorization, which violated the first-failure
  stop rule. The user accepted the already-migrated state, not a retroactive
  process pass; the recorded static artifact result stays historical recorded
  evidence and is not native acceptance.
- **Native acceptance skipped:** the user decided on 2026-11-10 to skip all
  remaining native acceptance. Every native row and subitem, N0–N13, including
  `native_desktop`, `physical_keyboard`, `notification` and the OpenCode/native-tab
  items, is `notRun` with the shared exact reason
  `Skipped by user decision on 2026-11-10.` Formerly blocked native items (N0 old
  executable/sentinel, N1 OpenCode, N7 restore and the N8 native-tab subitem) close
  as `notRun`, not `blocked`; no current native `pass` or `blocked` remains.
  The remote `$RUN/native-results.json` is frozen and was neither read nor written;
  the disposition is recorded locally only, and no claim is made that the remote
  JSON matrix was updated. Entity `$RUN`, the old blocked root and related files
  remain untouched and uncleaned.
- **Accepted automated history:** the previously accepted b1 result — 1769 declared
  tests, 18 skipped, 0 failed — remains history only and was not rerun. Automated
  history and the earlier historical provider/PTY acceptance stay separate from
  this branch's native A/B; they are not native evidence for this branch and are
  not reinterpreted as never having passed. This branch's native A/B itself was
  not executed.
- **Release limits:** Native A/B acceptance not run (skipped by user decision on 2026-11-10); Developer ID signing and notarization not run.
  Local ad-hoc builds and static or packaging checks are neither release evidence
  nor a true-hardware native A/B proof. These automated tests did not physically
  verify native behavior, Developer ID signing or notarization.
- **Whole-branch findings:** five material whole-branch findings were reported.
  The storage-path preference-root finding (C) is fixed and validated: its focused
  RED produced one failing test with two issues, then the early-return
  implementation produced GREEN with one test, zero skipped and zero failing, with
  unchanged assertions. A `--storage-path` now roots launch preferences alongside
  the catalogue, no-override canonical behavior is preserved, and no protocol,
  wire or ownership contract changed; the user accepted this regression coverage
  and the observed absence of application-support growth. The other four findings
  remain unresolved and are not recorded as resolved; no fix, rerun or acceptance
  is claimed for them.

### Full Swift run outcomes

Three full `swift test` runs were recorded on this branch. No code, test,
assertion, expected value, deadline, parallelism or fixture change occurred
between the three runs; the preference-root C implementation and its focused
GREEN were already present and unchanged across all three runs.

| Run | Exit | Outcome |
| --- | --- | --- |
| 1 | 1 | Host target aborted by `EXC_GUARD` / `GUARD_TYPE_FD` / `DUP` while `ManagedHostPolicyTests.evictionBeforeInitialManagedRouteStillCommitsAndEnds` was executing. Host target aborted; full-suite counts incomplete. |
| 2 | 1 | 1770 declared, 1747 passed, 18 skipped, 5 failed (5 issues). |
| 3 | 0 | 1770 declared, 1752 executed and passed, 18 skipped, 0 failed, 0 issues; all four target summaries pass (Mac 450: 436 pass, 14 skip; Ingress 38 pass; Host 1111: 1107 pass, 4 skip; Core 171 pass), 225.348 s. |

Run 1's crash is the known existing PTY issue. `HostedTerminal.State.init` reads
SwiftTerm's process child file descriptor and then calls
`fcntl(F_DUPFD_CLOEXEC)`. An immediate child exit can close the original
descriptor in the pipeline after the read but before the duplicate; its number can
then be reused by a guarded descriptor, and the duplicate raises `EXC_GUARD`. The
user independently reviewed this root cause: it is
**pre-existing on main, not fixed in this branch** (`main` commit `19eb2044b`),
the branch's new quick-exit fixtures increased its probability, upstream provides
no duplicate-under-lock API, and PTY ownership requires a separate design. No fix
is attempted here and no new design is proposed. Run 1 has no clean full-suite
count; the aborted target is not a clean pass.

Run 2's five failing tests were
`OpenCodeServiceProcessTests.readyRequiresAuthenticatedExactVersion`,
`OpenCodeServiceProcessTests.stdinEOFEndsOwnedService`,
`OpenCodeServiceProcessTests.outputFloodDoesNotBlockOrGrowRetention`,
`OpenCodeServiceProcessTests.unrelatedExecCannotInheritLeaseWriter` and
`OpenCodeServiceCleanupTests.interruptIDIsOneEncodedPathComponent`. The Python
fake service takes about 1.3 s to start even when idle; under full-suite
parallel load its startup can exceed the existing 5 s readiness deadline. The
user's independent isolated run of those two suites passed all 14 tests and
classified the failures as test timing, not a product regression. They were not
rerun by this report, and the third pass does not erase the failures. No deadline
or test-parallelism change was made. Run 2's directory-leak validation completed
at 2683 → 2683, +0; the user accepted that isolation-fix verification.

Run 3 passed, but it does not erase the earlier failures. The recorded evidence
is three full Swift runs, not completion of the eight-gate sequence. Separate
focused host build and documentation-scoped checks were performed; the remaining
full gates and unresolved findings await user confirmation. The third result
does not replace the first two. Task 12 step 7 full acceptance is not claimed
until the user confirms the other fixes and later full gates.

No build, test, runtime, SSH, GUI, service, signing, notarization, install,
capture or cleanup action was performed for this documentation update. No source
file or other report section was edited by it, and no commit or push occurred.

## Task 12 five-fix completion and later full-run diagnostics, 2026-11-11

This documentation-only append records later completed work and diagnostics in
chronology. Earlier sections remain the historical record of their dates and
claims; the only correction to an earlier row is the run 3 target-label typo
above (`Mac 450: 436 pass, 14 skip; Core 171 pass`), with totals, dates and
counts unchanged. `$P` below means the approved temporary evidence root; only
relative handles are recorded.

### Five completed findings

The findings keep their original report numbers. All five are **IMPLEMENTED and
INDEPENDENTLY SOURCE-REVIEW RESOLVED relative to b1**, but that is not
whole-branch acceptance, native acceptance or release evidence. The earlier
storage-path finding C remains prior fixed and accepted history; this append
does not recount or clean up its application-support evidence.

1. **Background Host subscription handover (finding 1).** On legacy adoption,
   the background Host switches subscribers to the managed Host. The old
   subscription is cancelled; late publications from the old Host are ignored;
   no PTY is ended by the handover.
2. **Admitted-only recovery preservation (finding 2).** Recovery-harness
   preservation applies only to an admitted source end. The first independent
   review found a leak of the Host-wide mutation fence across terminals: the
   projection inferred admitted shutdown from that fence. The second fix removed
   that inference and carries the exact, owner-qualified HostedTerminal snapshot.
   The final re-review resolved the finding with four passing regressions:
   ordinary exit, two-terminal interleaving, rejection of a stale end before
   permit arming, and the admitted-shutdown context/receipt. No wire, RPC or
   ownership contract changed.
4. **Imported-shell preference (finding 4).** The import path applies
   `launchPreferences.shellIntegration` before creating the imported shell, so a
   disabled integration preference is honored; the ordinary preference behavior
   is unchanged.
5. **Dependency-injected harness lookup (finding 5).** The injected lookup is
   propagated through the actual coordinators. The tests no longer depend on a
   real global `codex` binary or on the ambient `PATH`.
6. **Outdated-Host localization (finding 6).** Old-Host raw localization keys and
   their wire matching are preserved. App-owned new English problem keys and one
   real English guidance key are composed through `Strings`, with consistent
   English and Simplified Chinese values, including Settings. The protected
   `terminalWordOnlyWhereTheKeySaysTerminal` test is unchanged. Only the
   specifically authorized old-copy assertions in `AttentionSummaryTests`,
   `resource-check.swift` and the Git review key list changed. The reviewer's
   Chinese-Settings P2 and weakened-resource-check P2 were fixed, complete
   Chinese exact equality was restored, and the 15-test focused pass was
   reviewed and resolved.

### Focused evidence for the first five-fix set

In `$P/task12-five-fixes.giI2YDRv`:

- Finding 1: `finding1-red.log` failed one test with 6 issues;
  `finding1-red2.log` failed one test with 77 issues; `finding1-green.log`
  passed one test in one suite. The `finding1-*-compile.log` files are ordinary
  compiler iterations, not RED runs or violations, and are not expanded here.
- Finding 2: `finding2-red.log` failed one test with one issue;
  `finding2-green.log` passed one test; `finding2-prior-regression.log` passed
  `expectedHarnessShutdownDoesNotInvalidateAdmittedSourceEnd`.
- Finding 4: `finding4-red.log` failed one test with one issue;
  `finding4-green.log` passed one test; `finding4-ordinary-pref.log` passed
  `newLaunchReadsUpdatedPreferenceWithoutRestartingHost`.
- Finding 5: `finding5-red.log` failed one test with one issue;
  `finding5-green.log` passed one test; `finding5-existing-green.log` passed
  `retiredOriginalHarnessRecoversFreshOnCapableActiveHost`.
- Finding 6: the older partial logs record `finding6-red.log` failing one test
  with 36 issues; `finding6-localization-suite.log` recording a failed run with
  16 declared tests in 3 suites and 8 issues; and `finding6-loc-red2.log`
  recording a failed run with 6 declared tests and 13 issues. These run-level
  counts record declared tests and issues; they do not mean that all 16 or all 6
  individual tests failed. `finding6-green.log` passed one test. These runs had
  different scopes and the minute-level order between them is not established.

`evidence.json` lists only findings 1 and 2; `progress.json` is stale and not
authoritative. Most commands in this bundle did not record an exit code, so
zero must not be inferred for them; the complete pass summaries above are valid
focused outcomes.

### Finding 2 second review and finding 6 follow-up

In `$P/task12-finding2-review.vt7ERmqt`, the initial `red.log` trial passed 2 of
2 tests and is not a valid RED because the v2 fixture's ephemeral descriptors
prevented the intended attribution. The matching v1 fixture produced valid RED
in `red-v1.log`: 2 failed tests, 10 issues, exit 1. `green.log` then passed 4
tests, exit 0: both new regressions plus the ordinary-exit and admitted-shutdown
regressions. Outside the two scoped files, 27 baseline files were byte-identical,
and 81 existing test bodies were unchanged.

In `$P/task12-finding6.2g8lw08n`, RED recorded 15 tests with 12 issues, exit 1;
GREEN recorded 15 tests, exit 0; the final and final2 GREEN runs also recorded
15 tests, exit 0. The run and focused copies are the same executions and are not
double-counted. A later independent review resolved two P2 items. The later
focused pair in `$P/task12-finding6-review.r3nv8wut` recorded
RED 15 tests with one Chinese-Settings issue, exit 1, followed by GREEN 15 tests,
exit 0; complete Chinese exact equality was restored.

### Fourth full Swift run on the later fix set

The full-run history remains: accepted b1 history at 1769 declared, 18 skipped,
0 failed; run 1 aborted by `EXC_GUARD` with incomplete counts; run 2 at 1770
declared, 1747 passed, 18 skipped, 5 failed; run 3 at 1770 declared, 1752
passed, 18 skipped, 0 failed. The latest result is a **separate single fourth
full run on the later fix set, not a retry of any of those runs**.

In `$P/task12-final-gates.NYDDgEfe`, one plain `swift test` ran for
607.318 s and exited 1. The actual log records 1777 declared, 1749 passed, 17
skipped, 11 failed, 42 issues: Mac 453 (439 pass, 14 skip), Ingress 38 pass,
Host 1115 (1101 pass, 3 skip, 11 fail, 42 issues), Core 171 pass.

The adjacent JSON metadata says 1750 passed and 16 skipped. That is a minor
parser undercount: it counted `skipped:` lines but missed the bare `skipped.`
line at log line 3412, `runningLookupDoesNotBlockCooperativeProgress`. The parent
and explore sessions independently verified 17 skips from the log. The historical
JSON is preserved unedited; the actual log counts and this correction are the
report's authority.

The 11 failures are four `OpenCodeServiceProcessTests` `.startupTimedOut`
failures, one `OpenCodeServiceCleanupTests` `.unavailable`, one
`PTYTerminationTests` `.deadline`, one `OpenCodeTabsAdmissionTests` await
condition, two `RepositoryServiceTests` `.timedOut`, one
`WorktreeLaunchIntegrationTests` missing ready file, and
`HostUpgradeRPCTests.importedShellRespectsDisabledShellIntegrationPreference`
with empty probe text. The additional 31 unnamed alias-cleanup issues are not
31 proven leaks. The `Build complete (1.59s)` line was part of the test command,
not a standalone build gate.

The mixed failure set allowed no retry; no other seven gates were executed. HEAD
remains `b1d045f9f03d9f67af3dfc5e9f275177e8419c1a` with the fix set uncommitted,
and no push occurred. The full suite is not claimed as passed now.

### Subsequent test diagnostics

**Shell fixture isolation.** `$P/task12-test-isolation.EWbl1N8N/shell-focused.log`
passed 1 test with actual exit 0. The later `shell-fixture2-focused.log` also
passed 1 test with actual exit 0 and is the latest execution; both executions
are retained. Isolation is test-only: a private `HOME`, `ZDOTDIR`, `XDG`
directories and `PATH`, an explicit `/bin/sh` probe, a started marker and an
atomic result file. The original exact-unset assertion and the 5 s/10 ms
deadlines are unchanged. The parent full-gate observation of empty probe text
was not rerun, and no product-bug claim follows from this test isolation.

**FD cleanup relocation.** `fd-focused.log` passed 3 tests with actual exit 0;
`fd-focused-final.log` passed 3 tests with actual exit 0; current
`fd-focused-final2.log` passed 3 tests, actual exit 0, with target hash
`67b239c6381dd56c818904776e926e44348ccbd810029279bf73a8dcb07814d4`.
The brief asked for one validation; three focused runs of the same filter were
actually made after two fidelity/is-clean changes. This is an explicit
deviation, not three independent acceptance passes. `fd-backup-focused.log`
was not run and has no exit or count. Structured cleanup was observed, and the
cleanup evidence asserted in the original test task was then confirmed: the
anti-cancellation, owner and PTY conditions, the expected aliases
`[verificationMaster]` and `[lockFD]`, close and error results, and numeric
budgets are unchanged. That confirmation covers those asserted cleanup
conditions, not verification of the original task itself. The no-leak print is
conditional on measured cleanliness. Independent review found no P1/P2.

Critical caveat: `Task.detached` alone does not establish the lost Swift Testing
cleanup attribution. The 31 original anonymous issues remain unexplained and
are not proven to be a leak; a focused pass does not disprove contamination or
competition. The main `19eb2044b` child-file-descriptor read-to-duplicate
`EXC_GUARD` race is pre-existing, belongs to separate PTY ownership design, and
is explicitly deferred and not fixed here.

### Boundary and acceptance limits

Stage diagnostics remain **work in progress**; no comparison is claimed yet.
Only one low and one controlled stage-diagnostic step are authorized next, after
review/freeze, and they are not gates. No resource-admission/serialization
policy, product deadline, assertion weakening or formal gate-command change has
been approved.

Native A/B items N0-N13 are all `notRun` by the user's decision on 2026-11-10;
Developer ID signing and notarization were not run. The remote `$RUN` and the
old blocked root remain frozen and untouched. These limits are preserved.

This append edited only this report. It did not edit, stage or delete source or
test files, did not claim the other implementer's stage-diagnostics result, and
performed no test, build, staging, commit or push. A report-scoped
`git diff --check` exited 0 after the edit.

## Task 12 test-diagnostic final authorized disposition, 2026-11-11

This documentation-only final append records the completed authorized test-diagnostic
disposition. It supersedes the preceding dated section's "Stage diagnostics remain
**work in progress**; no comparison is claimed yet" status and its pending next-step
authorization for one LOW and one CONTROLLED stage-diagnostic run. That section and
every earlier section remain retained history; all earlier rows, limits and non-claims
are otherwise unchanged. `$P` retains its earlier meaning; all handles below are relative
to `$P`.

### Scope and instrumentation

The completed diagnostic change is eight test-support files: seven modified test files
plus new `Packages/MuxHavenHost/Tests/MuxHavenHostTests/Support/TestStageTrace.swift`.
The fixture carries a separate `FAKE_STAGES` diagnostic channel and test-only monotonic
markers; original `FAKE_EVENTS` semantics are unchanged and the precise equality cases
that use it remain included.

- `PTYTerminationTests`: phase labels/elapsed values for shell-ready preparation,
  foreground process group, ending and cleanup; 700 ms/3 s/5 s budgets unchanged.
- `OpenCodeTabsAdmissionTests`: condition labels for title, activity, controls and
  external waits plus restore milestones; 3 s/5 ms polling and receipt/fence behavior
  unchanged.
- `RepositoryServiceTests`: caller-visible fixture, snapshot and diff timings only; runner
  queue admission and spawn remain unobservable because no safe existing boundary exposes
  them.
- `WorktreeLaunchIntegrationTests`: checkout-ready/release existence and the formerly
  discarded `mutationResult` on error and non-refused paths; the normal expected refused
  path stays verified by the original `mutation.value.path`/worktree-list asserts, with no
  `mutation:completed` marker printed there.
- Every existing assertion, expected value, deadline, poll interval, concurrency rule and
  cleanup order is preserved. No product protocol, wire message, capability or ownership
  contract changed. Independent review found no P1/P2; review/explore logs were read-only
  and produced no additional runs.

### Focused validation and compile iteration

- `task12-stage-diagnostics.cEx2p0b2/focused-stage-diagnostics.log` is one focused
  execution: exit 0 (also `focused-stage-diagnostics.exit`), 54 tests in 8 suites passed
  in 17.065 s, no issues. Exact event tests
  `v3PreparationFinishesBeforeSlowServiceReadiness`,
  `launchCancellationCannotEndAnotherClient` and
  `concurrentAndCancelledShutdownCallersJoinTheOwnedChild` all passed.
- `compile.log` recorded `Build complete 13.05 s`; `compile-final.log` recorded
  `Build complete 7.02 s`. The latter file's metadata says exit 0, but that is not an
  independent exit artifact. The focused log's 1.30 s build prelude belongs to the same
  test command, not an extra test.
- These were `swift build --build-tests` compile iterations, not the formal `swift build`
  gate. `phase-result.json` also reports a 12-line synthetic fixture milestone probe; that
  claim is **metadata only**, with no independently inspectable probe log, and must not be
  cited as verified twelve-line evidence.

### Retained malformed-wrapper history

The malformed attempt remains preserved at `$P/task12-contention-pair.1q1TMke4` and is not
rewritten by this disposition.

- `swift test list --skip-build` exited 0 and listed 1777 test IDs; the local regex
  derivation selected 58 functions across 10 families (`filtered-enumeration.json`,
  `filtered-ids.txt`, `test-list.exit-code.txt`).
- Adding `--filter` to the `--list-tests` listing exited 64 before any test was proven
  started (`filtered-test-list.exit-code.txt`, `filtered-test-list.stderr.txt`).
- The intended LOW wrapper lost the quotes around the alternation and passed it through
  `/bin/sh -c`, which treated the pipes as shell separators. It exited 127 after 14.171 s
  with ten diagnostic lines and a possible partial `OpenCodeServiceProcessTests` segment
  whose execution and outcome stay unknown (`low-command.txt`, `low.log`, `low-exit.txt`,
  and the preserved old-attempt reference at
  `$P/task12-contention-pair-corrected.VRsrphDp/reference-old/old-attempt-reference.json`).
  This is **not** a valid 58-test LOW run, not a pass, and not proof that zero tests ran;
  no controlled run occurred there. Correcting this wrapper mistake was user-authorized
  and did not waive any product test condition or stop rule.

### Corrected LOW/controlled pair

Evidence is `$P/task12-contention-pair-corrected.VRsrphDp`, principally
`final-summary.json`, `low/validated-result.json`, `controlled/validated-result.json`,
the matching `stdout.log`/`stderr.log` pairs, `interleaving.json`,
`stage-comparison.json` and `final-identity.json`. There were exactly two actual
test-child invocations, each made once.

- LOW: `swift test --skip-build --no-parallel --filter '<same frozen filter>'`. Child
  exit 0; 58 functions in 10 suites passed; 0 skipped, 0 failed, 0 issues; Swift Testing
  duration 121.773 s, wall time 142.951 s.
- CONTROLLED: `swift test --skip-build --parallel --filter '<same frozen filter>'`. Child
  exit 0; 58 functions in 10 suites passed; 0 skipped, 0 failed, 0 issues; Swift Testing
  duration 19.748 s, wall time 21.914 s.
- Both logs contain 16 parameterized case events, which belong to declared functions and
  are not additional test functions beyond the 58. The single `Test run started` line is
  a run-level marker, not a 59th test. The corrected runner used Python `Popen` with an
  argument array, `shell=False`, and the 560-character filter as one argument; the
  harmless Python argv echo proves exact round-trip (`wrapper-echo-final-proof.json`).
- The initial local parser's LOW gate exit 10 and the controlled test-set false mismatch
  (74 = 58 + 16) were corrected from the same preserved child logs without a rerun; its
  synthetic parser-smoke fixture is not test execution. The original malformed attempt's
  possible partial segment remains unknown.

### Frozen identity and environment

- Both valid runs used HEAD `b1d045f9f03d9f67af3dfc5e9f275177e8419c1a` with unchanged
  657-file candidate content hash list SHA-256
  `177ab5e165edbff6676475ca2a8cb26c646b6f2f2ff8045365c93ee12a400256`, 22-file
  built-artifact manifest SHA-256
  `8b887c669bd052cd0c2f6104d05cecbc90fa1bfa44026289997b02d6b3ba5533`, and Host test
  executable SHA-256
  `92c88712250e97ec32c7f959477fdab160903742a9118010df6268ae8991a77f`. The 58 exact IDs
  and filter/environment hashes also matched. Relative manifests
  (`before-low/candidate-hashes.sha256`, `before-low/artifact-manifest.json`,
  `final-identity.json`) contain the full lists.
- Selected environment was the same in both children; `MUXHAVEN_NATIVE_SIGNING_TESTS` and
  `MUXHAVEN_LEGACY_HOST_FIXTURE` were absent in both. The new untracked
  `TestStageTrace.swift` was a build input in the freeze and was not staged. No rebuild
  occurred between the tests; two symlinks differed only in `stat`/`lstat` metadata, not
  content.
- The parent and explore sessions independently read the actual logs and confirmed the
  counts and two child invocations. No Swift-driver binary hash was recorded, so this does
  not claim that the entire toolchain was hashed. Parent toolchain queries reported Swift
  6.4, Xcode 27.1 build 27A9275 and macOS 26.7.1 build 25G241; SDK framework metadata
  reporting 27.0 is not the Xcode app version. No installed tool changed.

### Verified observations and their limits

- Controlled order shows all 10 suite starts and 22 test starts before the first test
  completion, and 30 test starts before the first suite completion. LOW order shows one
  suite and one test started before the first completion, with serialized suite order.
  These are event-order facts only, not CPU-width or system-load proof; external machine
  competition was uncontrolled and no owner action was taken.
- Both runs contain 136 stage lines and 111 distinct test/stage keys.
- Imported-shell probes report `done=true`, `started=true`, `pending=false`, `result=true`
  and `valueBytes=5`. The unchanged unset assertion passed; a literal "unset" value was
  not logged.
- Five conditional cleanup-success messages per mode carry captured descriptor
  fd/device/inode/mode; no explicit alias-count fields are printed. Exact alias
  expectations passed, but this is not proof the original anonymous issues were leaks
  or solved.
- Worktree runs observed checkout ready and release true, idle-stop still running plus
  the test pass. The normal path's absent `mutation:completed` marker is expected, not an
  assertion failure.
- Fixture listen/GET/POST markers are absent from both successful logs. They were
  unobserved, which does not prove they did not occur; Git queue admission and spawn
  remain unobservable.

### Conclusion and retained border

- Authorized diagnostic work is finished and independently reviewed. The selected 58
  tests passed in both the LOW and CONTROLLED runs only.
- Causation of the original 1777-test mixed failure and the 31 anonymous FD issues
  remains unresolved. No evidence here authorizes a resource-admission or serialization
  policy, blanket time extensions, a product fix, or the pre-existing `main` `19eb2044b`
  PTY race ownership design.
- The full formal eight gates were not resumed. The last plain full `swift test` still
  failed with 1777 declared, 1749 passed, 17 skipped, 11 failed and 42 issues, and the
  remaining seven gates did not run. There is no commit until full gates pass and the
  user authorizes it.
- Native A/B items N0-N13 remain `notRun` by the user's 2026-11-10 decision; Developer ID
  signing and notarization were not run, the frozen remote is untouched, and no install,
  GUI or provider claim is made.
- No actual test or build was run for this documentation append; only a report-scoped
  `git diff --check` was performed.

## Task 12 resumed formal gate results, 2026-11-11

Documentation-only append for the user-restored formal eight-gate authorization.
As current status, it supersedes the earlier "full formal eight gates were not
resumed" and "last full run failed" statements without rewriting any earlier
row. All eight formal commands now have an actual recorded exit 0: gates 1-7
each ran once and passed, and gate 8 (`git diff --check`) ran once with exit 0.
This documentation-only correction follows that gate 8 run; the parent's separate
final same-command recheck after this edit remains pending, so no post-correction
gate 8 pass, commit or release is claimed.

`$P` is the normalized handle for private log root
`task12-resumed-gates.71tnE46V`; evidence handles are relative to `$P`, with no
absolute path or raw log content.

### Frozen identity and environment

- HEAD `b1d045f9f03d9f67af3dfc5e9f275177e8419c1a` on
  `feat/host-upgrades-tasks-2-11`. The 401-file candidate list (source, tests,
  resources, package manifests; 5,761,918 bytes) SHA-256
  `196fa5d7dac0ca50655f052ea169fdf3b7ef6ad65453f010ca0de0aa371ae7fc` was
  unchanged before and after gates 1-7; each of those gates' recorded state or
  ledger also rechecked branch, HEAD, modified/untracked paths and the candidate.
  The whole-worktree content hash excluding generated builds
  (`f964a64bd0a069a2babd75c8693d0cf1709243a557eb87ae08f65c735e72f749`; 4,117
  files, 295,421,522 bytes) was identical around gate 1. The report's 401-file
  count and 5,761,918 bytes are correct; an earlier prompt dropped the leading
  `5` only, which was not a candidate change. The inventory stayed 32 modified
  tracked and 7 untracked paths: new
  `Packages/MuxHavenHost/Tests/MuxHavenHostTests/Support/TestStageTrace.swift`,
  a build input that was not staged, plus six draft plans/specs/report.
- Toolchain: Swift 6.4, Xcode 27.1 build 27A9275, macOS 26.7.1 build 25G241.
  Gate 1 inherited the environment with only `MUXHAVEN_NATIVE_SIGNING_TESTS` and
  `MUXHAVEN_LEGACY_HOST_FIXTURE` unset, as before; no flag, hidden timing or
  test skip changed. No source, test or package file changed during the runs.

### Gate 1 - new full run 5

One attempt, no retry: plain argv `["swift", "test"]` via Python `Popen` with
`shell=False`, no filter, `--parallel` or `--skip-build`. Actual exit 0,
2026-11-11T10:05:57.938Z-10:10:19.998Z, elapsed 262.059812 s. Evidence:
`$P/gate1-state.json`, `$P/gate1-summary.json` and
`$P/gate1-swift-test-attempt1.log` (SHA-256
`5edeae7ff0a0143d10f15add3db197f1f20bdafa3bb24791d3bb9e8ee92f2329`).

| Target | Declared | Passed | Skipped | Suites | Duration (s) |
| --- | ---: | ---: | ---: | ---: | ---: |
| Mac | 453 | 439 | 14 | 44 | 14.587 |
| Ingress | 38 | 38 | 0 | 7 | 0.086 |
| Host | 1,115 | 1,111 | 4 | 95 | 237.959 |
| Core | 171 | 171 | 0 | 30 | 0.024 |
| **Aggregate** | **1,777** | **1,759** | **18** | **176** | **262.060 wall** |

Counting excludes the four XCTest `Executed 0 tests` headings and the nested
`BudgetIsolation` child (1 test in 1 suite, 16.122 s) with its child event;
parameterized case events belong to their declared functions, and both
`skipped:` and bare `skipped.` lines are counted. Host skips are
`sentinelBlocksAnActualLegacyBinary()`,
`nativeResumeAndConfigSurviveHostLoss()`,
`childWaitDoesNotBlockCooperativeProgress()` and
`runningLookupDoesNotBlockCooperativeProgress()`; the Mac 14 are native-signing
gates. These are retained skips, not new bypasses. Results: 0 failed, 0 issues;
stderr has 8 negative-path diagnostics from passing tests, not failures. No
`EXC_GUARD`, fake-service startup deadline or cleanup issue appeared. Parent and
`@explore` independently read the actual log and confirmed the counts.

### Gates 2-7 - one actual execution each

Each ran once, sequentially, through Python `Popen` with `shell=False` and
actual exit 0; `$P/gateN-state.json` and `$P/gate2-7-ledger.json` record the
same source identity and exit metadata. The initial local summary parser
misread Chinese duration text and clean unittest counters; those results were
corrected from the same preserved logs without another execution. Only gate 2
directly records this provenance (`summaryReparsedAtUTC`); gates 3-7 have no
such field. Their final summaries match the preserved logs, and no rerun is
evidenced, but confirmed reparse history is claimed only for gate 2.

| # | Command | Exit | Duration (s) | UTC window | Actual result / evidence |
| --- | --- | ---: | ---: | --- | --- |
| 2 | `swift build` | 0 | 5.172 | 10:40:58.327-10:41:03.499 | Build complete, 0 warnings; `$P/gate2-swift-build.log` |
| 3 | `swift build --product MuxHavenMac` | 0 | 1.616 | 10:41:28.162-10:41:29.779 | Build complete, 0 warnings; `$P/gate3-swift-build-muxhavenmac.log` |
| 4 | `node --test scripts/opencode-bridge/bridge.test.mjs` | 0 | 28.796 | 10:41:35.074-10:42:03.870 | 127 tests, 127 passed, 0 failed/skipped/cancelled; `$P/gate4-node-bridge-test.log` |
| 5 | `python3 scripts/app/test-host-build-manifest.py` | 0 | 25.612 | 10:42:14.541-10:42:40.153 | 18 tests OK, no skip; `$P/gate5-host-build-manifest.log` |
| 6 | `python3 -m unittest discover -s scripts/release/tests -v` | 0 | 30.011 | 10:42:45.373-10:43:15.383 | 153 tests OK, no skip; `$P/gate6-release-unittest.log` |
| 7 | `bash scripts/app/test-build-app.sh` | 0 | 126.343 | 10:43:22.637-10:45:28.980 | Packaging PASS; `$P/gate7-build-app.log` |

Gate 7's actual pass line: `PASS: standard release layout, immutable nested Host
runtime, relocated signatures/resources, owner Strings in both languages, icon,
metadata, hook isolation, short PATH and safe refusals`. It also printed PASS
lines for the owner Strings resolver, en (`Home`, `New shell`) and zh-Hans
(`首页`, `新建 Shell`). Only workspace-relative `build/MuxHaven.app` was
assembled; no install occurred and no guard refusal was triggered or bypassed,
and safe-refusal checks passed in isolated fixtures. This is local ad-hoc
packaging only, not Developer ID, notarization or native acceptance. The log
actually contains 12 warning lines and 0 errors; the six diagnostic locations
fall into four groups: the pre-existing macOS 26
`posix_spawn_file_actions_addchdir_np` deprecation at
`Packages/MuxHavenIngress/Sources/MuxHavenIngress/OpenCodeVersionProbe.swift:49`,
then the same deprecation at
`Packages/MuxHavenHost/Sources/MuxHavenHost/Harness/OpenCodeServiceProcess.swift:85`;
unused `accept(_:before:)` results at
`Apps/MuxHavenMac/Views/OpenCodeNativeTabStrip.swift:61` and `:81`; and
weak-capture warnings at
`Apps/MuxHavenMac/Views/SessionOrderDrop.swift:68` and
`Apps/MuxHavenMac/Views/SidebarProjectHeader.swift:93`. The 12 lines are the six
`warning:` lines above plus their six continuation lines; no other warning kind
appears. These are warnings, not failures, so the raw diagnostics are not copied
here. An earlier report draft naming only the two deprecations was incomplete.
`@explore`'s audit of gates 2-7 is now completed: each command ran once with
actual exit 0, the logged hashes and counts match the summaries, and no material
gate failure occurred.

### Gate 8 - whitespace/conflict-marker check

One attempt, no retry: argv `["git", "diff", "--check"]` via Python `Popen` with
`shell=False`, status `passed`, actual exit 0,
2026-11-11T13:18:48.879101+00:00-13:18:48.933265+00:00, elapsed 0.053479666 s,
with an empty log. Evidence is `$P/gate8-state.json` and
`$P/gate8-diff-check.log`. This run completed after gates 1-7 and before this
documentation correction; it is durable recorded state and log evidence, not a
re-execution in this step. The parent's final same-command recheck after this
correction is recorded separately and remains pending as of this edit.

### Retained history and current boundary

- The accepted b1 outcome (1,769 declared, 18 skipped, 0 failed) and all four
  prior full-run outcomes remain history: run 1 aborted by `EXC_GUARD` with
  incomplete counts; run 2 at 1770 declared, 1747 passed, 18 skipped, 5 failed;
  run 3 at 1770 declared, 1752 passed, 18 skipped, 0 failed; run 4 at 1777
  declared, 1749 passed, 17 skipped, 11 failed and 42 issues (mixed failure).
  The malformed wrapper's unknown partial segment and the corrected LOW/
  CONTROLLED pair (58 tests passed in each) also remain recorded. Run 5 rewrites
  none of them.
- Run 5 does not establish permanent parallel reliability, explain the 31
  anonymous alias-cleanup issues, or prove the original mixed failure's root
  cause. Prior failures remain. The pre-existing `main` `19eb2044b` PTY
  read-to-duplicate `EXC_GUARD` race stays unfixed and belongs to separate PTY
  ownership design.
- Boundary: all eight formal commands now have actual exit 0: gates 1-7 ran
  once each, and gate 8's recorded `git diff --check` completed before this
  documentation correction. The parent's final same-command recheck after this
  edit remains pending, so no post-correction gate 8 pass or final closure is
  claimed. A report-scoped `git diff --check` over this report exited 0 after
  the edit and is documentation validation only, not the full gate 8 command;
  no test or build was run for this correction, and no source, test, resource or
  package file changed after the gates.
- No staging, commit, push, PR or merge occurred; the conditional commit after
  all eight gates remains pending. If authorized, the new `TestStageTrace.swift`
  helper is included in the candidate but was not staged, while the six untracked
  drafts remain excluded from the commit pending parent confirmation; that is
  not this append's decision.
- Native A/B N0-N13 remain `notRun` by the user's 2026-11-10 decision; Developer
  ID signing and notarization were not run, the frozen remote is untouched, and
  no install, GUI or provider acceptance is claimed.

### Final bookkeeping boundary

The current record has all eight formal commands with actual exit 0 preceding
this bookkeeping append. The closure edit is followed by the parent's final
same-command diff check, recorded separately. This paragraph is procedural: it
does not claim that post-append recheck passed. No failure repair, test rerun,
source change or new requirement arose here; the boundaries above are unchanged.

## Final closure and authorized local commit, 2026-11-12

Final documentation-only closure. As current status, this supersedes only the
pending parent recheck and any remaining "7 of 8"/partial status above; every
earlier row, limit and non-claim stays retained history. All eight formal gates
already passed before this closure edit and were not rerun: gates 1-7 each
recorded actual exit 0, gate 8's initial `git diff --check`
(`$P/gate8-state.json`, `$P/gate8-diff-check.log`) exited 0 at
2026-11-11T13:18:48.879101Z, and the parent's separate same-command recheck
(`$P/gate8-final-state.json`, `$P/gate8-final-diff-check.log`, empty-log SHA-256
`e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855`) exited 0 at
2026-11-11T13:23:17.390915Z. No full suite, build or native check was run for
this closure.

The user authorized the retained 32 tracked changes, the new test helper
`Packages/MuxHavenHost/Tests/MuxHavenHostTests/Support/TestStageTrace.swift`
(already a built/tested input of the 401-file candidate), and one local commit.
The six untracked draft plans/specs/report stay excluded and unchanged. Source
identity remains the b1 candidate SHA-256
`196fa5d7dac0ca50655f052ea169fdf3b7ef6ad65453f010ca0de0aa371ae7fc` (401 files,
5,761,918 bytes); any unexpected product or test input difference stops the
closure. A final post-edit `git diff --check` and a staged
`git diff --cached --check` must pass before that commit and are recorded in
`$P`; no push, PR, merge or tag occurs. The resulting commit identity is
recorded in the private `$P/closure-commit-result.json` receipt and the session
report, not embedded in this document.

Boundaries unchanged: the original 1777-test mixed failure and the 31 anonymous
descriptor issues remain unexplained; run 5 does not prove permanent parallel
reliability; the pre-existing `main` `19eb2044b` PTY `EXC_GUARD` race remains
unfixed and belongs to separate PTY ownership design. Native A/B N0-N13 remain
`notRun`, Developer ID signing and notarization were not run, no install or GUI
or provider acceptance is claimed, and the frozen remote is untouched. The
packaging pass remains local ad-hoc only, warning diagnostics remain as recorded
above, and no failure repair, test rerun, source change or new requirement
arose in this closure.
