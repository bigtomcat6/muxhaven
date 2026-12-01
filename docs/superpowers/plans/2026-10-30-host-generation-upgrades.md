# Independent Host builds and gradual terminal upgrades Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Reuse unchanged Hosts across desktop updates and let changed Host builds coexist while the user ends/recreates individual terminals or explicitly updates everything.

**Architecture:** Preserve immutable Host support bundles, each with its own launchd service, catalogue and socket. A transactional Host directory controls active-build selection, record ownership and durable upgrade intent; a client facade routes existing terminal operations to their owners. Reuse native OpenCode recovery after acknowledged termination, without moving live PTYs.

**Tech Stack:** SwiftPM tools 6.2, Swift 6, Foundation, existing SQLite/SwiftTerm, macOS 26+ arm64, ServiceManagement, Python 3 and existing shell/release tooling. No new package dependency.

**Spec:** [Approved Host upgrade design](../specs/2026-10-30-host-generation-upgrades-design.md).

Status: plan prepared for review; no task has been executed. Spec approval does
not establish service-layout feasibility or authorize changing the personal Host.

## Global Constraints

- One managed Host per build and application namespace; several older builds may drain. Unchanged Host keys mean no registration, replacement or restart.
- Host build inputs include service/Core/Host/Ingress/hook/bridges, dependencies, relevant build settings, toolchain, architecture and minimum OS. Unrelated GUI/localization/docs/release numbering and repository-wide dirty changes do not change the key.
- Keep private directories **0700**, runtime files/sockets **0600**, same-UID peer checks, identity rechecks and existing payload/deadline limits. No public endpoint, root daemon, global harness edit or process adoption.
- Keep **32 live terminals across managed Hosts**. An upgrade transfers its existing capacity slot only after source-end acknowledgment; uncertain attempts keep their reservation.
- A workbench entry retains `SessionRecordID`, name/group/pin/order. Every new PTY has a new `TerminalSessionID`, launch/bridge IDs, generation-scoped attachment and control grant.
- Only the source owns its PTY and catalogue writer. No second Host opens/reconciles that catalogue. No completion, termination or lost-spawn resolution from silence, disconnection or an empty snapshot.
- Restore only supported, verified OpenCode context; a shell reopens at its recorded launch directory. Claude/Codex recovery is not implemented. Do not replay prompts/tools/jobs, invent resume arguments, or promise scrollback/drafts/native-tab-layout migration.
- OpenCode services share within a Host, not between builds. Preserve verified root/child cleanup and surviving clients; TUI exit alone does not establish server-work cleanup.
- Preserve wire **version 1** and existing capabilities. New optional lifecycle/transfer capabilities negotiate **revision 1**. Keep older attach/control behavior and reject unsupported operations before side effects.
- First adoption safely drains/stops the legacy singleton, archives/imports records and publishes a legacy schema marker with SQLite `user_version = 2147483647`. Preserve data and bundle safeguards; never force-stop the personal Host.
- English identifiers/comments/docs; user copy uses `Strings` and both `en.lproj` / `zh-Hans.lproj`. Keep Core Foundation-only, Host/Ingress free of UI, Swift 6 isolation and explicit cancellation ownership.
- Distribution ordering is numeric desktop `(major, minor, patch, build)` within a channel; keep the highest accepted tuple even for an unchanged key. No silent downgrade or fallback after candidate failure.
- Task 1's signed disposable macOS deployment gate precedes production ownership changes. Implementation/fixtures do not include installation over the user's app, release dispatch, merge, real-account actions or a machine restart.

## Review Focus

1. An old desktop re-registers its singleton after adoption: the schema marker rejects it before reconciliation/spawn, including a crash during marker publication (Task 9).
2. A desktop/Cloud build changes only whole-app provenance, signing timestamps or checkout path: reuse the same Host key and installed runtime; a new Host dependency must still change it (Tasks 2, 3, 12).
3. A second window edits a record, changes the selected OpenCode root or starts a terminal while upgrade confirmation is open: stale review cannot terminate/recreate a different target or widen End all (Tasks 5, 8, 10, 11).
4. The last terminal has exited but an ended screen is still attached, or OpenCode cleanup remains unconfirmed: retain that Host until its resources can safely retire (Tasks 6, 10).
5. A malformed/foreign runtime identity, file replacement or duplicate terminal ID appears in discovery: reject routing/cleanup authority, leaving unrelated healthy Hosts usable (Tasks 3, 4, 7).

---

## Baseline, file ownership and common verification

Planning inspected local `origin/main` at `000e026` and the design branch's older
product base `98703a6`. At execution inspect current refs and attached worktrees;
select current reviewed main containing native OpenCode tabs and shared services,
then bring only this approved spec/plan onto a focused `hao/cwt/` branch. Do not
implement against the design branch's older product base, switch another chat's
active checkout, reset user work or include its unrelated untracked documents.
Use native worktree tooling if new isolation is needed, following the applicable
worktree skill and existing user preferences. Record the actual base and baseline
test results in the acceptance report before product edits.

Aliases below expand to exact repository-relative directories; run package
commands at the root, never within these targets.

| Alias | Path and responsibility |
| --- | --- |
| Core / CoreTests | `Packages/MuxHavenCore/Sources/MuxHavenCore` / `Packages/MuxHavenCore/Tests/MuxHavenCoreTests` — immutable values |
| Host / HostTests | `Packages/MuxHavenHost/Sources/MuxHavenHost` / `Packages/MuxHavenHost/Tests/MuxHavenHostTests` — directory, owned lifecycle, RPC, routing |
| Ingress / IngressTests | `Packages/MuxHavenIngress/Sources/MuxHavenIngress` / `Packages/MuxHavenIngress/Tests/MuxHavenIngressTests` — private launch artifacts |
| Mac / MacTests | `Apps/MuxHavenMac` / `Tests/MuxHavenMacTests` — deployment/registration coordination and UI |

