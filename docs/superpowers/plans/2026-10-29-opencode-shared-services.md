# OpenCode Shared Services Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Remove automatically injected `--standalone` from managed OpenCode v2 TUIs and share one Host-owned service between clients with compatible configuration and environment, retaining independently selected configurations.

**Architecture:** The background Host owns a small registry of authenticated native `serve --stdio` children. A private launch broker gives each verified helper process a distinct lease; the helper waits for readiness, binds the lease, and execs the TUI with `--server`. Existing TUI status routing supplies validated session claims for safe cleanup; GUI attachments never own services.

**Tech Stack:** Swift 6.2 / Swift 6 mode, Foundation, Darwin process/socket APIs, macOS CryptoKit for in-memory fingerprints, existing SwiftTerm PTYs, Swift Testing, the existing embedded JavaScript bridge and Python native-smoke tooling. No new dependency.

**Spec:** [Approved design](../specs/2026-10-29-opencode-shared-services-design.md). Read both files. Written design and this plan were approved on 2026-10-29. The user selected Native execution. All ten tasks are implemented and verified, including the independent review fix pass; remaining native/human acceptance is explicit in the report. See the [acceptance report](../reports/2026-10-29-opencode-shared-services-acceptance.md).

## Global Constraints

- Target macOS 26+ on Apple Silicon. Retain verified OpenCode 2.1.4/2.2.0 profiles and existing v1 command semantics; do not expand supported versions.
- Host owns services/PTYs; Core contains Foundation-only contracts; Ingress/hook must not import Host, SwiftTerm, SwiftUI or AppKit.
- Managed clients use `--server`; never inject `--standalone` or v1 root `--port/--hostname`. Explicit user `--standalone`/`--server` commands remain unmanaged and unchanged.
- Keep original configuration files, native precedence and storage. Do not adopt or alter native global service registrations, global shell startup files or active personal processes.
- Service startup deadline: 30 seconds. Existing preparation/probe contract: 3 seconds, including the existing 2-second version probe. Existing status/helper file phases: 250 ms. Do not stretch those contracts.
- Broker wire revision: 1; shell preparation receipt revision: 3; new optional Host capability: `openCodeSharedServiceRevision: 1`. Keep historical `v2_1_4` profile encoding and status revision 3.
- New broker frames are 4-byte big-endian lengths plus JSON, maximum 65,536 payload bytes. Maximum 32 connected peers and 32 pending/bound leases, matching the existing live-terminal limit; legacy status admission remains unchanged.
- Unbound leases expire 35 seconds after reservation. Stop an unused owned server by stdin EOF; allow 3 seconds, then TERM for 1 second, then KILL/reap the still-owned child. No idle service cache, automatic retry or restart.
- Passwords never enter argv, session/catalogue metadata, diagnostics or public receipts. Preserve 0700 directories, 0600 files/sockets, no-follow identity checks and owner/PID checks.
- Decode provider payloads only at adapters. Missing/idle/disconnected evidence never becomes completion or authorizes another launch's cancellation.
- Use `Strings` and both localization tables for App copy. Keep identifiers/comments/docs in English. Report automated, native fixture, real-provider and human acceptance separately.

## Review Focus

1. A selected file is atomically replaced, deleted or edited while another TUI uses it: the new launch must get a fresh compatible generation or a clear failure, without changing the existing service (Tasks 2/4/9).
2. Two clients share a conversation, or one changes route during End: end only exclusively attributed work and preserve work another live client can still own (Task 7).
3. A helper is killed between reserve, await, bind and exec: release only its lease, never strand a service or stop another caller's pending startup (Tasks 4/5/6).
4. Cold server startup is slower than helper preparation or GUI RPC timeouts: keep the existing preparation budget, show local waiting, and start monitoring only after binding (Tasks 6/8).
5. A private directory/socket is replaced, a PID is reused, or a stale receipt is replayed: reject it before returning credentials or affecting a current service generation (Tasks 2/3/5).

## File structure and task dependencies

| Unit | Files and responsibility |
| --- | --- |
| Core launch protocol | New `OpenCodeServiceProtocol.swift`: bounded wire values/codec; existing `StatusIngressMessage.swift`: environment key. |
| Host configuration identity | New `Harness/OpenCodeServiceSnapshot.swift`: sanitized environment, stable source fingerprints and sharing key. |
| Host child lifetime | New `Harness/OpenCodeServiceProcess.swift`: process, stdio lease, readiness, authenticated health and owned reaping. |
| Host registry | New `Harness/OpenCodeServiceRegistry.swift`: coalesced startup and per-launch leases. |
| Local broker | New Host `StatusIngress/OpenCodeServiceServer.swift`, Ingress `OpenCodeServiceClient.swift`, Host `Harness/OpenCodeClientProcess.swift`: authenticated transport and exec-process observation. |
| Launch wiring | Existing Ingress launch/exec helpers, Host launch/runtime/terminal and zsh paths, hook entry point. |
| Work cleanup | New Host `Harness/OpenCodeServiceClaims.swift`; existing validated bridge/router path. |
| Compatibility and copy | Existing Core runtime/error contracts, Host service/client hello, App Strings and localization tables. |
| Native evidence | Existing native-smoke tooling plus new shared-service/measurement helper and offline tests. |

