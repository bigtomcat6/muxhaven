> **Historical draft note (imported 2026-12-02):** This document was written on the old `feat/paired-device-lan` branch (head `94a8aa3`, based on `9afd3b9`) and describes that branch's full implementation and evidence. It is imported for reference into this public draft trial PR, not as a record of the current public main or of a completed merge. The public baseline `1078d7d` remains authoritative for existing app, wire, and local behavior. This checkpoint ports only self-contained Core/Host contracts, identity, transport, trust, and framing pieces; the owner-integrated gateway, service lifecycle, and UI described below are not present yet. The old branch reported independent code review READY after fixes, but that review and the signed two-Mac acceptance remain historical/deferred and must be repeated against the integrated public code. Remote access is not available on main and this draft does not authorize release or distribution.

# Paired-device LAN Access Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Pair two Macs securely, then view existing MuxHaven terminals and obtain explicitly approved control over an encrypted LAN connection.

**Architecture:** B's existing background Host owns TLS termination, trust, terminal state and one shared control authority. A uses a saved peer identity, a dedicated remote workspace and a restricted attachment client. Identity is independent of address; this delivery implements only LAN connections and typed failures for future route selection.

**Tech Stack:** macOS 26+, Swift tools 6.2 / Swift 6, Network, Security/Keychain, CryptoKit, Swift Certificates, existing SQLite, SwiftTerm, SwiftUI/AppKit and Swift Testing.

**Spec:** [Approved paired-device design](../specs/2026-10-28-paired-device-lan-design.md).

## Global Constraints

- Scope is A accessing B. Pairing is directional; reverse access requires separate approval. Sharing is disabled by default. No public route, relay, SSH, Bonjour/mDNS, account service, remote file access or remote session creation.
- Every cross-Mac application exchange, including pairing, uses TLS 1.3 minimum with early data disabled. No plaintext, certificate-error bypass or automatic identity replacement. Existing same-Mac private Unix IPC is not claimed to be encrypted.
- P-256 private keys remain in Keychain. `DeviceID` is SHA-256 of canonical DER SubjectPublicKeyInfo (SPKI), not certificate DER or raw EC key bytes. No system-wide trust root.
- Invitation lifetime: 120 seconds by B's monotonic clock; secret: 256 random bits; one pending attempt. Control-request lifetime: 30 seconds; one pending request per device/terminal. Wall-clock time checks certificate validity, not invitation/control deadlines.
- Heartbeat interval: 5 seconds; disconnect/revoke after 20 seconds without a valid response. Reconnection starts read-only with a new connection ID, generation check and snapshot. Never replay uncertain input.
- Encoded frame: at most 1 MiB, checked before allocation/decoding. Input operation: at most 64 KiB. Snapshot chunk: at most 256 KiB decoded; one in-progress snapshot per connection; at most 64 MiB decoded total.
- A paged current catalogue retains at most 64 MiB of summed serialized display records per connection, separately from terminal snapshots; retain typed records, publish only complete matching revisions and fail visibly beyond the bound. This is not an exact process-memory guarantee.
- Presentation queue: at most 1 MiB per attachment; input queue: at most 64 KiB per grant. At most four authenticated regular-session clients and two attachments per client. Bound pre-authentication separately; preserve local responsiveness.
- Bind one owner-selected active LAN interface/address; never a wildcard. Persist/reuse the regular port; expose conflicts and endpoint changes. IPv6 link-local scope is resolved on the connecting Mac, not copied as the other Mac's interface index.
- Viewer access cannot input, resize, report focus, mark read, mutate metadata/appearance, create/recover/terminate/forget terminals or maintain the Host. Control binds authenticated device, connection, generation, terminal, attachment, epoch and input sequence.
- Core stays Foundation-only; Host has no AppKit/SwiftUI. Reuse the canonical screen, presentation encoder and renderer. Preserve local wire compatibility, PTY lifetimes, UID checks and private-file protections.
- Remote paths are display strings; no local filesystem/Git probing. Persist trust/settings, not terminal content. English and Simplified Chinese UI use `Strings`. No secrets, invitations or raw terminal content in committed fixtures or logs.
- Read the spec and `AGENTS.md` before execution. Commands run from the nested repository root. Tests use isolated identities/storage/sockets and synthetic shells; preserve real user Hosts and active terminals.

## Review Focus

1. B pairs successfully but A loses the acknowledgement or restarts: recover pending trust through regular mTLS without a second approval or reverse access — Tasks 4/9.
2. Reclaim/revocation races with an awaited PTY write or queued resize: no old-epoch event may enter the PTY after the revocation barrier completes — Task 5.
3. Fragmented frames, partial snapshots and an authenticated slow reader: bounded memory, no corrupt middle-VT drops and no blockage of local terminals — Tasks 6–8.
4. Clock differences, locked Keychain, IPv6 scope and changing interfaces: visible failure, stable identity, no permission broadening/plaintext fallback — Tasks 1–4/10.
5. Identical terminal IDs on different Hosts or closing the remote window: correct window identity, no local path probes, remote termination/read acknowledgement or stale input replay — Tasks 9/11.

---

## Baseline, files and delivery order

Planning baseline: `6abbd4e` on `docs/paired-device-lan-design`; product baseline: `9afd3b9`. This is a plan, not implementation evidence. The documentation branch is now in a separate Git worktree; the primary checkout remains on its externally selected branch. Use this suitable worktree or establish the feature checkout at execution time according to the worktree skill.

At the planning baseline, existing seams were: `HostRPCEngine` in `HostRPCServer.swift` owns the controller map; `RemoteTerminalHost.swift` is actually the local Unix client. `TerminalConnection` buffers without a byte bound and waits for each request. `SessionPresentationStore` performs local Git lookup and metadata writes. These behaviors must not accidentally become network API behavior.

Path prefixes used below expand exactly to:

| Prefix | Repository-relative directory | Responsibility |
| --- | --- | --- |
| `CORE` | `Packages/MuxHavenCore/Sources/MuxHavenCore` | Foundation contracts |
| `HOST` | `Packages/MuxHavenHost/Sources/MuxHavenHost` | Transport, trust, PTYs and arbitration |
| `CORE_TEST` | `Packages/MuxHavenCore/Tests/MuxHavenCoreTests` | Contract tests |
| `HOST_TEST` | `Packages/MuxHavenHost/Tests/MuxHavenHostTests` | Host/security/integration tests |
| `APP` | `Apps/MuxHavenMac` | Device UI and dedicated remote windows |
| `APP_TEST` | `Tests/MuxHavenMacTests` | Native model/attachment tests |