New focused units: Core `HostBuildIdentity.swift`, `HostLifecycle.swift`,
`HostRecordUpgrade.swift`; Host `Service/HostDirectoryStore.swift`,
`Service/ManagedHostPolicy.swift`, `Service/MultiplexedTerminalHost.swift`,
`Persistence/HostRecordUpgradeCoordinator.swift`,
`Persistence/LegacyHostAdoption.swift`; Mac `HostRuntimeDeployment.swift`,
`HostLifecycleController.swift`, `AppModel+HostUpgrades.swift` and two small views.
Core `HostServiceRegistration.swift` holds the service-action/status values shared
by the GUI and service executable; command-line parsing stays in the executable.
Keep SQLite directory queries and facade attachment routing in adjacent extension
files when needed; do not introduce a generic database or workflow framework.

Each Swift task runs its focused red/green check, then full **`swift test`** and
**`swift build`** before its commit. Mac UI/resource tasks add
**`swift build --product MuxHavenMac`** and the affected native interaction.
Packaging changes add **`bash scripts/app/test-build-app.sh`** while observing its
running-bundle guards. Release changes add
**`python3 -m unittest discover -s scripts/release/tests -v`** and affected runbook
checks. Bridge changes add **`node --test scripts/opencode-bridge/bridge.test.mjs`**.
These are required execution checks, not results claimed by this document.

Use synthetic/sanitized fixtures, private temporary storage and controlled
processes. Offline unit fakes belong at filesystem/process/RPC boundaries; test
production directory transactions and upgrade reducers. Run process-sensitive
checks serially if required by existing harness guidance. A failed baseline or
native gate remains a failure, never a reason to relax safety or kill live tasks.

## Task 1: Prove independent signed support-app registration

**Files:** Create `scripts/app/host-runtime-fixture.swift`,
`scripts/app/check-host-runtime-layout.sh`,
`docs/superpowers/reports/2026-10-30-host-generation-upgrades-acceptance.md`.

**Interfaces:** Disposable fixture main supports `register`, `status`, `unregister`
and `serve`; service mode only writes its own bounded heartbeat/identity marker,
never creates a PTY. Harness accepts `--root <private-disposable-directory>`,
`--signing-identity <existing-identity>` and `--layout legacy|versioned`; generated namespace is
`org.muxhaven.test.hostlayout.<random-run-id>`, with distinct A/B bundle/agent IDs.

- [ ] **1. Write native assertions first:** A and B have the same logical test namespace but different build-qualified service labels; `A.hostID != B.hostID`; after unregistering B, `A.generation == originalA.generation` and its heartbeat advances. Removing the disposable desktop wrapper leaves both preserved support apps functional. A reused identical key must leave registration count and generation unchanged.
- [ ] **2. Run the harness with `--layout legacy`** using the current singleton path/label rules in a disposable namespace; record that one namespace/label cannot satisfy the A/B assertions. Refuse production identifiers, nonprivate roots and unknown pre-existing services before any registration.
- [ ] **3. Build the smallest two GUI-less fixture bundles** with their own signed plist and main executable calling `SMAppService.agent(plistName:)`. Exercise a new invocation of that same main executable for status/unregister; do not use the desktop's bundle as caller.
- [ ] **4. Run** `bash scripts/app/check-host-runtime-layout.sh --root "$TASK_FIXTURE_ROOT" --signing-identity "$TASK_SIGNING_IDENTITY" --layout versioned` on macOS 26 arm64. Require distinct registration, preserved signatures after relocation, per-user storage, selective unregister and no orphan fixture services. Record actual signing class and Login Items presentation. Stop for OS approval; never automate it. Ad-hoc evidence alone does not pass the distribution-signing portion.
- [ ] **5. Record the gate result and cleanup in the report**, with structural evidence only. If it fails or cannot be completed, stop production-layout tasks and return the concrete failure; no alternate service mechanism is implicitly authorized.
- [ ] **6. Commit only fixture source/report** as `test(host): verify versioned service bundle lifecycle`.

## Task 2: Generate independent Host build identity

**Files:** Create Core `HostBuildIdentity.swift`, CoreTests `HostBuildIdentityTests.swift`,
`scripts/app/host-build-manifest.py`, `scripts/app/test-host-build-manifest.py`;
modify Core `RuntimeBuildIdentity.swift`, HostTests `RuntimeIdentityTests.swift`,
`scripts/app/write-runtime-provenance.py`.

**Interfaces:** Codable/Hashable/Sendable `HostBuildKey.init(rawValue: String) throws`
accepts exactly 64 lowercase hexadecimal bytes. `HostBuildIdentity(key: HostBuildKey, inputsSchema: Int)`
is Codable/Equatable/Sendable. Optional `RuntimeBuildIdentity.hostBuild` decodes nil
for legacy payloads. Python `collect_host_inputs(repository: Path, build_settings: dict) -> dict`
and `host_build_key(manifest: dict) -> str` produce schema **1**, canonical sorted
UTF-8 JSON and SHA-256. CLI `host-build-manifest.py --repository <root> --settings <json> --output <file>`
never embeds an absolute checkout path or credentials.

- [ ] **1. Add failing tests** `test_gui_only_change_preserves_key` with `assert before == after`, and `test_host_hook_bridge_dependency_and_toolchain_change_key` with `assert before != after` for each input class. Include a normalized target-graph change, shared Core edit, generated input, checkout relocation, whole-app dirty state, Unicode paths, unknown dependency and signing/source-receipt changes. `@Test func legacyIdentityHasNoHostBuild()` asserts `decoded.hostBuild == nil`; malformed keys throw.
- [ ] **2. Run** `python3 scripts/app/test-host-build-manifest.py` and `swift test --filter 'HostBuildIdentityTests|RuntimeIdentityTests'`; observe missing independent identity behavior.
- [ ] **3. Implement the declared functions and identity reader.** Derive the transitive service/hook target closure from evaluated SwiftPM package metadata, use actual source bytes and resolved external revisions, and include only effective Host target settings. Reject unclassified inputs/dependencies. Feed equivalent normalized settings from SwiftPM and Xcode; keep desktop provenance outside the key. Read the support app's own `host-build.json`, not its desktop parent's receipt.
- [ ] **4. Run focused/common checks**, inspect generated manifests for machine paths/secrets and verify two unchanged-input builds have equal keys even when artifact signatures differ.
- [ ] **5. Commit Task 2 files** as `feat(host): identify Host builds independently of desktop releases`.