Target roots: Core sources/tests are `Packages/MuxHavenCore/{Sources/MuxHavenCore,Tests/MuxHavenCoreTests}`; Ingress sources/tests are `Packages/MuxHavenIngress/{Sources/MuxHavenIngress,Tests/MuxHavenIngressTests}`; Host sources/tests are `Packages/MuxHavenHost/{Sources/MuxHavenHost,Tests/MuxHavenHostTests}`; App sources/tests are `Apps/MuxHavenMac` and `Tests/MuxHavenMacTests`. A target qualifier below expands to these exact roots. Paths below are repository-relative. Tasks 1-7 build independently tested internals; Task 8 switches managed launches only once process, broker, cleanup and compatibility pieces are ready. Tasks 9-10 validate the integrated candidate. Do not merge or release an intermediate branch.

---

### Task 1: Define bounded service launch contracts

**Files:** Create `Packages/MuxHavenCore/Sources/MuxHavenCore/OpenCodeServiceProtocol.swift` and `Packages/MuxHavenCore/Tests/MuxHavenCoreTests/OpenCodeServiceProtocolTests.swift`; modify `Packages/MuxHavenCore/Sources/MuxHavenCore/StatusIngressMessage.swift`.

**Interfaces:** All new wire values are `Codable`, `Equatable`, `Sendable`; launch/ticket values are also `Hashable` for checked lease sets.
- `OpenCodeServiceLaunch(terminalID: TerminalSessionID, bridgeID: UUID)`.
- `OpenCodeServiceAuthorization(hostGeneration: UUID, token: UUID)` for the private authorization file.
- `OpenCodeServiceAcquire(hostGeneration: UUID, launch: OpenCodeServiceLaunch, authorization: UUID, executablePath: String, reportedVersion: String, workingDirectory: String, environment: [String: String])`.
- `OpenCodeServiceTicket(hostGeneration: UUID, serviceGeneration: UUID, leaseID: UUID, launch: OpenCodeServiceLaunch)`.
- `OpenCodeServiceEndpoint(url: URL, password: String)`, private-channel use only.
- `OpenCodeServiceRequest(id: UUID, operation: Operation)`; operations `.acquire(OpenCodeServiceAcquire)`, `.awaitReady(OpenCodeServiceTicket)`, `.bind(OpenCodeServiceTicket)`, `.release(OpenCodeServiceTicket)`, `.cancel(UUID)`.
- `OpenCodeServiceResponse(id: UUID, body: Body)`; bodies `.reserved(OpenCodeServiceTicket)`, `.ready(OpenCodeServiceTicket, URL)`, `.bound(OpenCodeServiceTicket, OpenCodeServiceEndpoint)`, `.released`, `.failure(OpenCodeServiceError)`.
- `OpenCodeServiceError: String, Error` cases `unsupported`, `invalidRequest`, `unavailable`, `startupTimedOut`, `wrongGeneration`, `cancelled`, `cleanupUnconfirmed`.
- `OpenCodeServiceWire.encodeRequest(_ value: OpenCodeServiceRequest) throws -> Data`; `encodeResponse(_ value: OpenCodeServiceResponse) throws -> Data`; `decodeRequest(_ payload: Data) throws -> OpenCodeServiceRequest`; `decodeResponse(_ payload: Data) throws -> OpenCodeServiceResponse`. Decode consumes payload only; encoded bytes include the length. Exact envelope `{revision:1,id:<UUID>,type:<operation>,body:<named-fields>}`; IDs use strings.
- `MuxHavenEnvironment.openCodeServiceSocket = "MUXHAVEN_OPENCODE_SERVICE_SOCKET"`.

- [x] **Write RED tests.** Name `roundTripEveryOperation`, `rejectsUnknownRevisionTagsAndMalformedIDs`, `rejectsZeroAndOversizedFrames`, `credentialsOnlyExistInBoundPrivateResponse`. Assert round-trip equality for each operation; `#expect(throws: (any Error).self)` for revision 2, length 0/65,537, NUL paths and invalid UUIDs. Reserved/ready receipts must encode no password.
- [x] **Observe RED.** Run `swift test --filter OpenCodeServiceProtocolTests`; require missing contract/codec failures.
- [x] **Implement contracts and strict codec.** Validate required fields, supported direction, field sizes, path syntax and one response per request. Never include a password in error/debug text. Keep legacy status JSON unchanged.
- [x] **Observe GREEN.** Rerun the filter and `swift build`; require exit 0.
- [x] **Commit exact task files** as `feat(core): define shared OpenCode service launch protocol`.

### Task 2: Capture stable configuration and environment identity

**Files:** Create `Packages/MuxHavenHost/Sources/MuxHavenHost/Harness/OpenCodeServiceSnapshot.swift` and `Packages/MuxHavenHost/Tests/MuxHavenHostTests/OpenCodeServiceSnapshotTests.swift`; consume existing `OpenCodeRuntime` and `OpenCodeConfigurationFile` validation.