New `CORE/Remote/` files own shared value contracts. New `HOST/Remote/` files each own the named identity/TLS/pairing/wire/gateway/client/lifecycle boundary. One `HOST/Service/HostAccessCoordinator.swift` replaces the current controller map. New `APP/Remote/` files keep remote state out of local `AppModel`. Existing canonical terminal and renderer files receive only the changes needed for these boundaries.

Order: **1 → 2 → 3 → 4**; **5 and 6** follow; **7 after 5**; **8 after 4–7**; **9 and 10 after 8**; **11 after 9/10**; **12 after all**. If the chosen execution method permits parallel work, 5/6 and later 9/10 can proceed independently against frozen interfaces. One integrator owns manifest, Host, local RPC and scene edits. Never create separate controller maps.

Every behavioral task follows named tests → observed red → implementation → focused green → `swift test` and `swift build` before commit. UI changes also require `swift build --product MuxHavenMac`. Assertion snippets specify outcomes; their fixtures belong in the named suite. Stage only the listed files using `git add -- <expanded paths>`; use the supplied commit message. No task commits another worker's changes.

### Task 1: Device, endpoint and protocol contracts

**Files:** Create `CORE/Remote/DeviceAccess.swift`, `CORE/Remote/RemoteSession.swift`, `CORE/Remote/RemoteProtocol.swift`. Test: `CORE_TEST/DeviceAccessTests.swift`, `CORE_TEST/RemoteContractTests.swift`.

**Interfaces:** Produce `DeviceID(spkiSHA256: Data) throws`, `LANEndpoint(address: String, port: UInt16, scope: String?) throws`, `RemoteSessionReference(hostID: UUID, terminalID: TerminalSessionID)`, `TerminalGrid(columns: Int, rows: Int) throws`, and display-only `RemoteSessionDescriptor`. Define `PairingInvitation`, `SavedDevice`, `ControlRequest`, `ControlGrant`, `RemoteInputEvent` (`input(Data)`, `focus(Bool)`, `resize(TerminalGrid)`) and `RemoteConnectionFailure` (`unreachable`, `timeout`, `identityChanged`, `accessDenied`, `incompatible`, `cancelled`, `localUnavailable`). `SavedDevice` holds pin, optional confirmed HostID, label, LAN endpoint and pending/paired state. Define explicitly tagged `RemoteMessage` values with request/connection IDs, generation, sequence and bounded payloads; never encode an authorization context.

- [x] Write `rejectsInvalidEndpointAndPin`, `keepsIdentityAcrossAddressChanges`, `isolatesHostSessionReferences`, `projectsOnlyDisplayFields`, and `roundTripsExplicitMessageTags`:
  ```swift
  #expect(throws: (any Error).self) { try LANEndpoint(address: "0.0.0.0", port: 9000, scope: nil) }
  #expect(throws: (any Error).self) { try DeviceID(spkiSHA256: Data(repeating: 0, count: 31)) }
  #expect(referenceOnA != referenceOnB)
  #expect(encodedCatalogueKeys.isDisjoint(with: ["environment", "argv", "configuration", "executable", "recovery"]))
  ```
- [x] Run `swift test --filter 'DeviceAccessTests|RemoteContractTests'`; expect missing symbols initially, then failing contract assertions.
- [x] Implement those contracts: numeric unicast IPv4/IPv6, port 1–65535, required link-local scope, no wildcard/multicast/DNS names. Separate local interface selection from invitation scope; test B's scope absent on A, requiring A's interface selection. Define version-1 tags for hello/catalogue/history/preview/attach/detach/snapshot/delta/request-control/release/input/ack/heartbeat/error. Bound history pages to 100 records, preview to 200 lines and labels to 256 UTF-8 bytes. Use existing terminal size limits. Preserve status evidence semantics in the projection. Unknown tags never map to local operations; typed failures do not implement fallback.
- [x] Run focused/full Swift checks; expect PASS and Foundation-only Core imports.
- [x] Commit listed files: `git commit -m "feat(remote): define device and LAN protocol contracts"`.

### Task 2: Persistent Keychain identity and certificate interoperability

**Files:** Modify `Package.swift`, `Package.resolved`; update `release/MuxHaven.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved` only through required resolution. Create `HOST/Remote/DeviceIdentityStore.swift`, `HOST/Remote/DeviceCertificate.swift`. Test: `HOST_TEST/DeviceIdentityTests.swift`.

**Interfaces:** `DeviceIdentityStore.loadOrCreate(namespace: String) throws -> DeviceTLSIdentity`; `renew(namespace: String, now: Date) throws -> DeviceTLSIdentity`; `DeviceTLSIdentity` exposes `deviceID: DeviceID`, `certificateDER: Data`, `identity: SecIdentity` within macOS Host code. `DeviceCertificate.deviceID(certificateDER: Data) throws -> DeviceID`. Security/Network types never enter Core.

- [x] Write `identitySurvivesReloadAndRenewal`, `hashesCanonicalSPKINotCertificate`, `doesNotReplaceIdentityOnKeychainError`, and `rejectsInvalidCertificateUsage`:
  ```swift
  #expect(reloaded.deviceID == original.deviceID && renewed.deviceID == original.deviceID)
  #expect(renewed.certificateDER != original.certificateDER)
  #expect(keyCreationsAfterLockedKeychain == 0 && privateKeyWasExported == false)
  ```