## Task 3: Assemble and stage immutable Host support apps

**Files:** Create `scripts/app/assemble-host-runtime.sh`,
`scripts/app/HostRuntime-Info.plist`, Core `HostServiceRegistration.swift`,
Mac `HostRuntimeDeployment.swift`,
MacTests `HostRuntimeDeploymentTests.swift`,
`Apps/MuxHavenHostService/HostServiceCommand.swift`;
modify `Apps/MuxHavenHostService/main.swift`, `scripts/build-app.sh`,
`scripts/app/MuxHavenHost.plist`, `scripts/app/test-build-app.sh`,
`scripts/app/test-running-app.py`, Host `HookExecutableLocator.swift`.

**Interfaces:** Support app is `Contents/Helpers/MuxHavenHostRuntime.app`, containing
`Contents/MacOS/muxhaven-host`, `Contents/Helpers/muxhaven-hook`,
`Contents/Resources/host-build.json` and its `Contents/Library/LaunchAgents` plist.
Core `HostServiceAction: String, Codable, Sendable` is `.register/.status/.unregister`;
`HostServiceRegistration: String, Codable, Sendable` is
`.enabled/.requiresApproval/.notRegistered/.unavailable`.
Executable-local `HostServiceCommand.parse(_ arguments: [String]) throws -> HostServiceCommand`
adds `.service(HostServiceAction)` without changing existing safe serve/stop modes.
Actor `HostRuntimeDeployment.stage(_ bundled: URL) async throws -> URL` publishes
`Runtimes/<build-key>/MuxHavenHostRuntime.app` beneath the verified namespace root.
`service(_ action: HostServiceAction, bundle: URL) async throws -> HostServiceRegistration`
invokes the owning support executable; neither target imports the other executable.

- [ ] **1. Write failing tests** `sameKeyReusesPublishedRuntime` asserting equal URLs and zero service mutations; `tamperedOrForeignRuntimeIsRejected` asserting no invocation. Cover partial staging, symlink/hardlink/replacement races, foreign permissions, spaces/quotes/Unicode, an unsigned distribution candidate and production/development namespace substitution. Existing legacy running-bundle refusal must still fail before publication.
- [ ] **2. Run** `swift test --filter 'HostRuntimeDeploymentTests|HookPackagingTests|HostServiceProcessTests'` and `python3 scripts/app/test-running-app.py` red. The fixture verifier/process runner is injected at those external boundaries only.
- [ ] **3. Implement support assembly and staging** using exact no-clobber publication and code-signature/manifest checks. Derive namespace and build-qualified bundle/agent label from signed deployment metadata. Keep all helpers/resources within the support app; never modify it after signing. Invoke service commands as bounded subprocesses off MainActor, preserve explicit errors and leave approval decisions to the user.
- [ ] **4. Update local assembly checks and helper lookup** for the new nested layout while retaining the guarded legacy layout during adoption. A GUI-only rebuild may replace only a stopped desktop whose active managed Host lives elsewhere; mapped legacy desktop/Host/helper resources still block replacement. No permission widening or force-kill.
- [ ] **5. Run focused/common/packaging checks and Task 1's production-layout variant.** Require valid relocated signatures/resources, same-key reuse and unchanged A generation across disposable desktop replacement.
- [ ] **6. Commit Task 3 files** as `feat(app): preserve immutable Host runtime bundles`.

## Task 4: Persist Host discovery, record routes and capacity

**Files:** Create Core `HostLifecycle.swift`, `HostRecordUpgrade.swift`,
CoreTests `HostLifecycleTests.swift`; Host `Service/HostDirectoryStore.swift`,
`Service/HostDirectoryStore+Transactions.swift`,
HostTests `HostDirectoryStoreTests.swift`, `Support/HostDirectoryFixture.swift`;
modify Host `Service/HostSocket.swift`.

**Interfaces:** Core values are Codable/Equatable/Sendable, with Hashable references:

- `HostReference(hostID: UUID, generation: UUID)`; `HostedTerminalReference(host: HostReference, terminalID: TerminalSessionID)`.
- `HostRuntimeRecord(key: HostBuildKey, hostID: UUID, namespace: String, bundleRelativePath: String, phase: HostRuntimePhase)`; phase `.ready/.active/.draining/.retiring/.retired`.
- `HostRecordRoute(recordID: SessionRecordID, current: HostedTerminalReference, revision: UInt64)` and `HostDirectorySnapshot(revision: UInt64, active: HostBuildKey?, runtimes: [HostRuntimeRecord], maintenanceID: UUID?)`.
- `HostDistributionOrder(channel: String, major: UInt, minor: UInt, patch: UInt, build: UInt)`; comparison is numeric and only within equal channels.
- `HostRestoration`: `.shell(directory: String)`, `.openCode(OpenCodeResumeContext)`, `.freshHarness(HarnessKind, directory: String, configuration: OpenCodeConfigurationReference?)`.
- `HostUpgradePlan(id: UUID, route: HostRecordRoute, target: HostBuildKey, context: HostRecreateContext)`; `HostUpgradePhase` is `.prepared/.endingSource/.sourceEnded/.authorizedRecovery/.importingTarget/.startingTarget/.committed/.failed/.cancelled`.
- `HostUpgradeStatus(id: UUID, phase: HostUpgradePhase, source: HostedTerminalReference, target: HostedTerminalReference?, issue: HostLifecycleIssue?)`. `HostLifecycleIssue: String, Error, Codable, Sendable` cases are `.unsupported/.unavailable/.approvalRequired/.staleReview/.wrongOwner/.incompatibleSchema/.capacityExceeded/.sourceEndUnconfirmed/.targetOutcomeUnknown/.recoveryUnavailable/.invalidRuntime/.storageUnavailable/.cleanupIncomplete`. Carry it through existing `launchFailed` for legacy clients rather than adding an undecodable error case.
- `HostAllocation(id: UUID, recordID: SessionRecordID, terminalID: TerminalSessionID, build: HostBuildKey, activationRevision: UInt64)`; `HostRecreateContext(recordID: SessionRecordID, metadata: SessionMetadata, restoration: HostRestoration, sourceRevision: UInt64)`.
- `HostAllocationOutcome` is `.started(HostedTerminalReference)/.ended/.unknown`; only acknowledged end releases or transfers a capacity reservation.
- `HostSourceEndReceipt(operationID: UUID, source: HostedTerminalReference, context: HostRecreateContext)`; `HostRetirementReceipt(host: HostReference, directoryRevision: UInt64)`.
- `HostRecoveryReview(id: UUID, route: HostRecordRoute, context: HostRecreateContext, observedOwner: HostReference, reason: SessionRetentionReason)` and `HostRecreateAuthorization` as `.ended(HostSourceEndReceipt)/.reviewedRecovery(HostRecoveryReview)`. Explicit recovery after confirmed interruption is distinct from an end acknowledgment; unreachability alone cannot authorize it.