**Interfaces:** Host-only `OpenCodeServiceKey: Hashable, Sendable`; `OpenCodeServiceSnapshot: Sendable` with `key`, `runtime: OpenCodeRuntime`, `serverEnvironment: [String: String]`, `workingDirectory: String`; `static capture(runtime: OpenCodeRuntime, environment: [String: String], workingDirectory: String, until: ContinuousClock.Instant) throws -> Self`.

- [x] **Write RED tests.** `identicalConfigurationAcrossProjectsSharesKey`, `distinctPathsAndMeaningfulEnvironmentDoNotShare`, `atomicReplacementAndSymlinkRetargetCannotReuseStaleSnapshot`, `defaultSourceAppearanceCreatesNewGeneration`, `sourceReadDeadlineIsEnforced`. Use synthetic JSON/JSONC files and production keys: `#expect(a.key == b.key)` for compatible projects; `#expect(changed.key != a.key)` for a changed generation. Include provider/API-key values, unknown environment keys, changed `OPENCODE_CONFIG_CONTENT`, database roots, executable/version changes and edits with unchanged file size.
- [x] **Observe RED.** Run `swift test --filter OpenCodeServiceSnapshotTests`; require missing snapshot behavior.
- [x] **Implement stable capture.** On macOS use streaming CryptoKit SHA-256; unsupported platforms explicitly fail this runtime path without adding a dependency. Compare full structured keys in memory, not Swift `hashValue` or a persisted hash. Record normalized original selected path and resolved target path; read the resolved regular file without following its final component, recheck metadata/path resolution and reject a raced snapshot. Absence is a fingerprint state for optional global files; an explicit missing/unreadable source fails. No payload contents/digests enter logs.
- [x] **Pin native global source set.** Read both `opencode.json` and `opencode.jsonc` under effective `OPENCODE_CONFIG_DIR`, otherwise `${XDG_CONFIG_HOME}/opencode`, otherwise `${HOME}/.config/opencode`; also the macOS system directory's two files and the first present user/system `ai.opencode.managed.plist` matching upstream discovery. Fingerprint missing states too. The 2.1.4 and 2.2.0 pinned `packages/core/src/config/discovery.ts` files were inspected during planning and define the same source names and macOS system/MDM paths; do not introduce a speculative profile fork. Leave project files and transitive references to native merging/reload.
- [x] **Pin exact normalization.** Remove keys with `MUXHAVEN_` prefix and exactly `_`, `SHLVL`, `PWD`, `OLDPWD`, `TERM`, `COLORTERM`, `TERM_PROGRAM`, `TERM_PROGRAM_VERSION`, `WINDOWID`, `OPENCODE_CLI_CONFIG_CONTENT`, `OPENCODE_TUI_CONFIG`, `OPENCODE_PASSWORD`, `OPENCODE_SERVER_PASSWORD`, `OPENCODE_PTY_HANDOFF`. The latter CLI fields belong to each client; credentials/handoff are supplied by this owner. Retain every other environment key, including PATH, ZDOTDIR, provider variables and unknown names. Resolve supported relative config/storage paths and relative PATH entries against original cwd before choosing a stable HOME-based server cwd. Cover every exclusion and retained category in equality tests.
- [x] **Observe GREEN.** Run the filter, then `swift build`.
- [x] **Commit exact task files** as `feat(host): identify compatible OpenCode service configurations`.

### Task 3: Own a native service process through its stdin lease

**Files:** Create `Packages/MuxHavenHost/Sources/MuxHavenHost/Harness/OpenCodeServiceProcess.swift`, `Packages/MuxHavenHost/Tests/MuxHavenHostTests/OpenCodeServiceProcessTests.swift`, and `Packages/MuxHavenHost/Tests/MuxHavenHostTests/Support/OpenCodeServiceFixture.swift`.

**Interfaces:** Host-only `OpenCodeServiceProcess.start(snapshot: OpenCodeServiceSnapshot, until: ContinuousClock.Instant) async throws -> OpenCodeServiceProcess`; `endpoint: OpenCodeServiceEndpoint` available after successful start; `exited: AsyncStream<Int32>`; `stop() async throws`. Task 7 later adds the native interruption operation; introduce no unimplemented method here.

**Test boundary:** `OpenCodeServiceFixture.make(mode: String) throws -> OpenCodeServiceFixture` creates a 0700 temp HOME/XDG/project and an executable Python stdlib fake provider; `environment`, `executable`, `root`, `events() throws -> [String]`, and `close() async throws` manage only those owned resources. Modes `ready`, `slow`, `bad-ready`, `wrong-version`, `bad-auth`, `flood`, `exit-early`, `ignore-eof` drive the real production process code; no live accounts.