- [x] Run `swift test --filter DeviceIdentityTests`; expect missing implementation/failing lifecycle behavior. Real Keychain tests use unique tags and clean only their own items.
- [x] Pin [Swift Certificates 1.21.1](https://github.com/apple/swift-certificates/releases/tag/1.21.1) exactly; inspect resolved transitive versions. Its [public `Certificate.PrivateKey(SecKey)` initializer](https://github.com/apple/swift-certificates/blob/1.21.1/Sources/X509/CertificatePrivateKey.swift) signs without exporting the key; its tools version is 6.1. Use `SecKeyCreateRandomKey` for permanent P-256; generate/store a self-signed v3 certificate with digital-signature usage and client/server-auth EKUs; obtain `SecIdentity`. Use 365-day validity and renew within 30 days of expiry using the same key. Peers still reject expired/not-yet-valid certificates.
- [x] Persist the public SPKI enrollment marker in protected namespace settings before reporting identity setup complete; first use can create a key, but a missing key after enrollment fails visibly. Existing paired records also prohibit silent key replacement when Keychain state is lost. Verify key/certificate association across restart/renewal. Restrict application-scoped Keychain access to the app and signed Host; never all-applications access or globally trusted certificates. Actual background signed access is a Task 12 gate. Linux builds an unsupported-network path, not alternative TLS.
- [x] Run focused/full Swift checks; expect a real reusable `SecIdentity`, not only an in-memory signing fixture. Dependent session work stops if interoperability fails.
- [x] Commit listed files: `git commit -m "feat(remote): persist device TLS identities in Keychain"`.

### Task 3: Bounded TLS-only transport

**Files:** Create `HOST/Remote/LANTLS.swift`. Test: `HOST_TEST/LANTLSTests.swift`.

**Interfaces:** `LANTLS.connect(endpoint: LANEndpoint, identity: DeviceTLSIdentity, expectedPeer: DeviceID) async throws -> TLSChannel`; `LANTLS.listen(binding: LANListenerBinding, identity: DeviceTLSIdentity, policy: TLSAdmissionPolicy) async throws -> TLSListener`. `LANListenerBinding(address: String, port: UInt16?, interface: String) throws` permits nil only for kernel port allocation; `boundEndpoint` always contains the actual nonzero port. A concrete connecting `LANEndpoint` continues to reject port zero. `TLSChannel` owns authenticated peer evidence and `read(maxBytes: Int) async throws -> Data?`, `write(_ bytes: Data) async throws`, `close() async`; `TLSListener` exposes `boundEndpoint: LANEndpoint`, `acceptNext() async throws -> TLSChannel?`, `stop() async`. `TLSAdmissionPolicy` separates pairing-certificate validation from registered-peer validation; no public accept-all callback. A narrow current-trust lookup connects Task 4, initially supplied by a test fixture.

- [x] Write `rejectsPlaintextOldTLSWrongPinAndBadCertificate`, `requiresClientProofOfPossession`, `neverSendsApplicationBytesBeforeTLSReady`, `preauthFloodIsBounded`, and `earlyDataIsDisabled`:
  ```swift
  #expect(sessionDispatchCount == 0) // plaintext, TLS 1.2, wrong pin, missing/expired/wrong-usage certificate
  #expect(sentBeforeValidatedHandshake == 0 && earlyDataEnabled == false)
  #expect(maximumConcurrentHandshakes <= 8 && handshakeTimedOutAfterSeconds == 10)
  ```
- [x] Run `swift test --filter LANTLSTests`; expect absent transport, then failing negative-handshake cases.
- [x] Implement minimum TLS 1.3, no early data, required client certificate and validation before application delivery. Prefer `NetworkConnection`/`NetworkListener`; if they cannot express exact binding or allocation bounds, contain `NWConnection`/`NWListener` behind these interfaces and record the specific limitation. Pairing validates certificate structure/algorithm/usage/validity and TLS key possession without granting session trust; regular channels additionally require registered SPKI. Recheck current trust when handing a ready channel to the gateway. Never fall back to TCP after TLS failure.
- [x] Cap handshakes at eight per `TLSListener` with a ten-second deadline, separately from four established TLS channels per listener. The regular listener and one temporary invitation listener may coexist: their combined application admission is at most sixteen pending handshakes plus four pairing and four regular established channels; regular session viewers remain capped at four. This does not bound the kernel listening backlog or exact whole-process memory. Bound the chain to one self-signed leaf of at most 16 KiB. Verify explicit address/interface binding, cancellation and close cleanup with real loopback TLS; loopback endpoints are test-only. Reject an unknown or revoked regular peer before application dispatch.
- [x] Run focused/full Swift checks; expect real pinned mutual TLS and rejected negative cases. Record the negotiated TLS version; checking configuration constants alone is insufficient.
- [x] Commit listed files: `git commit -m "feat(remote): require authenticated TLS 1.3 for LAN transport"`.

### Task 4: Encrypted pairing, durable trust and revocation

**Files:** Create `HOST/Remote/RemoteAccessStore.swift`, `HOST/Remote/PairingCoordinator.swift`. Test: `HOST_TEST/PairingTests.swift`, `HOST_TEST/RemoteAccessStoreTests.swift`.

**Interfaces:** `RemoteAccessStore.savedDevices() throws -> [SavedDevice]`, `savePending(_ invitation: PairingInvitation) throws -> SavedDevice`, `confirmPeer(_ id: DeviceID, hostID: UUID) throws`, `updateEndpoint(_ id: DeviceID, endpoint: LANEndpoint) throws`, `setLabel(_ id: DeviceID, label: String) throws`, `isTrustedInbound(_ id: DeviceID) throws -> Bool`, `commitPairing(attemptID: UUID, peer: DeviceID, label: String) throws`, `revokeInbound(_ id: DeviceID) throws`, `forgetOutbound(_ id: DeviceID) throws`. `PairingCoordinator.begin(endpoint: LANEndpoint) async throws -> PairingInvitation`, `approve(attemptID: UUID, peer: DeviceID) async throws`, `reject(attemptID: UUID) async throws`, `cancel() async`. Pairing consumes TLS-authenticated evidence; approval is exposed only through local-owner administration.

- [x] Write `pairsOnlyExactApprovedTLSKey`, `expiresOnceUsingMonotonicTime`, `lostAcknowledgementRecoversWithoutSecondApproval`, `crashBeforeCommitDoesNotCreateTrust`, `revocationWinsHandshakeRace`, and `unsafeTrustFilesFailClosed`:
  ```swift
  #expect(invitationSecret.count == 32 && approvedAt119Seconds && rejectedAt120Seconds)
  #expect(approvalCountAfterLostAckRecovery == 1 && inboundTrustOnA == false)
  #expect(sessionRequestsOnPairingListener == 0 && trustedAfterFailedTransaction == false)
  ```
- [x] Run `swift test --filter 'PairingTests|RemoteAccessStoreTests'`; expect absent storage/state machine or failing transitions.
- [x] Implement a private SQLite store beside Host settings with owner-only directories/files, no-follow validation and identity checks consistent with runtime storage. One transaction records inbound trust and consumed attempt ID before ACK; never store the raw secret. Host-owned attempt/secret/deadline expire on restart. Do not reuse the launch-scoped private writer's 64 KiB assumptions for a database. Corrupt/unavailable storage fails closed, not as a successful empty trust reset.
- [x] Open a temporary TLS listener, generate the 256-bit secret using system randomness, use a constant-time secret comparison, allow one pending key-bound attempt and at most five invalid-secret attempts per invitation. Close on limit/expiry/cancel/success. A pins B before sending the secret and persists pending state before transmission. Promote only after ACK or successful regular mTLS hello from the pinned device. Bound invitation import to 8 KiB; parse locally, never fetch URLs/log secrets/send analytics. Explicit copy/import uses a trusted encrypted or out-of-band transfer channel.
- [x] Revoke installs an in-memory deny barrier immediately, closes connections/grants through Task 8, and persists denial before reporting success. Persistence failure keeps LAN access disabled and visible. Forgetting B on A closes A's connection without claiming B revoked A. Test duplicate/stale approvals, key substitution, concurrent attempts, clock differences and transaction crashes.
- [x] Run focused/full Swift checks; expect PASS including real pairing TLS followed by regular mTLS using test identities.
- [x] Commit listed files: `git commit -m "feat(remote): pair devices with expiring encrypted invitations"`.

### Task 5: One local and remote control authority

**Files:** Create `HOST/Service/HostAccessCoordinator.swift`. Modify `HOST/Service/HostRPCServer.swift`, `HOST/Terminal/HostedTerminal.swift`, `HOST/LocalTerminalHost.swift`, `HOST/Persistence/PersistentTerminalHost.swift`. Test: `HOST_TEST/HostAccessCoordinatorTests.swift`; extend `HOST_TEST/HostRPCTests.swift`.

**Interfaces:** `HostAccessCoordinator.attach(peer: HostPeer, terminalID: TerminalSessionID) async throws -> TerminalAttachment`; `requestControl(peer: HostPeer, attachmentID: UUID) async throws -> ControlRequest`; `approve(requestID: UUID, owner: LocalOwnerContext) async throws -> ControlGrant`; `reclaim(terminalID: TerminalSessionID, owner: LocalOwnerContext) async throws`; `submit(peer: HostPeer, grant: ControlGrant, sequence: UInt64, event: RemoteInputEvent) async throws -> UInt64`; `release(peer: HostPeer, attachmentID: UUID) async`, `detach(peer: HostPeer, attachmentID: UUID) async`, `deny(requestID: UUID, owner: LocalOwnerContext) async throws`, `disconnect(peer: HostPeer) async`. `HostPeer`/`LocalOwnerContext` are internal non-Codable capabilities minted only by verified TLS/UID entry points. Grants carry the full spec binding; accepted sequence means admission, not shell completion.

- [x] Write `viewerNeverWritesEvenWithoutController`, `approvalBindsExactLiveAttachment`, `pendingRequestExpiresAfter30Seconds`, `localReclaimFencesQueuedInput`, `revokeDuringSuspendedWriteCannotRestoreFocus`, and `disconnectPreservesPTY`:
  ```swift
  #expect(viewerPTYWrites == 0 && viewerResizes == 0 && viewerFocusReports == 0)
  #expect(activeControllers.count <= 1 && staleEpochEventsAfterReclaimBarrier == 0)
  #expect(reconnectedAttachment.controlling == false && terminalIDAfterDisconnect == originalTerminalID)
  ```
- [x] Run `swift test --filter 'HostAccessCoordinatorTests|HostRPCTests'`; expect new security cases to fail while existing local behavior passes before refactoring.
- [x] Move the controller map out of `HostRPCEngine` into this authority; preserve local-owner attach/take-control behavior and notifications. Remote attach is always read-only. Enforce the allowlist, one pending request per device/terminal, exact request identity and 30-second monotonic expiry. Denial/expiry leaves control unchanged. Only explicit local approval/reclaim transfers control; ordinary focus never transfers it.
- [x] Add a per-terminal serial admission/revocation barrier on the actual `HostedTerminal` queue. Bind/check epoch where operations enter PTY/focus/resize execution, not only before a coordinator `await`. Already executed bytes cannot be undone; queued old-epoch work is rejected once the barrier completes. Force actor reentrancy and queue races with deterministic suspended-write tests. Release/detach/revoke/disconnect/share-disable/generation change invalidate grants and pending approvals. Expose separate input/resize permissions but transfer both together in v1.
- [x] Run focused/full Swift checks; expect PASS. Keep private-socket tests green; two local clients retain their behavior while a remote viewer cannot exploit a vacant slot.
- [x] Commit listed files: `git commit -m "refactor(host): share control arbitration across local and LAN clients"`.

### Task 6: Explicit framing and bounded scheduling

**Files:** Create `HOST/Remote/RemoteWireCodec.swift`, `HOST/Remote/RemoteOutputScheduler.swift`. Test: `HOST_TEST/RemoteWireTests.swift`.

**Interfaces:** `RemoteWireDecoder.append(_ bytes: Data) throws -> [RemoteMessage]`, `finish() throws`, nonterminal `removeAttachment(_ id: UUID)`, deferred per-message `validatePresentation(_:activeAttachmentIDs:) throws -> Bool`; `RemoteWireCodec.encode(_ message: RemoteMessage) throws -> Data`; `RemoteOutputScheduler.registerAttachment(_ id: UUID) throws`, `enqueue(_ message: RemoteMessage, attachmentID: UUID?) throws`, `nextFrame() throws -> Data?`, `completeWrite()`, `removeAttachment(_ id: UUID)`. Consume Task 1 tags and Task 3 authenticated streams. Incremental decoding never reserves an announced length before validation.

- [x] Write `rejectsOversizeBeforeAllocation`, `decodesFragmentedAndCoalescedFrames`, `rejectsUnknownPrivilegedTags`, `boundsSlowReaderQueue`, and `controlProgressesBetweenSnapshotChunks`:
  ```swift
  #expect(rejectedAnnouncedLength == 1_048_577)
  #expect(maximumAttachmentQueueBytes <= 1_048_576 && maximumDecodedChunkBytes <= 262_144)
  #expect(controlFramePrecedesNextSnapshotChunk && rawLocalHostRequestWasDispatched == false)
  ```
- [x] Run `swift test --filter RemoteWireTests`; expect absent codec/scheduler and failing malformed-frame fixtures.
- [x] Implement four-byte big-endian length plus explicit tagged JSON; include base64 overhead in encoded bounds. Reject zero/oversized length, malformed fields, truncated EOF, impossible sequences and oversized decoded input before dispatch. Bound read chunks to 64 KiB, parser depth to 16 and collection counts to protocol limits. Pairing/session dispatch tables stay separate; do not change local `HostWire` encoding.
- [x] Schedule within 1 MiB presentation budget per attachment, a separate 64 KiB priority control/heartbeat budget and a 1 MiB bulk/data budget per connection. Bulk includes catalogue/history/preview responses and FIFO input/focus/resize; input additionally retains the 64 KiB per-grant decoded bound and a 256-event connection bound. All charges include pending plus active writes. Assign envelope wire sequences at selection, independently of input sequences; conservatively reserve encoded number width and retain typed messages without queued encoded duplicates. Explicitly register current attachment lifetimes rather than retaining historical tombstones. Lifecycle-aware receivers parse in deferred mode and validate each message with the updated current registry before presentation; cancellation preserves framing/identity and EOF follows dispatch. Bound catalogue pages and interleave heartbeat/control between snapshot chunks. Full queues invalidate/resynchronize that attachment or close a slow peer; never drop middle VT bytes silently. Hold one bounded snapshot backing buffer per connection, apart from queued chunks. Cancellation releases buffers and writer ownership.
- [x] Run focused/full Swift checks; expect PASS including every header-fragment boundary and pressure on both priority/presentation queues.
- [x] Commit listed files: `git commit -m "feat(remote): bound and version LAN protocol frames"`.

### Task 7: Atomic canonical-grid presentation

**Files:** Modify `HOST/TerminalHost.swift`, `HOST/LocalTerminalHost.swift`, `HOST/Persistence/PersistentTerminalHost.swift`, `HOST/Terminal/HostedTerminal.swift`, `HOST/Service/HostAccessCoordinator.swift`. Update exhaustive switches in `HOST/Service/HostWire.swift` and `APP/Terminal/TerminalAttachmentView.swift`. Test: `HOST_TEST/RemotePresentationTests.swift`; extend `HOST_TEST/HostRPCTests.swift`.

**Interfaces:** Extract `TerminalAttachmentHost: Sendable` with the existing `attach`, `detach`, `setFocus`, `sendInput`, `resize` signatures; `TerminalHost` inherits it. Add `PresentationUpdate.reset(grid: TerminalGrid, bytes: [UInt8])`. Add `PersistentTerminalHost.attachCanonical(_ id: TerminalSessionID) async throws -> TerminalAttachment`, backed by `HostedTerminal.attach(mode: AttachmentPresentationMode = .legacy)` where `.canonicalGrid` emits reset records. Existing legacy attachment and first-`.bytes` semantics remain unchanged.

- [x] Write `snapshotGridAndSubscriptionAreAtomic`, `resizeEmitsResetBeforeNewGridDeltas`, `droppedPresentationRequiresFullReset`, and `legacyAttachKeepsWireCompatibility`:
  ```swift
  #expect(replayedScreen == canonicalScreen && reset.grid == gridAtSnapshotCreation)
  #expect(deltaAppliedBeforeCompleteReset == false)
  #expect(legacyFirstEventIsBytes && legacyWireVersion == 1)
  ```
- [x] Run `swift test --filter 'RemotePresentationTests|HostRPCTests'`; expect missing canonical mode and failing concurrent output/resize replay cases.
- [x] Capture snapshot/grid/register subscription on the existing terminal serial queue using its emulator/encoder. Grid change or stream loss emits a complete reset before dependent deltas; replace/coalesce only with a valid full reset. Remote viewers never resize the PTY. Bound reset construction against 64 MiB before network chunking; overflow invalidates only the remote attachment. Avoid an unbounded second stream or duplicate canonical emulator.
- [x] Route remote attachments through `attachCanonical`; locals keep legacy attach. A reset reaching local wire encoding is an explicit unsupported path, not silent conversion. The view resizes its renderer before feeding complete reset bytes on the main actor; Task 11 supplies canonical-grid layout. Review all `PresentationUpdate` consumers found by `rg` for exhaustive handling.
- [x] Run focused/full Swift checks and `swift build --product MuxHavenMac`; expect PASS with output during attach, alternate screens, resize and retained scrollback.
- [x] Commit listed files plus directly affected exhaustive consumers: `git commit -m "feat(remote): stream canonical grid snapshots without attachment gaps"`.

### Task 8: Authenticated Host gateway

**Files:** Create `HOST/Remote/LANHostGateway.swift`. Test: `HOST_TEST/LANHostGatewayTests.swift`.

**Interfaces:** `LANHostGateway.accept(_ channel: TLSChannel) async`; `disconnect(deviceID: DeviceID) async`; `stop() async`. Constructor consumes authoritative trust store, `HostAccessCoordinator`, `PersistentTerminalHost` and injected monotonic clock. Reuse the fresh `HostPeer.connectionID` minted from actual TLS evidence; own subscriptions, heartbeat and cleanup; never construct a local-owner context.

- [x] Write `unknownAndRevokedPeersNeverReachSessions`, `catalogueContainsOnlyProjection`, `viewerCannotCallLocalOperations`, `limitsClientsAndAttachments`, `heartbeatRevokesAt20Seconds`, and `slowPeerLeavesLocalTerminalResponsive`:
  ```swift
  #expect(authenticatedRemoteClients <= 4 && attachmentsPerRemoteClient <= 2)
  #expect(heartbeatSentAtSeconds == [5, 10, 15] && grantActiveAfter20Seconds == false)
  #expect(localPTYAcceptedMarkerWhileRemoteWriterBlocked && forbiddenOperationDispatchCount == 0)
  ```
- [x] Run `swift test --filter LANHostGatewayTests`; expect absent gateway/security behavior. Fake the clock and blocked transport only at external boundaries; also test actual TLS authentication.
- [x] Implement version-range/capability hello, HostID/generation/build and fresh connection ID. Use certificate identity plus current inbound trust, never claimed role/device ID. Enforce allowlist, bounded history/preview, display-only catalogue, generation/connection/attachment/epoch/sequence checks. Incompatible protocol intersection fails visibly. Dispatch inbound work through one bounded connection consumer, with at most 16 outstanding requests and 64 KiB decoded control/input data, including active dispatch and transferred attachment creation; do not spawn an unbounded Task per frame. A request flood closes only that remote peer.
- [x] Convert first reset to attach ACK (grid/generation/attachment/snapshot ID), snapshot begin/chunks/end, then ordered deltas. Validate declared decoded sizes, chunk count and sequence; one snapshot at a time per connection while fairly serving both attachments. Reserve the snapshot slot before canonical capture/attachment creation, and coalesce pending resync requests by attachment ID rather than retaining extra full snapshots. Initial input requires complete-snapshot acknowledgement and a current grant. Established synchronization survives later contiguous validated Host resets on the same attachment, preserving resize-to-key order; actual stream gaps/incompleteness invalidate input. Heartbeats have fresh outstanding challenges; only a matching authenticated response refreshes liveness. Known closure revokes immediately; expiry is scheduled at exactly 20 seconds after the last valid response, independently of the five-second ping cadence. Stop/malformed-peer cleanup detaches without ending PTYs or changing Agent outcomes. Detach returns a matching `ack(.accepted)` after authority cleanup and prior active output drains, as established by Task 9 integration.
- [x] Add revision-bearing catalogue pages and expiring bounded page cursors; small updates remain whole replacements. Preserve every record within the current revision byte budget. Display-only title/group projection clips valid oversized local labels at a Character boundary with visible ellipsis; terminal IDs and local metadata stay unchanged. Use coalesced readiness/nonblocking canonical pull so quiet attachments do not monopolize snapshot capture. Genuine remote input begins at sequence 1.
- [x] Run focused/full Swift checks; expect PASS with fifth-client/third-attachment rejection, GUI absent, truncated frames and revoke-during-handshake. Local-owner admission remains separate.
- [x] Commit listed files: `git commit -m "feat(remote): serve authorized LAN session views and control"`.

### Task 9: Saved-device client and bounded input

**Files:** Create `HOST/Remote/LANDeviceClient.swift`, `HOST/Remote/RemoteInputPipeline.swift`. Modify `HOST/Client/TerminalConnection.swift`. Test: `HOST_TEST/LANDeviceClientTests.swift`, `HOST_TEST/RemoteInputPipelineTests.swift`; extend `APP_TEST/TerminalInputContextTests.swift` if its boundary changes.

**Interfaces:** `LANDeviceClient` implements only `TerminalAttachmentHost`, with `connect(deviceID: DeviceID) async throws`, `pair(_ invitation: PairingInvitation) async throws`, `disconnect() async`, `requestControl(attachmentID: UUID) async throws -> ControlRequest`, `releaseControl(attachmentID: UUID) async throws`, `catalogue: AsyncStream<[RemoteSessionDescriptor]>`, `state: AsyncStream<RemoteClientState>`. Catalogue and state are bounded latest-value streams; terminal deltas use the reset-aware path, never arbitrary dropping. Define `RemoteClientState` as separate connection/synchronization/control state. `RemoteInputPipeline.enqueue(_ event: RemoteInputEvent, grant: ControlGrant) throws`, `acknowledge(sequence: UInt64) throws`, `invalidate()`. Do not implement the broad privileged `TerminalHost` interface with network stubs.

- [x] Write `connectsSavedIdentityAfterAddressUpdate`, `pendingPinRecoversAfterLostAck`, `reconnectIsReadOnlyAndNeverReplays`, `rejectsIncompleteOrWrongGenerationSnapshot`, `pasteAndResizeStayOrdered`, and `ingressIsBoundedBeforeAsyncDelivery`:
  ```swift
  #expect(reconnectedGrant == nil && replayedInputBytes == 0)
  #expect(maximumQueuedInputBytes <= 65_536 && transmittedKeysBeforeFirstApplicationAck > 1)
  #expect(orderedEvents == [.focus(true), .input(paste), .resize(newGrid)])
  #expect(inputEnabledBeforeCompleteSnapshot == false)
  ```
- [x] Run `swift test --filter 'LANDeviceClientTests|RemoteInputPipelineTests|TerminalInputContextTests'`; expect absent client/pipeline or unbounded admission failures.
- [x] Implement one ten-second LAN attempt to the saved endpoint using the stored/pending pin; no discovery/fallback. Check HostID on hello; same-key/different-HostID is a namespace change requiring review. Preserve pairing on reachability failure. Confirm lost pairing ACK through the regular endpoint in the invitation. Do not label an ambiguous TLS alert as proven revocation; report authentication/access failure without inventing evidence.
- [x] Validate/assemble complete reset snapshots before applying them; discard partial data on loss. Change `TerminalConnection` to accept `any TerminalAttachmentHost` and an explicit bounded remote delivery mode. Bound input at synchronous UI ingress, including bytes waiting for async delivery. Local ordering remains unchanged. Remote enqueue completes on bounded admission, not application ACK; writes stay ordered and ACKs advance highest accepted sequence. Limit queued plus unacknowledged bytes to 64 KiB and events to 256. Coalesce only adjacent resize events; overflow/gap/unknown result disables input with a visible error, not `try?` success.
- [x] Preserve at most two active/pending/draining attachment lifetimes. Gateway detach returns correlated `ack(.accepted)` after authority cleanup and older output drains; retire closed control/request receipts only on that exact ACK. Voluntary release remains read-only/connected; stale release cannot affect a newer epoch. Any presentation/wire admission failure during release performs attempt-fenced cleanup and preserves the error. Async constructor injections use nil defaults resolved inside the initializer to avoid the observed Swift 6.2.4 default-argument conversion crash, preserving cancellation and supplied-closure calls.
- [x] Epoch/generation/disconnect/window-close discards unsent remote work and requires new attachment/control consent. Never restore grants from disk or infer success from silence. Run focused/full Swift checks; expect PASS including disconnect just before/after ACK and revoked control while UI events are queued.
- [x] Commit listed files: `git commit -m "feat(remote): connect saved devices with bounded non-replaying input"`.

### Task 10: Opt-in service lifecycle and local administration

**Files:** Create `HOST/Remote/LANSharingService.swift`. Modify `Apps/MuxHavenHostService/main.swift`, `HOST/Service/HostRPCServer.swift`, `HOST/Service/HostWire.swift`, `HOST/Service/RemoteTerminalHost.swift`, `APP/BackgroundHostService.swift`. Test: `HOST_TEST/LANSharingServiceTests.swift`; extend `HOST_TEST/HostServiceProcessTests.swift`, `APP_TEST/BackgroundHostUpdateTests.swift`.

**Interfaces:** `LANSharingService.setEnabled(_ enabled: Bool, interface: String?, address: String?) async throws`, `changePort(_ port: UInt16) async throws`, `status() async -> LANSharingStatus`. Extend the verified Unix client with `deviceAccessStatus() async throws -> DeviceAccessStatus`, `beginPairing() async throws -> PairingInvitation`, `approvePairing(attemptID: UUID, peer: DeviceID) async throws`, `approveControl(requestID: UUID) async throws`, `denyControl(requestID: UUID) async throws`, `rejectPairing(attemptID: UUID) async throws`, `cancelPairing() async throws`, `setLANSharing(_ enabled: Bool, interface: String?, address: String?) async throws`, `changeLANPort(_ port: UInt16) async throws`, `revokeDevice(_ id: DeviceID) async throws`, `reclaimControl(_ terminalID: TerminalSessionID) async throws`. Define local-only `LANSharingStatus`/`DeviceAccessStatus` values for configured/bound endpoint, availability, trusted/connected devices and pending approvals; add bounded local event subscriptions. None is an inbound network admin operation.

- [x] Write `startsWithNoLANListener`, `restartReusesIdentityAndRegularPort`, `portConflictAndAddressChangeNeverBroadenBinding`, `privacyOrKeychainFailureKeepsLocalHostAlive`, and `olderHostDoesNotTriggerAutomaticReplacement`:
  ```swift
  #expect(defaultListenerCount == 0 && portAfterRestart == savedPort)
  #expect(deviceIDAfterRestart == savedDeviceID)
  #expect(boundAddresses.allSatisfy { selectedInterfaceAddresses.contains($0) })
  #expect(localPTYStillRunningAfterSharingFailure && automaticHostReplacementCount == 0)
  ```
- [x] Run `swift test --filter 'LANSharingServiceTests|HostServiceProcessTests|BackgroundHostUpdateTests'`; expect missing lifecycle/admin behavior.
- [x] Construct/inject one authority into local RPC and LAN gateway at Host startup. Persist enable policy, interface and allocated regular port. Start only when enabled and identity/trust are available. Address change closes old channels/grants, rebinds the same selected interface/port and shows the new endpoint. Missing interface/conflict remains unavailable. Map IPv6 scope to each Mac's selected local interface. Disable closes both listeners/remote attachments but retains trust and PTYs.
- [x] Add an optional device-access capability to local hello and local-only request tags. Old clients ignore optional fields; new clients treat absent capability as unsupported and do not send admin tags to old Hosts. Preserve version-1 handshake and ordinary local sessions. Same-UID owner verification precedes admin dispatch. GUI absence leaves approval pending until expiry; reopening subscribes to still-live requests. Keep the explicit existing Host-update flow.
- [x] Verify actual runtime subprocess execution with required identity/certificate/endpoint receipts and the correct test bundle invocation; an exit-zero helper without a receipt is not evidence. Preserve disabled data-only inbound roster/revoke without Keychain, validate ASCII fingerprint records before indexing, and treat unexpected listener exhaustion as unavailable through cancellation/revision-fenced cleanup.
- [x] Run focused/full Swift checks; expect PASS with an isolated service restarting against its own storage/Keychain tag. Do not replace/stop the user's active Host.
- [x] Commit listed files: `git commit -m "feat(remote): manage LAN access through the owning background Host"`.

### Task 11: Device management and remote windows

**Files:** Create `APP/Remote/DeviceAccessModel.swift`, `APP/Remote/DeviceAccessView.swift`, `APP/Remote/RemoteWorkspaceModel.swift`, `APP/Remote/RemoteWorkspaceView.swift`. Modify `APP/Views/SettingsView.swift`, `APP/MuxHavenMacApp.swift`, `APP/AppDelegate.swift`, `APP/Terminal/TerminalAttachmentView.swift`, `APP/Strings.swift`, `APP/Resources/en.lproj/Localizable.strings`, `APP/Resources/zh-Hans.lproj/Localizable.strings`. Test: `APP_TEST/DeviceAccessModelTests.swift`, `APP_TEST/RemoteWorkspaceTests.swift`; extend `APP_TEST/TerminalAttachmentLayoutTests.swift`, `APP_TEST/LocalizationTests.swift`.

**Interfaces:** `@MainActor DeviceAccessModel` consumes local admin IPC, saved-device storage and client factories; exposes sharing, pairing, consent and connected-device state. `@MainActor RemoteWorkspaceModel.init(deviceID: DeviceID, client: LANDeviceClient)`, `connect() async`, `close() async`, selection by `RemoteSessionReference`. Add renderer sizing policy `.localViewport` / `.canonicalGrid`; supply narrow attachment client and explicit remote input mode. Device-keyed `WindowGroup` owns remote windows; remote sessions never enter local `AppModel.sessions`.

- [x] Write `remoteOpenCloseNeverCallsOwnerMutations`, `remotePathsNeverReachRepositoryResolver`, `differentHostsHaveDifferentWindows`, `canonicalGridDoesNotResizeForViewerViewport`, `consentBindsVisibleRequest`, and `disconnectClearsPendingUIInput`:
  ```swift
  #expect(ownerMutationCalls.isEmpty && localPathProbeCalls.isEmpty)
  #expect(windowKeyForHostA != windowKeyForHostB)
  #expect(viewerViewportChangePTYResizeCount == 0 && closingRemoteWindowTerminates == 0)
  #expect(inputEnabled == (synchronized && currentGrant != nil))
  ```
- [x] Run `swift test --filter 'DeviceAccessModelTests|RemoteWorkspaceTests|TerminalAttachmentLayoutTests|LocalizationTests'`; expect missing UI bindings/isolation behavior.
- [x] Implement native Settings → Device access: interface/enable, copy invitation, exact-fingerprint pairing confirmation, viewers/controllers, control consent/reclaim and revoke. Devices → Pair/import, saved labels/endpoints, connect and forget. Distinguish forgetting locally from revoking remotely. Copy is explicit; no background clipboard synchronization. Display names are untrusted; confirmation shows identity, terminal and current controller.
- [x] Implement remote list/window with read-only → pending → controlling and visible rejection/expiry/loss. Canonical grid uses scrolling/letterboxing; only a valid controller can resize. Reuse pure status display without read acknowledgements or invented provider evidence. Do not call local startup appearance, recovery, Git, file opening, Host refresh or end-all. Quit disconnects remotes; local end-task choices remain local. Scope shortcuts/focus to the actual window.
- [x] Localize all controls/errors, including Connecting/Connected on local network, Unavailable, Identity changed, Access revoked only with authoritative evidence, Incompatible Host, Read-only, Request control, Waiting for approval and Controlling. Run focused/full Swift checks and Mac product build; exercise actual settings, multiple windows, denied/expired consent, close, copy/select, focus, resize and Chinese IME.
- [x] Commit listed files: `git commit -m "feat(mac): add paired-device access and remote terminal windows"`.

**Execution evidence:** Task 11 code gate approved at `8d0e2d1`: focused 111 tests, full 1,002 tests / 113 suites, Swift and Mac product builds passed. Native window/renderer/preedit assertions and labeled synthetic Settings images were exercised. Actual application Scene/menu/terminal pixels remain Task 12 smoke work; physical IME/mouse, signed two-Mac and system permission acceptance are deferred per the user, not passed. UI input now carries the actual attachment/epoch; the local admin snapshot includes active remote controllers from the existing authority.

### Task 12: Packaged two-Mac and security acceptance

**Files:** Modify `scripts/app/Info.plist`, `release/Info.plist`, `scripts/app/test-build-app.sh`, `README.md`. Verify `release/project.yml`; regenerate its checked-in project only if packaging requires it. Create `HOST_TEST/LANAccessIntegrationTests.swift`, `docs/runbooks/lan-access.md`, `docs/superpowers/reports/2026-10-28-paired-device-lan-acceptance.md`.

**Interfaces:** No new product APIs. Integration follows production identity → TLS → pairing → gateway → authority → canonical presentation → client. Report source/build identities, OS versions, exact test results, two-Mac steps, security review scope/findings and blockers; never include raw content/secrets/private captures.

- [x] Write `encryptedPairViewControlRevokeRoundTrip`, `plaintextAndUnpairedClientsNeverDispatch`, `slowSnapshotDoesNotStarveLocalOwner`, and effective package-privacy assertions:
  ```swift
  #expect(pairingTLSVersion == "TLSv1.3" && sessionTLSVersion == "TLSv1.3")
  #expect(readOnlyMutationCount == 0 && writesAfterRevocationBarrier == 0)
  #expect(reconnectRestoredControl == false && replayedInputBytes == 0)
  #expect(effectiveLocalNetworkUsageDescription.isEmpty == false)
  ```
- [x] Run `swift test --filter LANAccessIntegrationTests` and focused packaging assertions; observe missing metadata/uncovered integration failures before fixing them.
- [x] Add `NSLocalNetworkUsageDescription` to both actual app packages; verify bundled `SMAppService` agent attribution. Do not add Bonjour declarations or assume a per-user launch agent is privacy-exempt. Document pair/import/revoke, endpoint update, TLS/key errors and same-key renewal. README marks only LAN available after implementation and links the superseding design for the old SSH roadmap.
- [x] Run `swift test`, `swift build`, `swift build --product MuxHavenMac`, `bash scripts/app/test-build-app.sh`, `python3 -m unittest discover -s scripts/release/tests -v`, and `git diff --check`; record actual counts/results. Respect running-bundle safeguards: a busy user Host blocks that assembly path, never authorizes forced termination. Signed validation follows repository workflows; release/publish is not authorized by this plan.
- [ ] On **two awake, logged-in Macs with the signed app and bundled agent**, record pair/relaunch, same-key endpoint change, wrong-key rejection, permission denial, screen/Keychain lock, old Host, port conflict, IPv4/IPv6/interface changes, viewer/granted writes, denial/expiry, reclaim, revoke, detach/quit, Host restart, connection loss and GUI absence. Use synthetic terminals for alternate screen, scrollback, terminal mouse, Chinese IME/paste and grid fidelity. Delay a remote reader; record latency/memory and local responsiveness. One-Mac loopback is not two-Mac acceptance.
- [ ] With authorized synthetic traffic, inspect a private packet capture of pairing and regular connections for TLS negotiation and absence of plaintext invitation/session/input payloads. Combine capture with negative tests; absence of a text marker alone is not proof of encryption. Do not automate permission/login choices. Review trust transitions, certificate/Keychain lifecycle, network-to-owner boundary, per-operation authorization, resource bounds and revocation races. Resolve findings before remote control enters a distributable build. Missing hardware/signing/permission evidence remains explicitly BLOCKED; distribution stays gated.
- [x] Update report/runbook with evidence and residual limits; commit only listed files and necessary generated artifacts: `git commit -m "test(remote): validate encrypted LAN access and document acceptance"`.


**Execution evidence:** Task 12 local-stage code gate approved at `6c87c7c`: full 1,006 tests / 114 suites, Swift/Mac builds, guarded app assembly, 115 release-policy and 4 receipt tests passed. The acceptance report records exact results and warning sites. Actual modified DEMO app Settings/menu/import/cancel and local simulated terminal pixels were exercised with normal cleanup; this does not establish remote Scene or signed two-Mac acceptance. The two manual acceptance bullets remain unchecked per the user’s explicit deferral. Distribution stays gated. Independent whole-branch review follows the task gate.

## Completion and review gates

| Milestone | Required evidence | Not established yet |
| --- | --- | --- |
| Identity/encrypted pairing: 1–4 | Real Keychain/SecIdentity and TLS tests; durable directional pairing; negative authentication cases | Terminal access or signed-agent acceptance |
| Viewing/consent enforcement: 5–8 | Shared authority, canonical replay, bounded gateway and forbidden-operation tests | Native remote-window acceptance |
| LAN product flow: 9–11 | Bounded client, service lifecycle, both-language UI and exercised app | Signed two-Mac/performance acceptance |
| Accepted feature: 12 | Full checks, actual signed two-Mac evidence and security review | Public fallback, unattended control or release publication |

Self-review against spec sections 1–11: scope/identity → Task 1; encryption/trust → 2–4; permissions/control → 5/8; presentation/bounds/input → 6–9; listener/lifecycle → 10/12; workspace/UI → 11; acceptance/security → 12. All five Review Focus cases have named tests above. Approved by the user on 2026-10-28. Execution uses subagent-driven development; implementation progress is recorded in the plan-scoped SDD ledger.

## Final local-stage closure

The whole-branch review of `9afd3b9..f957c65` requested three Important fixes; one combined wave (`f957c65..bc9fc36`) closed them and the assigned Minors. Independent scoped rereview is READY with no new findings. Executable source `2d68f41` passed 146 focused tests, 1,021 full tests / 114 suites, Swift/Mac builds, policy/recipe tests and guarded assembly with a clean source receipt. Current static DEMO draft/cancel/reopen wiring was also exercised with normal cleanup. See the [acceptance report](../reports/2026-10-28-paired-device-lan-acceptance.md) and [retained code review](../reports/2026-10-29-paired-device-lan-code-review.md).

This closes the user-authorized code/local-verification stage. The two manual acceptance bullets remain unchecked; actual signed two-Mac, system permissions, physical input, remote Scene/runtime, packet and performance gates remain deferred/unpassed. No merge, push, install or release is authorized by this status.