Actor `HostDirectoryStore.init(directory: URL) throws` owns SQLite directory schema **1**.
Methods: `snapshot() throws -> HostDirectorySnapshot`, `register(_ runtime: HostRuntimeRecord) throws`,
`activate(_ key: HostBuildKey, order: HostDistributionOrder?, expectedRevision: UInt64, explicit: Bool) throws`,
`route(_ record: SessionRecordID) throws -> HostRecordRoute?`,
`reserveCreate(_ allocation: HostAllocation) throws`,
`reserveUpgrade(_ plan: HostUpgradePlan) throws`,
`reserveRecovery(_ review: HostRecoveryReview) throws`,
`upgrade(_ id: UUID) throws -> HostUpgradeStatus?`,
`advance(_ status: HostUpgradeStatus, expected: HostUpgradePhase) throws`,
`commitRoute(_ route: HostRecordRoute, operationID: UUID) throws`.
Also define `recordAllocationOutcome(id: UUID, outcome: HostAllocationOutcome) throws`,
`recordSourceEnd(_ receipt: HostSourceEndReceipt) throws`,
`sourceEnd(operationID: UUID) throws -> HostSourceEndReceipt?`,
`beginRetirement(_ host: HostReference, expectedRevision: UInt64) throws`,
`finishRetirement(_ receipt: HostRetirementReceipt) throws` and
`retirement(_ host: HostReference) throws -> HostRetirementReceipt?`.

- [ ] **1. Write failing tests** for two independent connections competing to activate, allocate or upgrade the same record: `#expect(successes == 1)`. At 32 live/uncertain slots, a normal create throws while a source-ended upgrade transfers its slot. Assert 0.1.10 sorts after 0.1.9, same-key higher desktop order does not drain/restart, and an older/equal-conflicting distribution cannot auto-promote. Include interrupted SQLite transactions, unknown schema, path substitution and disk-full faults.
- [ ] **2. Run** `swift test --filter 'HostLifecycleTests|HostDirectoryStoreTests'` red; use temporary SQLite stores and production transactions, not an in-memory duplicate reducer.
- [ ] **3. Implement the values, private files and short compare-and-swap transactions.** Store runtime/routes, allocation outcomes, upgrade intents/receipts and the highest accepted distribution order; no terminal content or full environment. `activate` updates active/draining state atomically. Reserve before external work, reconcile uncertain allocations conservatively and keep 32 as the global bound. No process wait/IPC inside a SQLite transaction.
- [ ] **4. Add managed paths** `HostServicePaths.managed(namespace: String, build: HostBuildKey, base: URL) throws -> HostServicePaths` and `managedCatalogueDirectory(namespace: String, build: HostBuildKey) throws -> URL`; retain legacy paths. Use existing bounded socket-name hashing and identity validation.
- [ ] **5. Run focused/common checks**, requiring zero failures in directory races, identity rejection and capacity tests.
- [ ] **6. Commit Task 4 files** as `feat(host): persist versioned Host ownership and allocation`.

## Task 5: Enforce managed ownership at every Host allocation

**Files:** Create Host `Service/ManagedHostPolicy.swift`,
HostTests `ManagedHostPolicyTests.swift`; modify
`Apps/MuxHavenHostService/main.swift`, Host `Service/HostWire.swift`,
`Service/HostRPCServer.swift`, `Persistence/PersistentTerminalHost.swift`,
`Persistence/PersistentTerminalHost+Recovery.swift`,
`Persistence/SessionStore.swift`, `Persistence/SessionStore+Queries.swift`,
Core `RuntimeBuildIdentity.swift`, HostTests `HostDiscoveryCompatibilityTests.swift`.

**Interfaces:** `HostHello.hostLifecycleRevision: Int? = nil` and
`recordTransferRevision: Int? = nil`; capable managed service advertises **1**.
Mirror optional fields in `HostRuntimeInfo`. Actor `ManagedHostPolicy` consumes
directory, build and HostReference; `reserveCreate(recordID: SessionRecordID, terminalID: TerminalSessionID, operationID: UUID) async throws -> HostAllocation`
and `validateOwner(recordID: SessionRecordID, terminalID: TerminalSessionID) async throws`
guard all create/recover and record mutations. Managed session catalogue schema **2**
adds durable operation outcomes and transferred-attempt markers; migrate schema 1
transactionally only in that catalogue's sole owning process. Legacy sentinel is
never a migration input. Add optional injected policy to `PersistentTerminalHost`;
in-process/demo hosts retain existing nonmanaged behavior.
Add `PersistentTerminalHost.create(_ spec: TerminalLaunchSpec, operationID: UUID) async throws -> TerminalSession`
for managed RPC; pass the existing `HostRequest.id` through to reservation/outcome
deduplication instead of allocating a different operation ID on each server retry.
Persist the upgrade context revision separately from activity revisions. Advance
it for changed eligible harness/root/configuration/directory/name/group/pin, not
heartbeats, output, read acknowledgments or other status updates. A changed Host
generation does not rewrite an old attempt's generation: metadata authority uses
its durable owning HostID, while destructive/attachment authority also verifies
the actual terminal attempt and executing Host generation.