- [x] **Write RED tests.** `readyRequiresAuthenticatedExactVersion`, `stdinEOFEndsOwnedService`, `failedReadinessReapsChild`, `outputFloodDoesNotBlockOrGrowRetention`, `unrelatedExecCannotInheritLeaseWriter`. Assert exact child argv `serve --stdio --hostname 127.0.0.1 --port 0`; readiness rejects nonloopback URLs/redirects, version mismatch and auth failure. The server launch environment contains no integration marker or generated TUI overlay; argv/public diagnostics contain no password. Actual upstream tool-environment handling is native acceptance, not something a fake server can prove. A separate controlled process cannot keep the server alive after its owner's exit.
- [x] **Observe RED.** Run `swift test --filter OpenCodeServiceProcessTests`.
- [x] **Implement owned launch/lifecycle.** Spawn off UI/terminal queues with CLOEXEC pipes and a 32-byte random password. Retain the owned child/reaper and serialize signaling with reaping; never signal a PID after ownership has ended. Drain stdout/stderr continuously while retaining at most 16 KiB per stream; readiness is a bounded JSON line. Authenticate `/api/info`, require reported exact version, and reject redirects or changed endpoints. Use the production deadline/grace periods from Global Constraints. Keep logs private and return typed errors.
- [x] **Observe GREEN.** Rerun the filter plus `swift build`.
- [x] **Commit exact task files** as `feat(host): own native OpenCode service process lifetimes`.

### Task 4: Coalesce startup and track per-launch service leases

**Files:** Create `Packages/MuxHavenHost/Sources/MuxHavenHost/Harness/OpenCodeServiceRegistry.swift` and `Packages/MuxHavenHost/Tests/MuxHavenHostTests/OpenCodeServiceRegistryTests.swift`.

**Interfaces:** `actor OpenCodeServiceRegistry`; `init(hostGeneration: UUID)`; `reserve(requestID: UUID, acquire: OpenCodeServiceAcquire, snapshot: OpenCodeServiceSnapshot, at: ContinuousClock.Instant) async throws -> OpenCodeServiceTicket`; `awaitReady(_ ticket: OpenCodeServiceTicket) async throws -> URL`; `bind(_ ticket: OpenCodeServiceTicket, process: OpenCodeServiceClientIdentity) async throws -> OpenCodeServiceEndpoint`; `release(_ ticket: OpenCodeServiceTicket) async throws`; `cancel(requestID: UUID) async`; `shutdown() async`. This task defines Host-only `OpenCodeServiceClientIdentity: Equatable, Sendable` with `pid: Int32`, `startedSeconds: UInt64`, `startedMicroseconds: UInt64` alongside the registry; Task 5 supplies the OS-verified value. Registry tests may construct synthetic identity values at that external boundary. Use a `starting/ready/stopping/failed` entry and `reserved/bound/released` lease state; keep shutdown joining/idempotence explicit.

- [x] **Write RED tests.** `concurrentSameKeyStartsExactlyOneProcess`, `cancelOneWaiterKeepsAnotherStartup`, `allCancelledStartupLeavesNoChild`, `changedConfigKeepsBusyOldGeneration`, `lateReleaseCannotStopNewGeneration`, `lastLeaseStopsWithoutIdleCache`. Use Task 3's external fixture and assert `#expect(a.serviceGeneration == b.serviceGeneration)` and `#expect(try fixture.events().filter { $0 == "start" }.count == 1)` for two compatible clients. Duplicate acquire request IDs reuse one reservation only for identical authorized launch data; a changed body with the same ID is rejected.
- [x] **Observe RED.** Run `swift test --filter OpenCodeServiceRegistryTests`.
- [x] **Implement registry.** Reserve before awaiting; cap total reservations/bindings at 32; start each key only once. Store task continuations/cancellation so caller cancellation never cancels a shared startup with another lease. Expire abandoned reservations at 35 seconds; bind validates every ticket generation and launch. When the last lease leaves, remove the entry from reuse before stopping it. Shutdown joins every owned start/stop; a late callback cannot resurrect an entry.
- [x] **Observe GREEN.** Run `swift test --filter 'OpenCodeServiceRegistryTests|OpenCodeServiceProcessTests'` and `swift build`.
- [x] **Commit exact task files** as `feat(host): share OpenCode services across compatible launches`.

### Task 5: Expose a private authenticated launch broker

**Files:** Create Host `StatusIngress/OpenCodeServiceServer.swift`, `Harness/OpenCodeClientProcess.swift`, Ingress `OpenCodeServiceClient.swift`, Host tests `OpenCodeServiceServerTests.swift`, `OpenCodeClientProcessTests.swift`, and Ingress test `OpenCodeServiceClientTests.swift`; modify Host `HostRuntime.swift` and Core `StatusIngressMessage.swift` only for runtime/environment wiring.

**Interfaces:** `OpenCodeServiceServer(socketURL: URL, registry: OpenCodeServiceRegistry, authorize: @escaping @Sendable (OpenCodeServiceAcquire, OpenCodeServiceClientIdentity) async throws -> OpenCodeServiceSnapshot)`, `start() throws`, `stop() async`; `OpenCodeServiceClient.request(_ request: OpenCodeServiceRequest, to socketURL: URL, until deadline: ContinuousClock.Instant) throws -> OpenCodeServiceResponse`; Host-side callers use the registry directly, keeping blocking socket I/O out of actors/terminal queues. `OpenCodeClientProcess.identity(ofPeer descriptor: Int32) throws -> OpenCodeServiceClientIdentity`; `observeExit(of: OpenCodeServiceClientIdentity, onExit: @escaping @Sendable () -> Void) throws -> OpenCodeClientProcess`; `cancel()`.

`HostRuntime` adds `generation: UUID`, `openCodeServiceSocket: URL` using short child name `g`, and `authorizeServiceLaunch(_ acquire: OpenCodeServiceAcquire, peer: OpenCodeServiceClientIdentity) async throws -> OpenCodeRuntime`. Each terminal gets an identity-pinned 0600 `opencode-service-auth.json` containing only generation/authorization UUID. Register its PTY process identity after successful spawn using SwiftTerm's public `shellPid` on the existing terminal queue; wake any in-flight authorization once that registration resolves. Preparation receipts must match the terminal's private directory and bridge.

- [x] **Write RED tests.** `foreignPeerAndCrossTerminalTicketCannotBind`, `replacedSocketAndRuntimeDirectoryAreRejected`, `partialOversizedAndUnknownFramesCloseOnlyPeer`, `peerExitReleasesOnlyItsLease`, `reusedPIDCannotBindOrTriggerRelease`. Exercise real AF_UNIX sockets, same-owner checks, `LOCAL_PEERPID`, launch authorization, bounded ancestry to the owned PTY and start-time rechecks; fake only the OS boundary when another UID is unavailable. Test EOF during await as cancellation, `execClosesControlSocketWithoutReleasingBoundLease`, 32-peer admission, and shutdown with outstanding waits. A rejected stale ticket must return `.failure(.wrongGeneration)` without credentials.
- [x] **Observe RED.** Run `swift test --filter 'OpenCodeServiceServerTests|OpenCodeClientProcessTests|OpenCodeServiceClientTests|HostRuntimeTests'`.
- [x] **Implement broker.** Reuse `IngressSocket` and pinned directory primitives; do not relax the old event server's framing/admission. Decode the Core wire, independently validate the runtime receipt/executable identity, and authorize a live terminal before reserving. Read peer identity from the socket, activate its exit watcher before returning bind credentials, and recheck identity to close PID reuse races. Never `waitpid` a borrowed helper/TUI. Keep awaits asynchronous, close only owned descriptors and release only unbound reservations on disconnect. A successful bind transfers lifetime to the process-exit watcher; exec closing its CLOEXEC control socket must not release that bound lease.
- [x] **Observe GREEN.** Repeat filters plus `swift build`.
- [x] **Commit exact task files** as `feat(ingress): broker private OpenCode service leases`.

### Task 6: Prepare and execute clients without extending legacy deadlines

**Files:** Modify `Apps/MuxHavenHook/main.swift`, Ingress `OpenCodeExecution.swift`, `HarnessLaunchArguments.swift`, `OpenCodeInvocation.swift`; add `OpenCodeSharedExecution.swift` alongside `OpenCodeExecution.swift` if needed to keep legacy receipts unchanged; extend Ingress `OpenCodeCLIConfigurationTests.swift` and Host `HookExecutableTests.swift`, `OpenCodeV2LaunchTests.swift`.

**Interfaces:** New hook commands `opencode-launch-v3 <executable> -- <user argv>` and `opencode-exec-v3 <bridge-id> -- <executable> <user argv>`. Add `HarnessLaunchArguments.makeSharedOpenCode(terminalID: TerminalSessionID, terminalDirectory: URL, hookExecutable: URL, environment: [String: String]) throws -> Result`: reuse the existing v2 bridge preparation, return empty base argv and no port, and let final exec append the verified endpoint. Preparation keeps the original 3-second budget and emits the current NUL fields with `revision=3`; it contains no endpoint credentials. `OpenCodeSharedExecution.file(runtime: OpenCodeRuntime, bridge: UUID, directory: URL) throws -> GeneratedFile` writes identity/bridge metadata only. `read(bridge: UUID, directory: IngressDirectory, until: ContinuousClock.Instant) throws -> OpenCodeRuntime` revalidates it. `execute(bridge: UUID, executable: URL, arguments: [String], environment: [String: String], directory: IngressDirectory, serviceSocket: URL, until: ContinuousClock.Instant) throws -> Never` verifies the receipt, acquires/awaits/binds through Task 5, sets scoped credentials and execs the same verified executable. Task 6 leaves legacy command selection unchanged while testing v3 independently. Task 8 switches managed v2 wiring, retains the old commands only for v1, and makes their recognized-v2 invocation fail clearly rather than injecting standalone.