- [ ] **1. Add failing tests** `drainingHostRejectsLegacyCreateAndRecover` asserting zero PTY allocations; `activationRaceHasOneOwner`; `transferredRecordRejectsSourceMutation`; `legacyHelloRemainsDecodable`. A candidate may handshake while ready but cannot allocate before activation. A stale generation, foreign namespace, global maintenance gate or full capacity fails before launch. Exercise old-client request shapes against the new server, not just new client prechecks.
- [ ] **2. Run** `swift test --filter 'ManagedHostPolicyTests|HostDiscoveryCompatibilityTests|PersistentTerminalHostTests|HostRPCTests'` red.
- [ ] **3. Integrate policy at the actual spawn/recovery boundary**, before local process creation and record replacement. Persist intent and outcome with an allocated terminal ID. Register only verified self identity; perform per-Host startup reconciliation without touching another build's catalogue. Return existing stable error shapes for older clients, keep optional-field decoding and preserve provider capability guards.
- [ ] **4. Reconcile intent after service restart without command replay.** Keep unresolved attempts/capacity visible until authoritative resolution.
- [ ] **5. Run focused/common checks**, requiring preserved legacy decoding and zero unauthorized allocations.
- [ ] **6. Commit Task 5 files** as `feat(host): enforce active runtime and record ownership`.

## Task 6: Expose acknowledged end, import and retirement RPCs

**Files:** Create Host `Service/HostLifecyclePeer.swift`,
`Persistence/PersistentTerminalHost+HostUpgrade.swift`,
HostTests `HostUpgradeRPCTests.swift`; modify Host `Service/HostWire.swift`,
`Service/HostRPCServer.swift`, `Service/RemoteTerminalHost.swift`,
`Persistence/SessionStore+Queries.swift`, `LocalTerminalHost.swift`,
`Harness/OpenCodeServiceRegistry.swift`, HostTests `OpenCodeServiceCleanupTests.swift`.

**Interfaces:** Protocol `HostLifecyclePeer: TerminalHost` defines
`reviewForUpgrade(recordID: SessionRecordID, restoration: HostRestoration?) async throws -> HostRecreateContext`,
`endForUpgrade(_ plan: HostUpgradePlan) async throws -> HostSourceEndReceipt`,
`importForUpgrade(_ authorization: HostRecreateAuthorization, operationID: UUID) async throws -> HostUpgradeStatus`,
`upgradeStatus(_ operationID: UUID) async throws -> HostUpgradeStatus`,
`prepareRetirement(expected: HostReference) async throws -> HostRetirementReceipt`.
`RemoteTerminalHost` implements the negotiated client path. New typed wire cases
carry these requests/results only after lifecycle/transfer revision 1. Server
validates directory intent, actual peer, generation and phase on every operation.

- [ ] **1. Add failing tests** `endReceiptWaitsForPTYAndOwnedExecutionCleanup`, `unconfirmedOpenCodeCleanupCannotAuthorizeRecreate`, `importRejectsForeignSourceOrReservation`, `repeatedImportReturnsSameAttempt`, `retirementRefusesAttachedEndedScreen`. Assert a late request for a different generation changes no terminal. Include an ended historical entry with committed evidence; it must not restart a retired source service.
- [ ] **2. Run** `swift test --filter 'HostUpgradeRPCTests|HostRPCTests|OpenCodeServiceCleanupTests|OpenCodeSharedServiceLifecycleTests'` red.
- [ ] **3. Implement source review/end and durable receipt.** Return the owning store's minimal validated context/revision; compare it again before ending. Reuse existing safe termination and shared-service claim cleanup, joining bounded PTY finalization and required service cleanup. An explicit terminal may have ended even when server cleanup fails; persist that partial state but issue no successful source-end receipt. Preserve final recovery/metadata evidence and transferred history; never synthesize success from process-list absence.
- [ ] **4. Implement target import/outcome lookup** with fresh local identities, validated authorization/context and persistent idempotency. A reviewed interrupted-recovery authorization is accepted only against committed interruption evidence and the directory reservation, never an unresponsive source. Refuse a foreign terminal ID as local recovery input. A retirement request atomically gates allocations and checks live/pending/cleanup/attachment state before clean stop. Keep successful stop receipt available in durable state if the transport closes before its response is read.
- [ ] **5. Run focused/common checks**, including old/new negotiation and existing status/native-tab tests.
- [ ] **6. Commit Task 6 files** as `feat(host): acknowledge safe cross-Host terminal recreation`.

## Task 7: Route the workbench through several Host clients

**Files:** Create Host `Service/MultiplexedTerminalHost.swift`,
`Service/MultiplexedTerminalHost+Attachments.swift`,
HostTests `MultiplexedTerminalHostTests.swift`; modify Core `HostLifecycle.swift`,
Host `TerminalHost.swift`,
`Service/RemoteTerminalHost.swift`.

**Interfaces:** Actor `MultiplexedTerminalHost.init(directory: HostDirectoryStore, connect: @escaping @Sendable (HostRuntimeRecord) async throws -> any HostLifecyclePeer)`
implements every existing `TerminalHost` method. `peer(for key: HostBuildKey) async throws -> any HostLifecyclePeer`
is internal for upgrade coordination. Add `runtimeInfo(for terminal: TerminalSessionID) async -> HostRuntimeInfo?`
and `disconnect() async` requirements with safe default implementations; the existing
single-peer `runtimeInfo()` remains the active/new-terminal summary.
`runtimeSummaries() async -> [HostRuntimeSummary]` returns Core
`HostRuntimeSummary(runtime: HostRuntimeRecord, info: HostRuntimeInfo?, liveCount: Int, problem: String?)`.