- [x] **Write RED tests.** `v3PreparationFinishesBeforeSlowServiceReadiness`, `v3ExecUsesServerAndActualOwnerPID`, `killedAfterReserveOrBindDoesNotLeakLease`, `explicitNativeModesPassThroughUnchanged`. Assert `argv == ["--server", endpointURL, "--prompt", "serve \"雪\""]` for a synthetic executable; test prompt/directory values named `serve`, spaces/newlines, unknown syntax, duplicate/replayed receipts, and `--standalone`/`--server` pass-through. Verify no credential in stdout/argv and the PID remains unchanged across exec.
- [x] **Observe RED.** Run `swift test --filter 'HookExecutableTests|OpenCodeCLIConfigurationTests|OpenCodeV2LaunchTests'`; make the failure specifically missing v3 behavior.
- [x] **Implement v3 preparation/final exec.** Keep plugin list preservation and executable/file identity rechecks. Acquire only after the prepared helper is running under its PTY; await service readiness inside the helper's separate 30-second phase, so GUI RPC and terminal queues do not wait on server startup. Bind before exec; set both endpoint password variable aliases to the generated credential only in this exec environment. Announce existing `start-v2` only after readiness/bind, preserving launch/owner/session checks. Emit bounded typed startup failures without claiming a turn outcome. Add no global service or shell-file mutation.
- [x] **Observe GREEN.** Rerun `swift test --filter 'HookExecutableTests|OpenCodeCLIConfigurationTests|OpenCodeV2LaunchTests'` and `swift build`.
- [x] **Commit exact task files** as `feat(opencode): execute managed TUIs against shared service endpoints`.

### Task 7: Preserve exclusive task cleanup and status attribution

**Files:** Create Host `Harness/OpenCodeServiceClaims.swift`, `OpenCodeServiceClaimsTests.swift`, `OpenCodeServiceCleanupTests.swift`; modify Host `Harness/OpenCodeBridgeState.swift`, `Status/TerminalStatusRouter.swift`, `Terminal/HostedTerminal.swift`, `Harness/OpenCodeServiceRegistry.swift`, `Harness/OpenCodeServiceProcess.swift`; change embedded bridge/Core snapshot only if an additional bounded structural observation is actually required, with corresponding Node/codec tests.

**Interfaces:** `OpenCodeServiceClaims.observe(ticket: OpenCodeServiceTicket, report: OpenCodeBridgeSnapshot, at: ContinuousClock.Instant)` accepts only reports already validated by `OpenCodeBridgeState.apply`; `monitoringLost(ticket: OpenCodeServiceTicket)`; `remove(ticket: OpenCodeServiceTicket)`; `cleanupTargets(ending: Set<UUID>, live: Set<UUID>, at: ContinuousClock.Instant) -> OpenCodeServiceCleanupDecision`. Decision is an `Equatable, Sendable` enum with `.exclusive([HarnessSessionID])` or `.unconfirmed`; it contains no title/transcript. Registry adds `observe(ticket: OpenCodeServiceTicket, report: OpenCodeBridgeSnapshot, at: ContinuousClock.Instant) async`, `monitoringLost(ticket: OpenCodeServiceTicket) async`, `end(_ tickets: Set<OpenCodeServiceTicket>) async throws`. Add `OpenCodeServiceProcess.interrupt(_ root: HarnessSessionID, until: ContinuousClock.Instant) async throws -> Bool` for typed `/api/session/:id/interrupt` requests, with an explicit two-second request deadline.

- [x] **Write RED tests.** `sameConversationInTwoClientsSurvivesOneEnd`, `routeSwitchRetainsStillActiveRootClaim`, `unboundFirstTurnCannotAuthorizeInterrupt`, `staleBridgeSequenceAndGenerationCannotCancel`, `unknownSurvivingClientReturnsCleanupUnconfirmed`, `endAllClosesOnlyOwnedGroup`. Require complete accepted evidence no older than the existing 15-second bridge-health window from every surviving lease before establishing exclusivity; keep a conservative set of roots observed during each live launch, not only the selected route. Assert rejected snapshots produce zero interrupt calls and no fabricated completion; unknown ownership must yield `#expect(decision == .unconfirmed)`. Include a two-child fixture whose client exits unexpectedly while the other remains live.
- [x] **Observe RED.** Run `swift test --filter 'OpenCodeServiceClaimsTests|OpenCodeServiceCleanupTests|OpenCodeBridgeTests|OpenCodeTurnMonitoringTests'`; run matching Node tests if production JS changes.
- [x] **Implement validated claims/cleanup.** Publish typed accepted reports off the terminal queue to the registry. Route bound process-exit releases through the same End cleanup, while pre-bind cancellation only drops its reservation; coalesce duplicate End/exit callbacks so an interrupt is issued at most once. A monitoring gap/incomplete unknown live client blocks speculative cancellation. Interrupt only roots exclusively claimed by ending leases and confirm the native response; an idle no-op is not a completed result. Recheck claim/service generations before applying completion of an async interrupt. End-with-unconfirmed-cleanup reports failure through existing termination error handling; it does not announce success. Last lease/all-group End closes the exclusively owned server even when root attribution is unavailable. Preserve independent current activity, attention, monitoring and last-turn result.
- [x] **Observe GREEN.** Repeat filters, Node tests if changed, and `swift build`.
- [x] **Commit exact task files** as `fix(opencode): preserve task ownership when shared clients end`.

### Task 8: Switch both launch paths and gate older Hosts