- [ ] **1. Write failing tests** `createUsesActiveButInputUsesOriginalOwner`, `attachmentIDsCannotCrossOwners`, `staleSourceCannotReplaceNewRecordAttempt`, `oneUnavailableHostDoesNotHideHealthyHosts`, `duplicateTerminalIdentityIsRejected`. Assert no raw PTY data bypass, no relaunch on reattach, correct per-terminal capabilities, stable record ordering and no replayed attention after transfer.
- [ ] **2. Add tests for the complete protocol surface:** both attach overloads, detach/focus/control/input/resize, native-tab operations/presentation readiness, metadata mutations, terminate/quit/forget, preview, appearance, history pagination and cancellation/disconnect. `disconnect()` releases all streams/grants and leaves every PTY live. Run `swift test --filter 'MultiplexedTerminalHostTests|HostRPCTests'` red.
- [ ] **3. Implement owner-qualified routing and virtual attachment mapping.** Refuse conflicting discovery identities rather than choosing a client by UUID alone. Merge live catalogues by directory route/revision; read retired history with read-only stores and no service restart. Paginate fairly across owners. Route read acknowledgments and settings to the correct owner; broadcast appearance only to reachable managed peers.
- [ ] **4. Keep unreachability local and explicit.** Fail new work after a failed candidate until the user explicitly selects older-host use; current owner input remains available. Own/cancel subscription tasks and reconnect without duplicate creates.
- [ ] **5. Run focused/common checks**, requiring complete protocol routing and no process loss on disconnect.
- [ ] **6. Commit Task 7 files** as `feat(host): route terminals across retained Host builds`.

## Task 8: Coordinate one durable terminal upgrade

**Files:** Create Host `Persistence/HostRecordUpgradeCoordinator.swift`,
HostTests `HostRecordUpgradeCoordinatorTests.swift`; extend
Host `Service/HostDirectoryStore+Transactions.swift`,
`Service/MultiplexedTerminalHost.swift`,
`Harness/OpenCodeRecovery.swift` only where needed for shared validation reuse.

**Interfaces:** Actor `HostRecordUpgradeCoordinator.init(directory: HostDirectoryStore, peers: MultiplexedTerminalHost)`;
`prepare(recordID: SessionRecordID, restoration: HostRestoration?) async throws -> HostUpgradePlan`,
`execute(_ reviewed: HostUpgradePlan) async throws -> HostUpgradeStatus`,
`status(_ operationID: UUID) async throws -> HostUpgradeStatus`,
`cancel(_ operationID: UUID) async throws -> HostUpgradeStatus`.
Retained-history recovery uses
`prepareRecovery(recordID: SessionRecordID, restoration: HostRestoration, operationID: UUID) async throws -> HostRecoveryReview`
and `recover(_ reviewed: HostRecoveryReview) async throws -> HostUpgradeStatus`.
Consume Tasks 4–7's exact identities/receipts; no registration API enters Host.

- [ ] **1. Write failing tests** `preflightFailureLeavesSourceRunning`, `sourceEndPrecedesTargetSpawn`, `twoWindowsShareOneUpgrade`, `lostCreateReplyDoesNotSpawnAgain`, `sourceRootChangeRequiresReview`, `sameRecordNewTerminalPreservesMetadata`. Assert `new.recordID == old.recordID`, `new.id != old.id`, same name/group/pin, historical result retained separately, fresh bridge/grant/activity identity and no auto prompt.
- [ ] **2. Inject failures before and after every durable phase**, including disk-full, target import/spawn failure, cancellation, source disconnect/restart, unknown target outcome and GUI reconnect. Assert zero replacement on uncertain source end, a retained failed entry after acknowledged end, and one target attempt on retry. Explicit confirmed-interruption recovery may create on the active Host without claiming a source-end receipt; mere disconnection cannot. Add unsupported Claude/Codex and missing OpenCode target/configuration tests: failure/choice occurs before termination. Run `swift test --filter 'HostRecordUpgradeCoordinatorTests|OpenCodeRecoveryTests|PersistentTerminalHostTests'` red.
- [ ] **3. Implement preflight/reserve/end/transfer/recreate/reconcile** with source/target phase checks and a pinned target build. Revalidate final context; changed roots/configuration require review even if the source has already ended. Copy only allowed metadata/context; normalize new read/activity sequence state. Existing native lookup remains authoritative for OpenCode; fresh-harness launch needs explicit selection.
- [ ] **4. Persist operation status before/after external effects.** Retry queries that operation and target generation/outcome; uncertain spawn never automatically reexecutes. Cancellation before end releases reservations, while cancellation after end retains the ended record. Extend facade `recover` so the existing explicitly confirmed recovery action can restore retired/interrupted history on the active Host through reviewed authorization; it cannot restart a draining source or create on mere unreachability. Distinguish process started from provider-confirmed restoration.
- [ ] **5. Run focused/common checks**, requiring one attempt per operation throughout every fault-injection phase.
- [ ] **6. Commit Task 8 files** as `feat(host): recreate individual records on the active Host`.

## Task 9: Adopt the legacy singleton without reviving it later

**Files:** Create Host `Persistence/LegacyHostAdoption.swift`,
HostTests `LegacyHostAdoptionTests.swift`; extend Host directory transactions,
`Persistence/SessionStore+Queries.swift`, `Service/HostServiceOwnership.swift`;
create Mac `HostLifecycleController.swift`, MacTests `HostLegacyAdoptionTests.swift`;
modify Mac `BackgroundHostService.swift`.

**Interfaces:** Actor `LegacyHostAdoption.init(directory: HostDirectoryStore)`;
`inspect(paths: HostServicePaths, catalogue: URL) async throws -> LegacyAdoptionState`
returns `.waitingForSafeStop/.ready/.adopted/.blocked(HostLifecycleIssue)`.
`adoptStopped(paths: HostServicePaths, catalogue: URL, target: HostRuntimeRecord) async throws`
requires exclusive legacy ownership and a verified stopped/unregistered source.
`HostLifecycleController` coordinates directory, deployment, facade and upgrade
actors; `adoptionState() async -> LegacyAdoptionState` and
`adoptLegacyAfterSafeStop() async throws` are the Mac entry points.

- [ ] **1. Add failing tests** `busyLegacyHostIsNeverStopped`, `legacyArchiveIsConsistentWithWAL`, `crashAtEachAdoptionPhaseDoesNotLoseRecords`, `sentinelBlocksAnActualLegacyBinary`, `completedAdoptionDoesNotImportTwice`. Assert marker `user_version == 2147483647`, original record metadata preserved and zero automatically launched tasks. Preserve a compiled isolated legacy binary from the execution base solely for the compatibility test; never commit it.
- [ ] **2. Run** `swift test --filter 'LegacyHostAdoptionTests|HostLegacyAdoptionTests|HostServiceProcessTests'` red. Include an old desktop attempting registration during/after migration and a schema-unknown or substituted archive. A running/source-unknown refusal leaves its bundle/catalogue untouched.
- [ ] **3. Implement explicit one-time drain-and-switch.** Connect compatibly for display while waiting; do not claim legacy transfer support. After user-selected safe stop, hold the legacy instance lock across consistent SQLite backup/archive, validated import, atomic sentinel publication and adoption-marker commit. A crash is resolved from durable phase markers before any managed allocation. Never copy a live WAL database as unrelated files or remove the original before a verified archive exists.
- [ ] **4. Make the controller choose legacy/adoption/managed states** without re-registering the singleton after adoption. Its old executable must fail at the marker before reconciliation/spawn even if an old GUI requests registration. Report archive/import/permission failures and preserve retryable data.
- [ ] **5. Run focused/common/Mac checks**, requiring intact archives and safe refusal from the actual isolated legacy binary.
- [ ] **6. Commit Task 9 files** as `feat(host): safely adopt and retire the legacy singleton`.

## Task 10: Retire idle builds and preserve End all and update

**Files:** Extend Mac `HostLifecycleController.swift`, `HostRuntimeDeployment.swift`,
Host directory transactions; create MacTests `HostRetirementTests.swift`,
`HostUpdateAllTests.swift`; extend HostTests `HostUpgradeRPCTests.swift`.

**Interfaces:** `HostLifecycleController.retireEligibleRuntimes() async -> [HostRetirementResult]`;
`reviewUpdateAll() async throws -> HostUpdateReview`; `updateAll(_ reviewed: HostUpdateReview) async throws -> HostUpdateResult`.
Define Core `HostUpdateReview(id: UUID, directoryRevision: UInt64, terminals: [HostedTerminalReference], target: HostBuildKey)`;
`HostUpdateResult` exposes ended/retired references plus unresolved owners/issues,
not a success Boolean. `HostRetirementResult` is `.retired(HostBuildKey)` or
`.deferred(HostBuildKey, HostLifecycleIssue)`.
Directory adds `beginMaintenance(_ review: HostUpdateReview) throws` and
`endMaintenance(_ id: UUID) throws`, guarded by the review ID/revision.

- [ ] **1. Add failing tests** `endedScreenAttachmentDefersRetirement`, `pendingCleanupDefersRetirement`, `newGenerationInvalidatesRetirementReceipt`, `unregisterFailurePreservesRuntimeFiles`. Assert an idle draining build can retire without restarting for history, and the active Host stays available. A stopped process alone cannot authorize deletion of still-mapped resources.
- [ ] **2. Add End all tests** `newTerminalDuringReviewRequiresFreshReview`, `unreachableOwnerPreventsFullSuccess`, `partialCleanupIsReported`, `cancelDoesNotEndAnyTerminal`, `retainedRecordsAreNotAutomaticallyRestored`. Verify detached terminals and all windows are included; no target set expansion after confirmation. Run `swift test --filter 'HostRetirementTests|HostUpdateAllTests|HostUpgradeRPCTests'` red.
- [ ] **3. Implement receipt-based stop/unregister/removal** under persisted retiring state. Check generation, pending work, attached ended screens and executable/resource mappings. Remove only a verified retired runtime after successful unregistration; preserve history and report deferred cleanup. Resume on the next GUI connection if the GUI exited; no periodic worker.
- [ ] **4. Implement reviewed maintenance** by gating new allocations, revalidating all current references before termination, ending only that reviewed set, retiring old services and selecting the verified target. Never force unregister or `kickstart -k`; partial failures remain visible. Recover a GUI-crashed maintenance intent by querying effects, without continuing unconfirmed destructive work or leaving allocations permanently gated.
- [ ] **5. Run focused/common/Mac checks**, requiring truthful partial outcomes and preservation of mapped/busy resources.
- [ ] **6. Commit Task 10 files** as `feat(app): retire drained Hosts and coordinate explicit full updates`.

## Task 11: Expose Host selection and reviewed terminal upgrades

**Files:** Create Mac `AppModel+HostUpgrades.swift`,
`Views/HostRuntimeSettings.swift`, `Views/HostUpgradeReview.swift`,
MacTests `HostUpgradePresentationTests.swift`; modify Mac
`BackgroundHostService.swift`, `AppDelegate.swift`, `AppModel.swift`,
`AppModel+Organization.swift`, `AppModel+SessionOrder.swift`,
`Views/SettingsView.swift`, `Views/RecoveryForm.swift`,
`Views/SessionVisuals.swift`, `Views/SessionStatusPopover.swift`,
`Resources/en.lproj/Localizable.strings`,
`Resources/zh-Hans.lproj/Localizable.strings`, `Strings.swift`;
extend MacTests `RetainedWorkbenchTests.swift`, `RecoveryFormModelTests.swift`,
`SessionOrderTests.swift`, `SessionControlTests.swift`, `BackgroundHostUpdateTests.swift`.

**Interfaces:** `AppModel` receives optional `HostLifecycleController` alongside
`any TerminalHost`; demo/tests may pass nil. Model methods
`reviewHostUpgrade(_ terminal: TerminalSession) async`,
`confirmHostUpgrade(_ plan: HostUpgradePlan) async`,
`refreshHostRuntimes() async`, `reviewHostUpdateAll() async` and
`confirmHostUpdateAll(_ review: HostUpdateReview) async` expose typed progress/errors.
Use `runtimeInfo(for:)` for selected-terminal capabilities and `host.disconnect()`
for quit; remove assumptions that the workbench host is one `RemoteTerminalHost`.