**Files:** Modify Host `LocalTerminalHost.swift`, `HostRuntime.swift`, `Terminal/HostedTerminal.swift`, `ShellIntegration/ZshIntegration.swift`, `Harness/HarnessAdapter.swift`, `Harness/OpenCodeRecovery.swift`, `Service/HostWire.swift`, `Service/HostRPCServer.swift`, `Service/RemoteTerminalHost.swift`, `Persistence/PersistentTerminalHost.swift`; Core `RuntimeBuildIdentity.swift`, `OpenCodeLaunchProfile.swift`; App `Strings.swift`, both `Resources/{en,zh-Hans}.lproj/Localizable.strings`; extend Host `OpenCodeV2LaunchTests.swift`, `ZshIntegrationTests.swift`, `HostRPCTests.swift`, `HostRuntimeTests.swift`, `OpenCodeV2RecoveryTests.swift`, `OpenCodeRecoveryTests.swift`, `OpenCodeManagedResumeTests.swift`, Core `StatusCompatibilityTests.swift` and Mac `LaunchCancellationTests.swift`, `BackgroundHostUpdateTests.swift`, `LocalizationTests.swift`.

**Interfaces:** Add `HostHello.openCodeSharedServiceRevision: Int?` and `HostRuntimeInfo.openCodeSharedServiceRevision: Int?` with nil-compatible decoding/defaulted initializers. New Host reports 1. Keep `openCodeLaunchRevision: 3` for its established purpose. Extend `validateOpenCodeLaunch` to require shared capability for verified v2 and unknown-version managed GUI OpenCode creation; known v1 recovery retains the established gate. Conservative unknown-version gating occurs before sending create/recover and allocating a PTY. Extend `OpenCodeLaunchIssue` and `Strings.openCodeLaunchIssue` with the following exact English/Chinese messages (raw issue strings remain English, as in existing launch errors):

| Case | English | Simplified Chinese |
| --- | --- | --- |
| `sharedServiceUnavailable` | OpenCode shared service is unavailable; retry or update the background Host | OpenCode 共享服务不可用，请重试或更新后台 Host |
| `serviceStartupTimedOut` | Starting the shared OpenCode service timed out; retry without ending other sessions | OpenCode 共享服务启动超时，请重试，无需结束其他会话 |
| `sharedCleanupUnconfirmed` | Some OpenCode work could not be safely ended; other sessions were preserved | 部分 OpenCode 任务无法安全结束，其他会话已保留 |

- [x] **Write RED tests.** `directAndIntegratedLaunchesShareSameRegistry`, `oldHostRefusesManagedCreateBeforePTY`, `oldHelloStillDecodesAndExistingTerminalsWork`, `slowStartupDoesNotStartMonitoringEarly`, `recoveryAcquiresCurrentServiceWithoutPersistedEndpoint`, `launchCancellationCannotEndAnotherClient`. Parameterize direct/integrated paths, 2.1.4/2.2.0 and saved/default configuration. Assert no endpoint/password/ticket is serialized in retained session records and no new bridge status is attributed to another terminal.
- [x] **Observe RED.** Run `swift test --filter 'OpenCodeV2LaunchTests|ZshIntegrationTests|HostRPCTests|HostRuntimeTests|OpenCodeV2RecoveryTests|StatusCompatibilityTests|LaunchCancellationTests|LocalizationTests'`.
- [x] **Wire registry/broker into each Host lifetime and shutdown.** Export only the broker socket path plus existing private terminal context. Select v3 helpers for new managed v2 launches in both direct and shell paths, and delegate the v2 branch of the common generator to the shared preparation from Task 6. Remove automatic standalone generation entirely; the old v2 helper entry rejects recognized-v2 launches with a clear compatibility error. Suppress early directStart until final bind. Plain v1 still takes its existing launch/port path. Missing v3 support in a managed new path is a clear older-Host error; it cannot silently reenter the v2 standalone helper.
- [x] **Wire End/quit/recovery and errors.** Do not block terminal queues on service waits or interruption; join cleanup through Host async lifecycle. New requests cannot silently update a running Host. Add English/Chinese copy through Strings for actionable App errors and retain English typed helper diagnostics as the existing CLI contract. Do not expose passwords or internal key digests in Settings.
- [x] **Observe GREEN.** Repeat filters plus `swift build --product MuxHavenMac`.
- [x] **Commit exact task files** as `feat(opencode): enable shared services for managed v2 launches`.

### Task 9: Prove native sharing, isolation and resource behavior

**Files:** Extend `scripts/opencode-bridge/real-smoke.py`, `scripts/opencode-bridge/tests/test_real_smoke.py`, `scripts/opencode-bridge/README.md`; create `scripts/opencode-bridge/shared-services.py`, `scripts/opencode-bridge/tests/test_shared_services.py`; add Host `OpenCodeSharedServiceLifecycleTests.swift` for application/Host failure cases.

**Interfaces:** New smoke scenarios `shared-services` and `configuration-isolation`, retaining explicit `--host`, `--opencode`, `--expect-version`. `shared-services.py` accepts explicit `--baseline-host`, `--candidate-host`, `--opencode`, `--expect-version` and writes sanitized result JSON plus private raw evidence under a fresh external 0700 temporary root. No real account or personal Host namespace is accepted.