- [ ] **1. Write failing UI-model tests** `desktopOnlyReleaseShowsNoHostUpdate`, `settingsListsActiveAndDrainingOwners`, `unsupportedRecoveryIsExplainedBeforeEnd`, `upgradeKeepsSidebarSelectionAndOrder`, `lateReviewCannotEndNewAttempt`. Verify exact source/target/restoration review, errors/retry after failed recreation and unchanged original terminal on cancel. A different build is not itself an incompatibility warning.
- [ ] **2. Run** `swift test --filter 'HostUpgradePresentationTests|RetainedWorkbenchTests|RecoveryFormModelTests|SessionOrderTests|SessionControlTests|BackgroundHostUpdateTests'` red. Include two windows showing one record, pending attention from old/new attempts, and the legacy first-adoption waiting state.
- [ ] **3. Wire managed creation and existing operations through the facade** after adoption. Settings shows app provenance, selected Host and old Host counts/health; contextual Upgrade terminal opens review. Keep End all and update distinct and destructive. Reuse existing OpenCode root/configuration review; do not surface directory/journal implementation in ordinary launch flows.
- [ ] **4. Add localized copy and accessible semantic controls** in both languages. Keep active-terminal controls usable while an unrelated owner is unavailable or a new candidate needs approval. Fresh launches and recoveries require their selected supported action, never invented Claude/Codex recovery. Preserve AppModel's stable record-based order/selection and existing native-tab control ownership.
- [ ] **5. Run focused/common/Mac checks**, including localization and existing session-control/order regressions.
- [ ] **6. Exercise** upgrade/cancel/retry, multiwindow focus/attach/detach, resize, scrollback, native tabs and IME in an isolated app. Label simulated evidence.
- [ ] **7. Commit Task 11 files** as `feat(ui): manage gradual Host upgrades per terminal`.

## Task 12: Align release packaging and validate the complete upgrade path

**Files:** Modify `release/project.yml`, `release/MuxHaven.xcodeproj/project.pbxproj`,
`release/write-source-provenance.py`, `scripts/release/package-dmg.sh`,
`ci_scripts/package-dmg.sh`, `scripts/release/tests/test_native_project.py`,
`scripts/app/test-build-app.sh`, `README.md`, `docs/runbooks/release.md`;
extend the Task 1 acceptance report and
`scripts/app/check-host-runtime-layout.sh` for the production candidate.

**Interfaces:** Xcode and SwiftPM both call Task 2's manifest generator and Task 3's
assembler with normalized effective settings. Sign hook, Host binary, support app,
then desktop inside-out. Verify the preserved support app as a standalone signed
artifact; no desktop-parent dependency after copying. The distribution workflow
continues to enforce its existing tag/team/notarization/publication policy.

- [ ] **1. Add failing packaging regressions** `test_archive_contains_independent_host_app`, `test_host_manifest_has_no_desktop_release_dependency`, `test_signing_order_preserves_nested_host_signature`, `test_helpers_resolve_after_host_staging`. Assert the release-project source list includes all new Swift files and both packaging-script copies remain equivalent. Existing running-bundle and no-clobber refusal assertions remain enabled. Run `python3 -m unittest discover -s scripts/release/tests -v` red.
- [ ] **2. Update both build paths and release verification**, regenerating the checked-in Xcode project from `release/project.yml` through its normalization script. Bind Host identity to its own manifest and effective settings, not a mutable parent receipt. Keep desktop source provenance and distribution integrity records distinct. Signing/notarization remains separate from local ad-hoc acceptance; do not dispatch a release.
- [ ] **3. Run final automated gates:** `swift test`, `swift build`, `swift build --product MuxHavenMac`, `node --test scripts/opencode-bridge/bridge.test.mjs`, `python3 scripts/app/test-host-build-manifest.py`, `python3 -m unittest discover -s scripts/release/tests -v`, `bash scripts/app/test-build-app.sh`, and `git diff --check`. Packaging must use a stopped disposable output; respect any active-bundle refusal.
- [ ] **4. Execute the native A/B scenario with synthetic providers:** keep shell/OpenCode terminals on A; activate B; verify new terminals on B; quit/reopen and reconnect both without relaunch; end/recreate one A entry with preserved record/verified OpenCode conversation; keep another A task and screen alive; retire A only when eligible; perform explicit reviewed End all. Repeat with UI-only desktop C carrying B's Host key and prove B's generation/service registration is unchanged. Include first adoption, a failed candidate, lost replies, unknown owner and permission denial. No live accounts or global harness edits.
- [ ] **5. Record actual evidence and limits** for process IDs/Host generations, routing/record IDs, signatures, service status, cleanup and user interactions without raw transcripts/secrets/machine paths. Separate automated, native fixture, Developer ID/notarization, real-provider, notification, reboot and physical keyboard results; unrun rows remain `notRun`. Update README/runbook to the observed behavior and one-time legacy transition.
- [ ] **6. Commit Task 12 files** as `build: package and verify independent Host upgrades`.
- [ ] **7. Complete the chosen execution method's whole-branch review**, resolve findings and rerun affected checks. Present the candidate and remaining acceptance limits. Integration, personal installation/Host replacement and release publication require their own authorized scope; passing this plan is not deployment evidence.

## Spec coverage and handoff

| Spec sections | Owning tasks |
| --- | --- |
| 1–2: outcome and existing boundaries | All tasks; execution baseline above |
| 3: build identity and capability separation | 2, 4, 5, 11, 12 |
| 4: preserved deployment and activation | 1, 3, 4, 5, 12 |
| 5: catalogue, routing and capacity | 4–7 |
| 6: reviewed recreation and failure recovery | 6, 8, 11 |
| 7: retirement and explicit full update | 6, 10, 11 |
| 8: first adoption and older clients | 5, 9, 12 |
| 9: user presentation/localization | 11 |
| 10: required verification and evidence | Common checks, 1, 12 |

Plan review must confirm the chosen service-layout gate, irreversible end/recreate
semantics, current OpenCode-only recovery boundary and one-time legacy transition.
After that review, select Native execution or subagent-driven execution before
starting Task 1. No implementation task is complete merely because this plan exists.