- [x] **Write RED offline tests.** `refusesPersonalPathsAndUnverifiedRuntime`, `threeClientsRequireOneCandidateService`, `sameDirectoryDifferentConfigsRemainIsolated`, `fixtureProjectConfigKeepsNativePrecedence`, `cleanupJoinsOnlyOwnedHandles`, `summaryNeverIncludesCredentials`. Verify sanitized HOME/XDG/env and loopback fixture model; source edits create a new candidate service while old clients remain live. Treat trust/login/global-setting prompts as blocked steps rather than automatically answering them.
- [x] **Observe RED.** Run `python3 -B -m unittest discover -s scripts/opencode-bridge/tests -v` and `swift test --filter OpenCodeSharedServiceLifecycleTests`.
- [x] **Implement native runner and measurements.** Create three TUIs in distinct disposable projects with the same config, then two config choices in the same project and a fresh first turn; compare effective synthetic provider markers, actual service/client process topology and independently attributed statuses. Exercise detach/focus/resize, one-client End, same-session two-client End, last-client exit, Host normal shutdown and controlled Host crash. Verify every owned service exits after writer EOF, including while another unrelated test child is alive.
- [x] **Run a bounded baseline/candidate comparison.** Use the same exact OpenCode runtime, configuration and synthetic workload; capture complete owned process-family physical footprint and idle CPU at 10 one-second samples after readiness, then one fixture turn and cleanup. Report raw sample counts/median/range and child counts; make no predetermined percentage claim. The baseline is a private build at plan parent `89aca21`, never the installed personal Host. Missing supported runtime binaries remain `notRun`; do not install/downgrade global providers for the matrix.
- [x] **Observe GREEN.** Rerun offline/Swift lifecycle tests and execute isolated native scenarios for available supported versions.
- [x] **Commit only sanitized tooling** as `test(opencode): verify native shared service isolation and lifetimes`.

### Task 10: Complete integrated verification and publish bounded evidence

**Files:** Modify `README.md`, update this plan's checkboxes using observed evidence, and create `docs/superpowers/reports/2026-10-29-opencode-shared-services-acceptance.md`. Change app/release assembly source lists only if a real build failure proves the new source files are omitted, and then test the owning packaging/release scripts. The existing Xcode project uses no per-file entries for these sources, so do not add a source-list workaround without evidence.

- [x] **Run full Swift checks at repository root.** Execute `swift test`, `swift build`, `swift build --product MuxHavenMac`; inspect complete final results. Fix task-caused regressions and retain exact blocked/skipped native tests. A focused pass does not replace this suite.
- [x] **Run bridge and smoke checks.** Execute `node --test scripts/opencode-bridge/bridge.test.mjs` and `python3 -B -m unittest discover -s scripts/opencode-bridge/tests -v`. Native fixture evidence from Task 9 must use this final source revision, or be rerun if later fixes affect it.
- [x] **Check app assembly.** Run `bash scripts/app/test-build-app.sh` only with this worktree's output bundle unused. Respect any running-bundle/Host refusal; do not bypass it or stop the user's busy Host. If release source manifests change, run `python3 -m unittest discover -s scripts/release/tests -v` and affected runbook checks. No installation, publishing or personal Host replacement is part of this plan.
- [x] **Review the whole immutable branch.** Verify the complete diff against the approved spec, especially cancellation authority, environment compatibility, same-config coalescing and secret handling. Use the user-selected execution workflow's review requirement; no unsolicited separate user chat. Address findings before completion.
- [x] **Write bounded acceptance and README claims.** Separate unit/offline tests, native fixture behavior, measured resource results, real-provider checks and physical IME/keyboard/window acceptance. Record skipped/blocked cases and exact cleanup failures. Do not claim a new build is installed or active. Link the new report instead of copying changing results into AGENTS.md.
- [x] **Verify and commit docs.** Run `git diff --check`, verify local references, and commit as `docs: record shared OpenCode service validation`. Report candidate revision, checks, resource measurements and any remaining acceptance; keep the worktree available for review.

## Self-review and execution handoff

Spec coverage: sharing/freshness -> Tasks 2/4/9; ownership/process death -> Tasks 3/4/5/9; authenticated launch and deadlines -> Tasks 1/5/6; safe task End and status -> Task 7; direct/zsh/recovery/old Host -> Task 8; resource evidence and packaging -> Tasks 9/10. Review Focus items all have named tests above.

The user approved Native execution and implementation is recorded above. The linked acceptance report owns the current validation evidence and remaining acceptance. No installed App update, personal Host replacement or release was performed.

Recommended execution: **Native**, implementing tasks sequentially in this chat, because the process, broker and final-exec interfaces are tightly coupled and the branch needs one coherent integration pass. **Subagent-driven** is available if the user prefers per-task independent reviews. Follow the chosen skill's review requirements; do not assume execution-method approval from written-design approval.


Planning references for the native configuration source set: [2.1.4 discovery](https://github.com/anomalyco/opencode/blob/v2.1.4/packages/core/src/config/discovery.ts), [2.2.0 discovery](https://github.com/anomalyco/opencode/blob/v2.2.0/packages/core/src/config/discovery.ts). These source reads are planning evidence, not executed runtime tests.
