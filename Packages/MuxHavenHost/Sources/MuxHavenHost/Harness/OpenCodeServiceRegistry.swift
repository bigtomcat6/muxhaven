#if canImport(Darwin)
import Foundation
import MuxHavenCore

struct OpenCodeServiceClientIdentity: Equatable, Sendable {
    let pid: Int32
    let startedSeconds: UInt64
    let startedMicroseconds: UInt64
}

/// A ready, live owned service generation, including pre-2.4 releases. The
/// private endpoint never leaves the Host; automation callers receive only the
/// generation metadata.
struct OpenCodeAutomationServiceRuntime: Sendable {
    let generation: UUID
    let version: String
    let workingDirectory: String
    let endpoint: OpenCodeServiceEndpoint
}

struct OpenCodeAutomationJumpTarget: Equatable, Sendable {
    let terminalID: TerminalSessionID
    let session: HarnessSessionID
    let directory: String
}

/// The exact managed-root identity used when listing creator choices. Terminal
/// IDs are deliberately excluded: two terminals claiming one root are ambiguous.
private struct AutomationCreatorRootKey: Hashable {
    let session: HarnessSessionID
    let directory: String
}

/// A registry lives exactly as long as its Host. UI attachments never hold leases.
actor OpenCodeServiceRegistry {
    private final class Entry {
        enum State { case starting, ready, stopping, failed }
        let generation = UUID()
        let key: OpenCodeServiceKey
        let workingDirectory: String
        /// A generation created only for managed orchestration children. It has
        /// no peer credential and never accepts ordinary TUI/conversation pins
        /// or becomes an ordinary automation target.
        let agentChildOnly: Bool
        let start: Task<OpenCodeServiceProcess, any Error>
        let deadline = ContinuousClock.now + .seconds(30)
        /// A fresh credential belongs to this exact service generation. It is
        /// injected only at spawn and is never part of the reuse key or persisted.
        let agentMessageToken: String?
        var events: OpenCodeGenerationEvents?
        var state = State.starting
        var process: OpenCodeServiceProcess?
        var leases: Set<UUID> = []
        init(snapshot: OpenCodeServiceSnapshot,
             agentMessageSocket: URL?,
             agentChildOnly: Bool,
             resultHandoff: (@Sendable () async -> Void)?) {
            key = snapshot.key
            workingDirectory = snapshot.workingDirectory
            self.agentChildOnly = agentChildOnly
            let token = agentMessageSocket.map { _ in OpenCodeAgentMessageToken.make() }
            agentMessageToken = token
            let binding = agentMessageSocket.flatMap { socket in
                token.map { OpenCodeAgentMessageBinding(socketURL: socket, token: $0) }
            }
            let deadline = self.deadline
            start = Task {
                let process = try await OpenCodeServiceProcess.start(
                    snapshot: snapshot, agentMessage: binding, until: deadline)
                if let resultHandoff { await resultHandoff() }
                return process
            }
        }
    }
    private struct Lease {
        enum Registration { case ready(UUID), ordinary }
        let ticket: OpenCodeServiceTicket
        let requestID: UUID?
        let expiry: Task<Void, Never>
        let readinessDeadline: ContinuousClock.Instant
        var registration: Registration?
        var presentation: AsyncThrowingStream<OpenCodeV2Inbound, any Error>?
        var registering = false
        var process: OpenCodeServiceClientIdentity?
        var bound = false
        var peerLifetime: OpenCodePeerRootLifetime?
    }
    private struct Reservation { let acquire: OpenCodeServiceAcquire; let ticket: OpenCodeServiceTicket }
    let hostGeneration: UUID
    nonisolated let claimStore = OpenCodeServiceClaimsStore()
    nonisolated let executionPublications = OpenCodeExecutionPublications()
    private struct EndingOperation {
        let id = UUID()
        let generation: UUID
        let tickets: Set<OpenCodeServiceTicket>
        let task: Task<Void, any Error>
    }
    private var endingOperations: [UUID: EndingOperation] = [:]
    private var endingByLease: [UUID: EndingOperation] = [:]
    private let agentMessageSocket: URL?
    private var entries: [UUID: Entry] = [:]
    private var reuse: [OpenCodeServiceKey: UUID] = [:]
    /// Managed orchestration children get a generation without a peer-messaging
    /// credential. They never share the ordinary reuse generation, even when the
    /// launch environment happens to be identical.
    private var agentChildReuse: [OpenCodeServiceKey: UUID] = [:]
    private var pins: [TerminalSessionID: UUID] = [:]
    private var tuiRoots: [TerminalSessionID: OpenCodeGenerationEvents.Root] = [:]
    private var leases: [UUID: Lease] = [:]
    private var requests: [UUID: Reservation] = [:]
    private var drains: [UUID: Task<Void, any Error>] = [:]
    private struct ConversationStop {
        let receipt: HostConversationStopReceipt
        let task: Task<Void, any Error>
    }
    private var conversationStops: [UUID: ConversationStop] = [:]
    private var pendingConversationStops: Set<UUID> = []
    private var shutdownTask: Task<Void, Never>?
    /// A failed/incomplete server cleanup is durable Host state even after its
    /// TUI lease is released. Absence of a lease is not an acknowledgement.
    private var unconfirmedCleanup: Set<UUID> = [] // lease IDs with no cleanup acknowledgement
    private var stopping = false
    /// Controlled interleaving seam at the owner submission boundary. It is inert
    /// unless a test installs it.
    private var submissionBarrierForTesting: (@Sendable () async -> Void)?
    private var admissionSubmissionBarrierForTesting: (@Sendable () async -> Void)?
    private var cleanupSubmissionProbeForTesting: (@Sendable () -> Void)?
    private var entryStartResultHandoffForTesting: (@Sendable () async -> Void)?
    private var deinitStartSuccessProbeForTesting: (@Sendable (Bool) -> Void)?
    private var shutdownBarrierForTesting: (@Sendable () async -> Void)?
    private var deinitHandoffProbeForTesting: (@Sendable (Int, Int) -> Void)?
    /// Test-only override for the SSE registration observation window. Production
    /// keeps the hard 700 ms cap; tests that need deterministic positive-path
    /// registration under load may widen this without touching timeout/cancel
    /// refusal coverage, which still uses the lease readiness deadline.
    private var registrationWindowForTesting: Duration?
    /// Test-only seam at the exact entry of `registerObserver`. When installed,
    /// the registration path awaits this barrier after marking the lease as
    /// registering but before any transport work. It gives cancellation/release
    /// tests causal proof that an observer wait was genuinely in progress rather
    /// than lost to fixture startup latency. Inert unless a test installs it.
    private var registrationEntryBarrierForTesting: (@Sendable () async -> Void)?

    /// `agentMessageSocket` must be the currently listening Host-owned peer
    /// socket. A malformed path disables injection; it never retargets the
    /// terminal to another Host.
    init(hostGeneration: UUID, agentMessageSocket: URL? = nil) {
        self.hostGeneration = hostGeneration
        self.agentMessageSocket = agentMessageSocket.flatMap {
            OpenCodeAgentMessageSocket.isValid($0) ? $0 : nil
        }
    }

    func setCleanupSubmissionProbeForTesting(_ probe: (@Sendable () -> Void)?) {
        cleanupSubmissionProbeForTesting = probe
    }

    /// Controlled success handoff after the real service process starts and
    /// before the registry receives the successful entry result. Cancellation
    /// does not deregister the child; the deinit emergency branch must close it.
    func setEntryStartResultHandoffForTesting(
        _ handoff: (@Sendable () async -> Void)?
    ) {
        entryStartResultHandoffForTesting = handoff
    }

    func setDeinitStartSuccessProbeForTesting(_ probe: (@Sendable (Bool) -> Void)?) {
        deinitStartSuccessProbeForTesting = probe
    }

    func setSubmissionBarrierForTesting(_ barrier: (@Sendable () async -> Void)?) {
        submissionBarrierForTesting = barrier
    }

    func setAdmissionSubmissionBarrierForTesting(_ barrier: (@Sendable () async -> Void)?) {
        admissionSubmissionBarrierForTesting = barrier
    }

    func setShutdownBarrierForTesting(_ barrier: (@Sendable () async -> Void)?) {
        shutdownBarrierForTesting = barrier
    }

    func setDeinitHandoffProbeForTesting(_ probe: (@Sendable (Int, Int) -> Void)?) {
        deinitHandoffProbeForTesting = probe
    }

    /// Test-only override for the SSE registration observation window. Production
    /// keeps the hard 700 ms cap; only positive-path registry tests that need a
    /// deterministic registration receipt under load should widen this. Timeout
    /// and refusal expectations keep the production cap; the registration-entry
    /// barrier below covers a still-pending observer wait without extending time.
    func setRegistrationWindowForTesting(_ window: Duration?) {
        registrationWindowForTesting = window
    }

    /// Test-only barrier at `registerObserver` entry. A test that removes the
    /// ticket while registration is parked here proves the cancellation/retirement
    /// path directly, instead of racing the production 700 ms observation cap or
    /// mistaking slow fixture startup for a still-pending wait.
    func setRegistrationEntryBarrierForTesting(_ barrier: (@Sendable () async -> Void)?) {
        registrationEntryBarrierForTesting = barrier
    }

    isolated deinit {
        deinitHandoffProbeForTesting?(entries.count, leases.count)
        // Emergency owner teardown closes only children started by this registry.
        // Startup's own cancellation handler joins its child; successful starts retain a reaper.
        let successProbe = deinitStartSuccessProbeForTesting
        for entry in entries.values {
            entry.start.cancel()
            Self.closeStartedLease(entry.start, successProbe: successProbe)
        }
        for lease in leases.values { lease.expiry.cancel() }
    }

    /// Nonisolated handoff: the task captures only the already-owned startup
    /// task and process reaper, never the deinitializing registry actor.
    private nonisolated static func closeStartedLease(
        _ start: Task<OpenCodeServiceProcess, any Error>,
        successProbe: (@Sendable (Bool) -> Void)? = nil
    ) {
        Task {
            switch await start.result {
            case .success(let process):
                successProbe?(true)
                process.closeLease()
            case .failure:
                successProbe?(false)
            }
        }
    }

    func reserve(requestID: UUID, acquire: OpenCodeServiceAcquire, snapshot: OpenCodeServiceSnapshot,
                 at instant: ContinuousClock.Instant) async throws -> OpenCodeServiceTicket {
        guard !stopping else { throw OpenCodeServiceError.unavailable }
        guard acquire.hostGeneration == hostGeneration else { throw OpenCodeServiceError.wrongGeneration }
        guard acquire.executablePath == snapshot.runtime.executable.path, acquire.reportedVersion == snapshot.runtime.version else { throw OpenCodeServiceError.invalidRequest }
        if let previous = requests[requestID] {
            guard previous.acquire == acquire else { throw OpenCodeServiceError.invalidRequest }
            return previous.ticket
        }
        guard leases.count < 32, !leases.values.contains(where: { $0.ticket.launch == acquire.launch }) else { throw OpenCodeServiceError.invalidRequest }
        let entry: Entry
        if let generation = pins[acquire.launch.terminalID] {
            guard let pinned = entries[generation], pinned.state == .starting || pinned.state == .ready else { throw OpenCodeServiceError.unavailable }
            guard !pinned.agentChildOnly else { throw OpenCodeServiceError.invalidRequest }
            guard pinned.key.executable == acquire.executablePath, pinned.key.version == acquire.reportedVersion else { throw OpenCodeServiceError.invalidRequest }
            entry = pinned
        } else if let generation = reuse[snapshot.key], let existing = entries[generation], existing.state == .starting || existing.state == .ready {
            entry = existing
        } else {
            entry = Entry(snapshot: snapshot,
                          agentMessageSocket: agentMessageSocket,
                          agentChildOnly: false,
                          resultHandoff: entryStartResultHandoffForTesting)
            entries[entry.generation] = entry; reuse[snapshot.key] = entry.generation
            let start = entry.start, generation = entry.generation
            Task { [weak self] in
                switch await start.result {
                case .success(let process):
                    await self?.becameReady(generation, process: process)
                    for await _ in process.exited { await self?.failed(generation) }
                case .failure: await self?.failed(generation)
                }
            }
        }
        let ticket = makeLease(entry: entry, requestID: requestID, launch: acquire.launch, at: instant)
        requests[requestID] = Reservation(acquire: acquire, ticket: ticket)
        return ticket
    }

    func reserveConversation(terminalID: TerminalSessionID, surfaceID: UUID, snapshot: OpenCodeServiceSnapshot,
                             pinned: UUID?, agentChild: Bool = false,
                             at instant: ContinuousClock.Instant) async throws -> OpenCodeServiceTicket {
        guard !stopping else { throw OpenCodeServiceError.unavailable }
        guard leases.count < 32, !leases.values.contains(where: { $0.ticket.launch.terminalID == terminalID }) else {
            throw OpenCodeServiceError.invalidRequest
        }
        let reuseGeneration = agentChild ? agentChildReuse[snapshot.key] : reuse[snapshot.key]
        let entry: Entry
        if let pinned {
            guard let existing = entries[pinned], existing.state == .starting || existing.state == .ready else { throw OpenCodeServiceError.unavailable }
            guard existing.key.executable == snapshot.runtime.executable.path,
                  existing.key.version == snapshot.runtime.version else { throw OpenCodeServiceError.invalidRequest }
            // An ordinary surface joins only an ordinary generation and a child
            // only a child-only generation. Neither direction may hitch its
            // lifetime to the other role's service.
            guard existing.agentChildOnly == agentChild else { throw OpenCodeServiceError.invalidRequest }
            // A child surface must never inherit a credential-bearing service
            // generation through a pin or a matching ordinary environment.
            guard !agentChild || existing.agentMessageToken == nil else { throw OpenCodeServiceError.invalidRequest }
            entry = existing
        } else if let generation = reuseGeneration,
                  let existing = entries[generation], existing.state == .starting || existing.state == .ready {
            entry = existing
        } else {
            entry = Entry(snapshot: snapshot,
                          agentMessageSocket: agentChild ? nil : agentMessageSocket,
                          agentChildOnly: agentChild,
                          resultHandoff: entryStartResultHandoffForTesting)
            entries[entry.generation] = entry
            if agentChild { agentChildReuse[snapshot.key] = entry.generation }
            else { reuse[snapshot.key] = entry.generation }
            let start = entry.start, generation = entry.generation
            Task { [weak self] in
                switch await start.result {
                case .success(let process):
                    await self?.becameReady(generation, process: process)
                    for await _ in process.exited { await self?.failed(generation) }
                case .failure: await self?.failed(generation)
                }
            }
        }
        return makeLease(entry: entry, requestID: nil, launch: .init(terminalID: terminalID, bridgeID: surfaceID), at: instant)
    }

    func pin(_ terminalID: TerminalSessionID, to generation: UUID) throws {
        guard let entry = entries[generation], entry.state == .starting || entry.state == .ready else { throw OpenCodeServiceError.unavailable }
        guard !entry.agentChildOnly else { throw OpenCodeServiceError.invalidRequest }
        pins[terminalID] = generation
    }

    /// A pinned launch joins an existing core only when its resolved runtime is the
    /// exact executable and version of that generation. This preflight runs before
    /// the replacement PTY is allocated.
    func pin(_ terminalID: TerminalSessionID, to generation: UUID,
             executable: String, version: String) throws {
        guard !stopping, let entry = entries[generation],
              entry.state == .starting || entry.state == .ready else { throw OpenCodeServiceError.unavailable }
        guard !entry.agentChildOnly else { throw OpenCodeServiceError.invalidRequest }
        guard entry.key.executable == executable, entry.key.version == version else { throw OpenCodeServiceError.invalidRequest }
        pins[terminalID] = generation
    }

    func unpin(_ terminalID: TerminalSessionID) {
        pins.removeValue(forKey: terminalID)
    }

    func expectTUIRoot(_ root: OpenCodeGenerationEvents.Root?, for terminal: TerminalSessionID) {
        tuiRoots[terminal] = root
    }

    /// The service generation currently owned by a terminal's live lease. A switch
    /// pins its replacement to this exact generation.
    func generation(for terminalID: TerminalSessionID) -> UUID? {
        leases.values.first { $0.ticket.launch.terminalID == terminalID }?.ticket.serviceGeneration
    }

    func boundTicket(for terminalID: TerminalSessionID) -> OpenCodeServiceTicket? {
        leases.values.first { $0.bound && $0.ticket.launch.terminalID == terminalID }?.ticket
    }

    /// Every already-ready, live service generation, including pre-2.4 releases.
    /// Listing is read-only: it starts no process, creates no lease and never
    /// retargets a service. Deterministic order keeps repeated catalogues stable.
    func automationServiceRuntimes() -> [OpenCodeAutomationServiceRuntime] {
        guard !stopping else { return [] }
        return entries.values.compactMap { entry in
            guard !entry.agentChildOnly,
                  entry.state == .ready, let process = entry.process, process.isLive else { return nil }
            return OpenCodeAutomationServiceRuntime(
                generation: entry.generation, version: entry.key.version,
                workingDirectory: entry.workingDirectory, endpoint: process.endpoint)
        }.sorted {
            if $0.version != $1.version { return $0.version < $1.version }
            if $0.workingDirectory != $1.workingDirectory { return $0.workingDirectory < $1.workingDirectory }
            return $0.generation.uuidString < $1.generation.uuidString
        }
    }

    func automationServiceRuntime(_ generation: UUID) -> OpenCodeAutomationServiceRuntime? {
        guard !stopping, let entry = entries[generation], !entry.agentChildOnly,
              entry.state == .ready, let process = entry.process, process.isLive else { return nil }
        return OpenCodeAutomationServiceRuntime(
            generation: generation, version: entry.key.version,
            workingDirectory: entry.workingDirectory, endpoint: process.endpoint)
    }

    /// Recheck after every await that could straddle a restart or drain.
    func isAutomationServiceCurrent(_ generation: UUID) -> Bool {
        automationServiceRuntime(generation) != nil
    }

    /// The unique live bound root for a creator session in this service
    /// generation, regardless of directory. Creation and replacement use it to
    /// prove the provider will not derive a different location from a session
    /// than the folder the caller selected.
    func automationRoot(serviceGeneration: UUID,
                        session: HarnessSessionID) async -> OpenCodeAutomationJumpTarget? {
        guard let entry = entries[serviceGeneration], !entry.agentChildOnly, entry.state == .ready,
              let process = entry.process, process.isLive, !stopping else { return nil }
        var roots: [(TerminalSessionID, OpenCodeGenerationEvents.Root)] = []
        for leaseID in Array(entry.leases) {
            guard let lease = leases[leaseID], lease.ticket.serviceGeneration == serviceGeneration,
                  lease.bound, let events = entry.events,
                  let root = await events.boundRoot(lease.ticket), root.session == session,
                  entries[serviceGeneration] === entry, entry.state == .ready,
                  process.isLive, !stopping,
                  leases[leaseID]?.ticket == lease.ticket,
                  leases[leaseID]?.bound == true else { continue }
            roots.append((lease.ticket.launch.terminalID, root))
        }
        guard let first = roots.first,
              roots.allSatisfy({ $0.1.directory == first.1.directory }) else { return nil }
        return OpenCodeAutomationJumpTarget(
            terminalID: first.0, session: first.1.session, directory: first.1.directory)
    }

    /// The one live bound root in this exact service generation whose session and
    /// canonical directory match. A session ID alone or a directory prefix is
    /// never evidence for a managed jump.
    func automationJump(serviceGeneration: UUID, session: HarnessSessionID,
                        directory: String) async -> OpenCodeAutomationJumpTarget? {
        guard let entry = entries[serviceGeneration], !entry.agentChildOnly, entry.state == .ready,
              let process = entry.process, process.isLive, !stopping,
              let wanted = Self.canonicalDirectory(directory) else { return nil }
        var matches: [OpenCodeAutomationJumpTarget] = []
        for leaseID in Array(entry.leases) {
            guard let lease = leases[leaseID], lease.ticket.serviceGeneration == serviceGeneration,
                  lease.bound, let events = entry.events,
                  let root = await events.boundRoot(lease.ticket),
                  root.session == session,
                  let boundDirectory = Self.canonicalDirectory(root.directory),
                  boundDirectory == wanted,
                  entries[serviceGeneration] === entry, entry.state == .ready,
                  process.isLive, !stopping,
                  leases[leaseID]?.ticket == lease.ticket,
                  leases[leaseID]?.bound == true else { continue }
            matches.append(OpenCodeAutomationJumpTarget(
                terminalID: lease.ticket.launch.terminalID,
                session: root.session, directory: root.directory))
        }
        // Two distinct terminals claiming the same root are ambiguous, not a
        // reason to pick one.
        guard Set(matches.map(\.terminalID)).count == 1, let match = matches.first else { return nil }
        return match
    }

    /// Every unique live bound root in this exact service generation. The root
    /// identity is the session plus its canonical directory; a root claimed by
    /// two distinct terminals is omitted here, before a caller filters for a
    /// live local process. Listing never creates a lease, session or service.
    func automationCreatorCandidates(serviceGeneration: UUID) async
        -> [OpenCodeAutomationJumpTarget] {
        guard let entry = entries[serviceGeneration], !entry.agentChildOnly, entry.state == .ready,
              let process = entry.process, process.isLive, !stopping,
              let events = entry.events else { return [] }
        let tickets = boundTickets(in: entry)
        // Sample roots in one event actor turn. Reject any change to the full
        // ticket set: a newly bound ticket could claim a sampled root too.
        let rootsByTicket = await events.boundRoots(for: Array(tickets))
        guard entries[serviceGeneration] === entry, entry.state == .ready,
              process.isLive, !stopping, boundTickets(in: entry) == tickets else { return [] }
        var roots: [AutomationCreatorRootKey: (target: OpenCodeAutomationJumpTarget,
                                               terminals: Set<TerminalSessionID>)] = [:]
        for (ticket, root) in rootsByTicket {
            guard let directory = Self.canonicalDirectory(root.directory) else { continue }
            let key = AutomationCreatorRootKey(session: root.session, directory: directory)
            let target = OpenCodeAutomationJumpTarget(
                terminalID: ticket.launch.terminalID,
                session: root.session, directory: directory)
            var value = roots[key] ?? (target: target, terminals: [])
            value.terminals.insert(target.terminalID)
            roots[key] = value
        }
        return roots.values.compactMap { value in
            guard value.terminals.count == 1 else { return nil }
            return value.target
        }.sorted {
            if $0.directory != $1.directory { return $0.directory < $1.directory }
            return $0.session.rawValue < $1.session.rawValue
        }
    }

    private func boundTickets(in entry: Entry) -> Set<OpenCodeServiceTicket> {
        Set(entry.leases.compactMap { leaseID -> OpenCodeServiceTicket? in
            guard let lease = leases[leaseID],
                  lease.ticket.serviceGeneration == entry.generation,
                  lease.bound else { return nil }
            return lease.ticket
        })
    }

    private static func canonicalDirectory(_ value: String) -> String? {
        guard value.hasPrefix("/"), !value.utf8.contains(0), value.utf8.count <= 8_192 else { return nil }
        return URL(fileURLWithPath: value).standardizedFileURL.path
    }

    /// A service credential is accepted only while its exact owned process is
    /// live. The endpoint never leaves this registry.
    func agentMessageService(token: String) -> OpenCodeAgentMessageService? {
        guard let (generation, _, _) = agentMessageTransport(forToken: token) else { return nil }
        return .init(generation: generation)
    }

    /// Resolve `OPENCODE_SESSION_ID` only as a hint inside the service selected by
    /// the injected credential. The complete parent chain must terminate at one
    /// live bound root in this exact service; otherwise the sender is unreceptive.
    func agentMessageSender(token: String, sessionID: HarnessSessionID,
                            until deadline: ContinuousClock.Instant) async -> OpenCodeAgentMessageSender? {
        guard let (generation, entry, transport) = agentMessageTransport(forToken: token) else { return nil }
        do {
            let ancestry = try await transport.sessionAncestry(sessionID, directory: nil, until: deadline)
            guard let events = entry.events else { return nil }
            var matches: [OpenCodeAgentMessageTarget] = []
            for leaseID in Array(entry.leases) {
                guard let lease = leases[leaseID], lease.bound,
                      let target = await events.peerTarget(lease.ticket),
                      target.root == ancestry.root, target.directory == ancestry.directory,
                      leases[leaseID]?.ticket == lease.ticket, leases[leaseID]?.bound == true else { continue }
                matches.append(target)
            }
            guard matches.count == 1, let match = matches.first,
                  entries[generation] === entry, entry.state == .ready,
                  hasLiveAgentMessageLease(match) else { return nil }
            leases[match.ticket.leaseID]?.peerLifetime = match.lifetime
            return .init(target: match)
        } catch {
            // An unreadable, moved or raced ancestry chain is unreceptive. It must
            // never fall back to another sender or to a stale service generation.
            return nil
        }
    }

    /// The exact peer-answer dispatch identity. A second CLI attempt must not
    /// POST again even when the provider still lists the request after an
    /// unknown result. Keep claims until the owning generation drains: a
    /// released lease does not prove the provider forgot the request.
    private struct AgentMessageAnswerClaimKey: Hashable {
        let generation: UUID
        let root: HarnessSessionID
        let requestID: String
    }

    private enum AgentMessageAnswerClaim: Equatable {
        case dispatching
        case submitted
        case settled
        case unknown
    }

    private var peerAnswerClaims: [AgentMessageAnswerClaimKey: AgentMessageAnswerClaim] = [:]
    private static let maximumPeerAnswerClaims = 256

    private func answerClaimKey(_ target: OpenCodeAgentMessageTarget,
                                requestID: String) -> AgentMessageAnswerClaimKey {
        .init(generation: target.ticket.serviceGeneration, root: target.root,
              requestID: requestID)
    }

    /// Fails closed for an already-attempted exact request. A known provider
    /// settlement keeps the existing not-pending receipt; an unknown outcome
    /// keeps the unknown receipt. A submitted claim is a distinct existing
    /// receipt because it must never be described as a fresh submission.
    private func existingAnswerClaimError(_ key: AgentMessageAnswerClaimKey)
        -> OpenCodeAgentAnswerError? {
        switch peerAnswerClaims[key] {
        case .dispatching, .unknown: return .outcomeUnknown
        case .submitted: return .alreadySubmitted
        case .settled: return .notPending
        case nil: return nil
        }
    }

    private func finishAnswerClaim(_ key: AgentMessageAnswerClaimKey, as result: AgentMessageAnswerClaim) {
        // Do not reinsert a claim if its generation drained during the POST.
        guard peerAnswerClaims[key] == .dispatching else { return }
        peerAnswerClaims[key] = result
    }

    /// The one live lease bound to the target terminal's exact verified root in
    /// the exact service generation the sender planned against. A lease from a
    /// replacement generation is never a target.
    func agentMessageTarget(for terminalID: TerminalSessionID, generation: UUID)
        async -> OpenCodeAgentMessageTarget? {
        guard let entry = entries[generation], entry.state == .ready,
              entry.process?.isLive == true, let events = entry.events else { return nil }
        var matches: [OpenCodeAgentMessageTarget] = []
        for leaseID in Array(entry.leases) {
            guard let lease = leases[leaseID], lease.bound,
                  lease.ticket.serviceGeneration == generation,
                  lease.ticket.launch.terminalID == terminalID,
                  let target = await events.peerTarget(lease.ticket),
                  leases[leaseID]?.ticket == lease.ticket, leases[leaseID]?.bound == true else { continue }
            matches.append(target)
        }
        guard matches.count == 1, let match = matches.first,
              entries[generation] === entry, entry.state == .ready,
              hasLiveAgentMessageLease(match) else { return nil }
        leases[match.ticket.leaseID]?.peerLifetime = match.lifetime
        return match
    }

    /// Text-only prompt into the already verified bound root. The caller owns the
    /// native-conversation admission gate; that gate must stay closed from its
    /// decision through this call. The exact live lease is revalidated after the
    /// provider preflight and immediately before the POST, so a release, rebind
    /// or generation replacement cannot turn a planned target into another one.
    /// There is no retry and an accepted response is not delivery or a completed turn.
    func submitAgentMessage(_ text: String, to target: OpenCodeAgentMessageTarget,
                            attributedTo source: OpenCodeAgentMessageTarget? = nil,
                            admission: @Sendable () async -> OpenCodeAgentMessageAdmission,
                            commit: @escaping @Sendable (OpenCodeServicePreparedRequest) throws -> Void = { $0.submit() },
                            until deadline: ContinuousClock.Instant) async throws -> OpenCodeAgentMessageAcceptance {
        guard let entry = entries[target.ticket.serviceGeneration], entry.state == .ready,
              let process = entry.process, process.isLive,
              entry.leases.contains(target.ticket.leaseID),
              let lease = leases[target.ticket.leaseID], lease.ticket == target.ticket, lease.bound,
              let events = entry.events else {
            throw OpenCodeServiceError.unavailable
        }
        let bound = await events.peerTarget(target.ticket)
        guard bound == target,
              entries[target.ticket.serviceGeneration] === entry, entry.state == .ready,
              process.isLive else {
            throw OpenCodeServiceError.unavailable
        }
        let transport = OpenCodeV2HTTPTransport(endpoint: process.endpoint, session: .shared)
        return try await transport.submitAgentMessage(
            .init(text: text, session: target.root, directory: target.directory),
            admission: { .open },
            submit: { prepared in
                try await self.submitAgentMessage(prepared, to: target, attributedTo: source, admission: admission,
                                                  commit: commit, until: deadline)
            },
            until: deadline)
    }

    private var agentMessageRootLookupBarrierForTesting: (@Sendable () async -> Void)?

    func setAgentMessageRootLookupBarrierForTesting(_ barrier: (@Sendable () async -> Void)?) {
        agentMessageRootLookupBarrierForTesting = barrier
    }

    /// Test-only pause after the answer's provider preflight and before its
    /// last synchronous dispatch admission. It lets a test revoke the live
    /// permission preference while the answer is in flight.
    private var agentMessageAnswerPreflightBarrierForTesting: (@Sendable () async -> Void)?

    func setAgentMessageAnswerPreflightBarrierForTesting(_ barrier: (@Sendable () async -> Void)?) {
        agentMessageAnswerPreflightBarrierForTesting = barrier
    }

    private func submitAgentMessage(_ prepared: OpenCodeServicePreparedRequest, to target: OpenCodeAgentMessageTarget,
                                    attributedTo source: OpenCodeAgentMessageTarget?,
                                    admission: @Sendable () async -> OpenCodeAgentMessageAdmission,
                                    commit: @escaping @Sendable (OpenCodeServicePreparedRequest) throws -> Void,
                                    until deadline: ContinuousClock.Instant) async throws {
        guard let entry = entries[target.ticket.serviceGeneration], entry.state == .ready,
              let process = entry.process, process.isLive else { throw OpenCodeServiceError.unavailable }
        await agentMessageRootLookupBarrierForTesting?()
        guard await admission() == .open else { throw OpenCodeServiceError.unavailable }
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw OpenCodeServiceError.startupTimedOut }
        // The registry owns live leases; the readers own their root lifetimes.
        // Check both through synchronous POST submission, not across an await.
        guard !stopping, entries[target.ticket.serviceGeneration] === entry, entry.state == .ready,
              process.isLive, hasLiveAgentMessageLease(target),
              source.map(hasLiveAgentMessageLease) ?? true else {
            throw OpenCodeServiceError.unavailable
        }
        let submit = {
            guard try target.lifetime.whileLive({ try commit(prepared) }) != nil
            else { throw OpenCodeServiceError.unavailable }
        }
        if let source, source.lifetime !== target.lifetime {
            guard try source.lifetime.whileLive(submit) != nil else { throw OpenCodeServiceError.unavailable }
        } else { try submit() }
    }

    private func hasLiveAgentMessageLease(_ target: OpenCodeAgentMessageTarget) -> Bool {
        guard !stopping, let entry = entries[target.ticket.serviceGeneration], entry.state == .ready,
              entry.process?.isLive == true, entry.leases.contains(target.ticket.leaseID),
              let lease = leases[target.ticket.leaseID], lease.ticket == target.ticket, lease.bound else { return false }
        return target.lifetime.whileLive({ true }) == true
            && executionPublications.validates(target.ticket.launch, root: target.root.rawValue)
    }

    private struct LiveAgentMessageTarget {
        let entry: Entry
        let process: OpenCodeServiceProcess
        let events: OpenCodeGenerationEvents
    }

    /// Resolves the exact live lease, service generation and bound root. A
    /// prior `agentMessageTarget` value is evidence, not a reservation.
    private func liveAgentMessageTarget(_ target: OpenCodeAgentMessageTarget) async
        -> LiveAgentMessageTarget? {
        guard !stopping,
              target.ticket.hostGeneration == hostGeneration,
              // Only a TUI-owned root is peer-answerable. A native conversation
              // surface may bind an execution root without a TUI expectation;
              // the Host's shared gate stays the primary send/switch veto, and
              // this check keeps the API seam from answering such a root.
              tuiRoots[target.ticket.launch.terminalID]?.session == target.root,
              let entry = entries[target.ticket.serviceGeneration], entry.state == .ready,
              let process = entry.process, process.isLive,
              entry.leases.contains(target.ticket.leaseID),
              let lease = leases[target.ticket.leaseID],
              lease.ticket == target.ticket, lease.bound,
              let events = entry.events else { return nil }
        let root = await events.peerTarget(target.ticket)
        guard root == target,
              !stopping,
              tuiRoots[target.ticket.launch.terminalID]?.session == target.root,
              entries[target.ticket.serviceGeneration] === entry, entry.state == .ready,
              process.isLive, entry.leases.contains(target.ticket.leaseID),
              let current = leases[target.ticket.leaseID],
              current.ticket == target.ticket, current.bound else { return nil }
        return LiveAgentMessageTarget(entry: entry, process: process, events: events)
    }

    /// Bounded read-only discovery for one verified TUI-bound root. Provider
    /// failures, ambiguous ownership and a released/rebound target are all
    /// unreceptive and return nil without posting anything.
    func agentMessagePending(for target: OpenCodeAgentMessageTarget,
                             until deadline: ContinuousClock.Instant)
        async -> OpenCodeAgentMessagePending? {
        guard ContinuousClock.now < deadline,
              let live = await liveAgentMessageTarget(target),
              ContinuousClock.now < deadline else { return nil }
        let transport = OpenCodeV2HTTPTransport(endpoint: live.process.endpoint, session: .shared)
        do {
            let directory = try await transport.verifiedRootDirectory(target.root, until: deadline)
            guard directory == target.directory, ContinuousClock.now < deadline else { return nil }
            let pending = try await transport.peerPending(session: target.root, until: deadline)
            // The model's own root read, pending lists and lease membership are
            // all revalidated after the bounded reads.
            guard await liveAgentMessageTarget(target) != nil,
                  ContinuousClock.now < deadline else { return nil }
            return pending
        } catch {
            return nil
        }
    }

    /// Answers one exact pending request through the already authenticated
    /// service endpoint. The Host owns the shared native conversation gate; it
    /// must keep that gate closed from this call's admission through the POST.
    /// There is one POST and no retry. A settled form (409) or missing
    /// permission (404) is a definite not-pending result; any failure after
    /// dispatch without a provider status is an unknown outcome.
    func answerAgentMessage(_ answer: OpenCodeAgentMessageAnswer,
                            to target: OpenCodeAgentMessageTarget,
                            admission: (@Sendable () async -> OpenCodeAgentMessageAdmission)? = nil,
                            permissionAnswersEnabled: @Sendable () -> Bool = { false },
                            until deadline: ContinuousClock.Instant)
        async throws -> OpenCodeAgentMessageAcceptance {
        guard ContinuousClock.now < deadline else { throw OpenCodeServiceError.startupTimedOut }
        let claimKey = answerClaimKey(target, requestID: answer.requestID)
        if let existing = existingAnswerClaimError(claimKey) { throw existing }
        guard let live = await liveAgentMessageTarget(target),
              ContinuousClock.now < deadline else { throw OpenCodeAgentAnswerError.notPending }
        let transport = OpenCodeV2HTTPTransport(endpoint: live.process.endpoint, session: .shared)

        do {
            let directory = try await transport.verifiedRootDirectory(target.root, until: deadline)
            guard directory == target.directory else { throw OpenCodeAgentAnswerError.notPending }
        } catch let error as OpenCodeAgentAnswerError {
            throw error
        } catch {
            throw OpenCodeAgentAnswerError.notPending
        }

        let prepared: OpenCodeServicePreparedRequest
        do {
            switch answer {
            case .question(let requestID, let fields):
                let forms = try await transport.peerPendingForms(session: target.root, until: deadline)
                guard let form = forms.first(where: { $0.id == requestID }) else {
                    throw OpenCodeAgentAnswerError.notPending
                }
                guard let provider = form.providerAnswer(fields) else {
                    throw OpenCodeAgentAnswerError.invalidAnswer
                }
                let body = try JSONEncoder().encode(OpenCodeAgentMessageFormReply(answer: provider))
                prepared = try live.process.prepareAgentMessageQuestionReply(
                    target.root, formID: requestID, body: body, until: deadline)
            case .permission(let requestID, let decision):
                let permissions = try await transport.peerPendingPermissions(
                    session: target.root, until: deadline)
                let permission = permissions.compactMap {
                    candidate -> OpenCodeAgentMessagePermission? in
                    guard case .answerable(let permission) = candidate else { return nil }
                    return permission
                }.first { $0.requestID == requestID }
                guard permission != nil else { throw OpenCodeAgentAnswerError.notPending }
                let body = try JSONEncoder().encode(
                    OpenCodeAgentMessagePermissionReply(decision: decision))
                prepared = try live.process.prepareAgentMessagePermissionReply(
                    target.root, requestID: requestID, body: body, until: deadline)
            }
        } catch let error as OpenCodeAgentAnswerError {
            throw error
        } catch {
            throw OpenCodeAgentAnswerError.notPending
        }
        defer { prepared.cancel() }

        if let admission, await admission() != .open { throw OpenCodeAgentAnswerError.notPending }
        await agentMessageAnswerPreflightBarrierForTesting?()
        let bound = await live.events.boundRoot(target.ticket)
        try Task.checkCancellation()
        guard bound == .some(.init(session: target.root, directory: target.directory)),
              !stopping,
              tuiRoots[target.ticket.launch.terminalID]?.session == target.root,
              entries[target.ticket.serviceGeneration] === live.entry,
              live.entry.state == .ready, live.process.isLive,
              live.entry.leases.contains(target.ticket.leaseID),
              let lease = leases[target.ticket.leaseID],
              lease.ticket == target.ticket, lease.bound,
              ContinuousClock.now < deadline else {
            throw OpenCodeAgentAnswerError.notPending
        }

        // Hold the exact root incarnation through the live policy read and
        // POST. There is no await between the read and claiming the one code.
        guard try target.lifetime.whileLive({
            if let existing = existingAnswerClaimError(claimKey) { throw existing }
            guard peerAnswerClaims.count < Self.maximumPeerAnswerClaims else {
                throw OpenCodeAgentAnswerError.outcomeUnknown
            }
            if case .permission = answer, !permissionAnswersEnabled() {
                throw OpenCodeAgentAnswerError.permissionDisabled
            }
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw OpenCodeAgentAnswerError.notPending }
            peerAnswerClaims[claimKey] = .dispatching
            prepared.submit()
            return true
        }) == true else {
            throw OpenCodeAgentAnswerError.notPending
        }
        do {
            _ = try await prepared.response()
            guard ContinuousClock.now < deadline else {
                throw OpenCodeAgentAnswerError.outcomeUnknown
            }
            finishAnswerClaim(claimKey, as: .submitted)
            return .accepted
        } catch OpenCodeV2TransportError.httpStatus(let status) where status == 404 || status == 409 {
            finishAnswerClaim(claimKey, as: .settled)
            throw OpenCodeAgentAnswerError.notPending
        } catch {
            finishAnswerClaim(claimKey, as: .unknown)
            throw OpenCodeAgentAnswerError.outcomeUnknown
        }
    }

    private func agentMessageTransport(forToken token: String)
        -> (UUID, Entry, OpenCodeV2HTTPTransport)? {
        guard !token.isEmpty, token.utf8.count <= 512 else { return nil }
        var found: (UUID, Entry, OpenCodeV2HTTPTransport)?
        for (generation, entry) in entries {
            guard entry.state == .ready, let expected = entry.agentMessageToken,
                  OpenCodeAgentMessageToken.matches(token, expected),
                  let process = entry.process, process.isLive else { continue }
            // A token collision is not evidence for either service.
            guard found == nil else { return nil }
            found = (generation, entry, OpenCodeV2HTTPTransport(endpoint: process.endpoint, session: .shared))
        }
        return found
    }

    private func makeLease(entry: Entry, requestID: UUID?, launch: OpenCodeServiceLaunch,
                           at instant: ContinuousClock.Instant) -> OpenCodeServiceTicket {
        let ticket = OpenCodeServiceTicket(hostGeneration: hostGeneration, serviceGeneration: entry.generation, leaseID: UUID(), launch: launch)
        let expiry = Task { [weak self] in
            do { try await Task.sleep(until: instant + .seconds(35), clock: .continuous) } catch { return }
            await self?.expire(ticket)
        }
        leases[ticket.leaseID] = Lease(ticket: ticket, requestID: requestID, expiry: expiry,
                                      readinessDeadline: instant + .seconds(30))
        entry.leases.insert(ticket.leaseID)
        claimStore.register(ticket)
        return ticket
    }

    func awaitReady(_ ticket: OpenCodeServiceTicket) async throws -> URL {
        let entry = try await verifiedEntry(ticket)
        if leases[ticket.leaseID]?.requestID != nil {
            do { try await registerObserver(ticket, entry: entry, allowOrdinaryTUI: true) }
            catch {
                do { try await release(ticket) } catch { Self.cleanupFailure() }
                throw error
            }
        }
        guard let process = entry.process else { throw OpenCodeServiceError.unavailable }
        return process.endpoint.url
    }

    private func verifiedEntry(_ ticket: OpenCodeServiceTicket) async throws -> Entry {
        let entry = try checked(ticket)
        do {
            let process = try await entry.start.value
            _ = try checked(ticket)
            try Task.checkCancellation()
            guard entry.state != .failed else { throw OpenCodeServiceError.unavailable }
            entry.process = process; entry.state = .ready
            return entry
        } catch {
            do { try await release(ticket) }
            catch { Self.cleanupFailure() }
            throw error
        }
    }

    func bind(_ ticket: OpenCodeServiceTicket, process identity: OpenCodeServiceClientIdentity) async throws -> OpenCodeServiceEndpoint {
        let entry = try await verifiedEntry(ticket)
        guard identity.pid > 0, let process = entry.process else { throw OpenCodeServiceError.invalidRequest }
        if OpenCodeConversationCompatibility.supports(entry.key.version) {
            switch leases[ticket.leaseID]?.registration {
            case .ordinary: break
            case .ready(let epoch):
                guard await entry.events?.isCurrent(epoch) == true else { throw OpenCodeServiceError.unavailable }
                if let expected = tuiRoots[ticket.launch.terminalID],
                   await entry.events?.boundRoot(ticket)?.session != expected.session {
                    throw OpenCodeServiceError.unavailable
                }
                _ = try checked(ticket)
                try Task.checkCancellation()
                guard entry.state == .ready else { throw OpenCodeServiceError.unavailable }
            case nil: throw OpenCodeServiceError.invalidRequest
            }
        }
        if let owner = leases[ticket.leaseID]?.process, owner != identity { throw OpenCodeServiceError.invalidRequest }
        leases[ticket.leaseID]?.expiry.cancel()
        leases[ticket.leaseID]?.process = identity
        leases[ticket.leaseID]?.bound = true
        claimStore.bind(ticket)
        return process.endpoint
    }

    /// A conversation surface owns a lease without a peer process. It is still a bound
    /// lease for cleanup ownership: End must be able to interrupt its exclusive work.
    func bindConversation(_ ticket: OpenCodeServiceTicket) async throws -> OpenCodeServiceEndpoint {
        _ = try checked(ticket)
        guard leases[ticket.leaseID]?.requestID == nil else { throw OpenCodeServiceError.invalidRequest }
        let entry = try await verifiedEntry(ticket)
        try await registerObserver(ticket, entry: entry, allowOrdinaryTUI: false)
        guard let process = entry.process, leases[ticket.leaseID]?.ticket == ticket,
              leases[ticket.leaseID]?.requestID == nil else { throw OpenCodeServiceError.invalidRequest }
        leases[ticket.leaseID]?.expiry.cancel()
        leases[ticket.leaseID]?.bound = true
        claimStore.bind(ticket)
        return process.endpoint
    }

    func generationEvents(_ ticket: OpenCodeServiceTicket) throws -> OpenCodeGenerationEvents? {
        let entry = try checked(ticket)
        guard case .ready = leases[ticket.leaseID]?.registration else { return nil }
        return entry.events
    }

    func takePresentation(_ ticket: OpenCodeServiceTicket) throws -> AsyncThrowingStream<OpenCodeV2Inbound, any Error>? {
        _ = try checked(ticket)
        let stream = leases[ticket.leaseID]?.presentation
        leases[ticket.leaseID]?.presentation = nil
        return stream
    }

    func bindExecutionRoot(_ session: HarnessSessionID, ticket: OpenCodeServiceTicket,
                           directory: String? = nil, fresh: Bool = false) async throws {
        let entry = try checked(ticket)
        guard entry.state == .ready, let events = entry.events,
              case .ready = leases[ticket.leaseID]?.registration,
              let epoch = await events.currentRegistration() else {
            throw OpenCodeServiceError.unavailable
        }
        let alreadyBound = await events.isBound(ticket, root: session, directory: directory, epoch: epoch)
        guard try checked(ticket) === entry, entry.state == .ready,
              case .ready = leases[ticket.leaseID]?.registration else { throw OpenCodeServiceError.unavailable }
        try Task.checkCancellation()
        if alreadyBound {
            // The existing binding already owns the captured floor and cursor.
            // Re-reading or re-binding it would add a second feed-like read.
            return
        }
        try await bindExecutionRoot(session, directory: directory, fresh: fresh, events: events, epoch: epoch,
                                    ticket: ticket, deadline: .now + .seconds(2))
    }

    private func registerObserver(_ ticket: OpenCodeServiceTicket, entry: Entry, allowOrdinaryTUI: Bool) async throws {
        guard OpenCodeConversationCompatibility.supports(entry.key.version) else { return }
        guard let lease = leases[ticket.leaseID], lease.ticket == ticket, !lease.registering,
              let process = entry.process else { throw OpenCodeServiceError.invalidRequest }
        if let registration = lease.registration {
            if case .ordinary = registration { return }
            if case .ready(let epoch) = registration, await entry.events?.isCurrent(epoch) == true {
                _ = try checked(ticket)
                try Task.checkCancellation()
                guard entry.state == .ready else { throw OpenCodeServiceError.unavailable }
                return
            }
            throw OpenCodeServiceError.unavailable
        }
        leases[ticket.leaseID]?.registering = true
        defer { leases[ticket.leaseID]?.registering = false }
        if let barrier = registrationEntryBarrierForTesting {
            // Exact entry seam: the lease is marked registering but no HTTP
            // subscription has started. A cancel or release that fires while
            // this await is parked proves a real in-progress observer wait,
            // not a timeout fallback masked by fixture startup latency.
            await barrier()
        }
        let events = entry.events ?? OpenCodeGenerationEvents(
            transport: OpenCodeV2HTTPTransport(endpoint: process.endpoint, session: .shared), publications: executionPublications)
        entry.events = events
        let deadline = lease.readinessDeadline
        // Existing cores get the new launch's deadline; startup itself owns the earlier budget.
        guard .now < deadline else { throw OpenCodeServiceError.startupTimedOut }
        if !allowOrdinaryTUI {
            let stream = await events.presentation(startReader: false)
            _ = try checked(ticket)
            try Task.checkCancellation()
            leases[ticket.leaseID]?.presentation = stream
        }
        // Production keeps the hard 700 ms registration observation cap. A
        // test-only override widens it for deterministic positive-path coverage
        // under load; timeout/cancel/refusal tests never opt in and still fail
        // closed on the lease readiness deadline.
        let registrationCap = registrationWindowForTesting ?? .milliseconds(700)
        let epoch = try await events.registration(until: min(deadline, .now + registrationCap))
        _ = try checked(ticket)
        try Task.checkCancellation()
        guard entry.state == .ready else { throw OpenCodeServiceError.unavailable }
        guard .now < deadline else { throw OpenCodeServiceError.startupTimedOut }
        guard let epoch else {
            guard allowOrdinaryTUI else { throw OpenCodeServiceError.unavailable }
            leases[ticket.leaseID]?.registration = .ordinary
            return
        }
        if allowOrdinaryTUI, let root = tuiRoots[ticket.launch.terminalID] {
            // A resumed TUI root is an existing session: only live starts
            // strictly above its captured durable watermark may be claimed.
            // An unprovable fence keeps the TUI usable but never claims a turn.
            try await bindExecutionRoot(root.session, directory: root.directory, fresh: false,
                                        events: events, epoch: epoch, ticket: ticket, deadline: deadline)
        }
        leases[ticket.leaseID]?.registration = .ready(epoch)
    }

    private func bindExecutionRoot(_ session: HarnessSessionID, directory: String?, fresh: Bool,
                                   events: OpenCodeGenerationEvents, epoch: UUID,
                                   ticket: OpenCodeServiceTicket, deadline: ContinuousClock.Instant) async throws {
        var proof = try await events.verifyRoot(session, directory: directory, until: deadline)
        var floor: OpenCodeExecutionFloor = .open
        if !fresh {
            do {
                let captured = try await events.durableFloor(session, until: deadline)
                floor = captured.sequence.map(OpenCodeExecutionFloor.after) ?? .open
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // An existing root whose durable fence cannot be proven stays
                // bound for presentation only. It never claims a turn and never
                // invents a completion from time or receipt order.
                floor = .unproven
            }
            if floor != .unproven {
                // Never adopt a watermark read across a root move.
                proof = try await events.verifyRoot(session, directory: proof.root.directory, until: deadline)
            }
        }
        let entry = try checked(ticket)
        try Task.checkCancellation()
        guard entry.state == .ready, await events.isCurrent(epoch) else {
            throw OpenCodeServiceError.unavailable
        }
        try await events.bind(proof, ticket: ticket, epoch: epoch, floor: floor)
        do {
            _ = try checked(ticket)
            try Task.checkCancellation()
            guard entry.state == .ready else { throw OpenCodeServiceError.unavailable }
        } catch {
            await events.unbind(ticket)
            throw error
        }
    }

    /// A processless GUI lease is a real commitment. PID liveness neither proves
    /// this binding nor replaces the shared claim decision used by `end`.
    func assertConversationCommitment(_ ticket: OpenCodeServiceTicket) throws {
        guard ticket.hostGeneration == hostGeneration else { throw OpenCodeServiceError.wrongGeneration }
        guard !stopping, let lease = leases[ticket.leaseID], lease.ticket == ticket,
              lease.bound, lease.requestID == nil, lease.process == nil,
              let entry = entries[ticket.serviceGeneration], entry.state == .ready,
              entry.leases.contains(ticket.leaseID),
              !unconfirmedCleanup.contains(ticket.leaseID) else {
            throw OpenCodeServiceError.cleanupUnconfirmed
        }
    }

    /// A missing lease is not success. Only the exact already-recorded receipt
    /// can join/replay this cleanup; an unknown effect remains a failed task.
    func releaseConversation(_ receipt: HostConversationStopReceipt,
                             commitment: HostSourceEndCommitment? = nil) async throws {
        try commitment?.assertMatches(receipt.identity)
        let ticket = receipt.identity.ticket
        if let previous = conversationStops[ticket.leaseID] {
            guard previous.receipt == receipt else { throw OpenCodeServiceError.invalidRequest }
            try await previous.task.value
            return
        }
        try assertConversationCommitment(ticket)
        let task = Task {
            try assertConversationCommitment(ticket)
            switch receipt.identity.purpose {
            case .replacementRelease, .provisionalDiscard:
                let drain: Task<Void, any Error>?
                if let commitment { drain = try commitment.submit { try beginRelease(ticket) } }
                else { drain = try beginRelease(ticket) }
                if let drain { try await finishRelease(ticket, drain: drain) }
            case .userEnd, .upgrade, .maintenance:
                // Retain GUI-bound lease ownership and the canonical shared
                // execution claim checks, even though there is no peer PID.
                try await end([ticket], commitment: commitment, conversationStop: receipt)
            }
            guard !stopping else { throw OpenCodeServiceError.cleanupUnconfirmed }
        }
        conversationStops[ticket.leaseID] = ConversationStop(receipt: receipt, task: task)
        pendingConversationStops.insert(ticket.leaseID)
        defer { pendingConversationStops.remove(ticket.leaseID) }
        do { try await task.value }
        catch {
            unconfirmedCleanup.insert(ticket.leaseID)
            throw error
        }
    }

    func release(_ ticket: OpenCodeServiceTicket) async throws {
        guard !pendingConversationStops.contains(ticket.leaseID) else { throw OpenCodeServiceError.cleanupUnconfirmed }
        guard let drain = try beginRelease(ticket) else { return }
        try await finishRelease(ticket, drain: drain)
    }

    func hasPendingCleanup() -> Bool {
        !leases.isEmpty || !endingOperations.isEmpty || !endingByLease.isEmpty
            || !drains.isEmpty || !unconfirmedCleanup.isEmpty || !pendingConversationStops.isEmpty
    }

    func hasEndingOperationForTesting() -> Bool { !endingOperations.isEmpty }

    func hasUnconfirmedCleanup() -> Bool { !unconfirmedCleanup.isEmpty }

    /// Read-only fixture evidence that the exact controlled lease is still in
    /// this replacement registry. It is not a cleanup acknowledgement.
    func hasLeaseForTesting(terminalID: TerminalSessionID) -> Bool {
        leases.values.contains { $0.ticket.launch.terminalID == terminalID }
    }

    /// Read-only proof for messaging-isolation tests. A managed agent child
    /// generation has no peer-messaging credential.
    func agentMessageTokenForTesting(generation: UUID) -> String? {
        entries[generation]?.agentMessageToken
    }

    func cancel(requestID: UUID) async {
        guard let reservation = requests[requestID], leases[reservation.ticket.leaseID]?.bound == false else { return }
        do { try await release(reservation.ticket) } catch { Self.cleanupFailure() }
    }

    func shutdown() async {
        if let shutdownTask { await shutdownTask.value; return }
        stopping = true
        for lease in leases.values { lease.peerLifetime?.revoke() }
        let task = Task { await self.finishShutdown() }
        shutdownTask = task
        await task.value
    }

    private func finishShutdown() async {
        if let barrier = shutdownBarrierForTesting { await barrier() }
        for operation in conversationStops.values {
            do { try await operation.task.value } catch { Self.cleanupFailure() }
        }
        // Every ending producer was created before `stopping` closed new end
        // admission. Join those exact tasks and remove their maps before lease
        // cleanup, so no prepared interrupt, release or failure mutation can
        // resume after this shutdown returns.
        let ending = Array(endingOperations.values)
        for operation in ending {
            do { try await operation.task.value } catch { Self.cleanupFailure() }
        }
        for operation in ending {
            for ticket in operation.tickets
            where endingByLease[ticket.leaseID]?.id == operation.id {
                endingByLease.removeValue(forKey: ticket.leaseID)
            }
            if endingOperations[operation.generation]?.id == operation.id {
                endingOperations.removeValue(forKey: operation.generation)
            }
        }
        for lease in leases.values { lease.expiry.cancel(); claimStore.remove(lease.ticket) }
        peerAnswerClaims.removeAll()
        leases.removeAll(); requests.removeAll(); pins.removeAll()
        for entry in Array(entries.values) { _ = drain(entry) }
        // Existing ending operations can create a drain after the first
        // snapshot. Keep joining until no drain remains, then clear only the
        // drains observed in this operation.
        while true {
            let generations = Array(drains.keys)
            guard !generations.isEmpty else { break }
            for generation in generations {
                guard let task = drains[generation] else { continue }
                do { try await task.value } catch { Self.cleanupFailure() }
            }
            for generation in generations { drains.removeValue(forKey: generation) }
        }
    }

    func observe(ticket: OpenCodeServiceTicket, report: OpenCodeBridgeSnapshot, at instant: ContinuousClock.Instant) {
        guard leases[ticket.leaseID]?.ticket == ticket else { return }
        claimStore.observe(terminalID: ticket.launch.terminalID, report: report, at: instant)
    }
    func monitoringLost(ticket: OpenCodeServiceTicket) {
        claimStore.monitoringLost(terminalID: ticket.launch.terminalID, bridgeID: ticket.launch.bridgeID)
    }
    nonisolated func observeValidated(terminalID: TerminalSessionID, report: OpenCodeBridgeSnapshot, at instant: ContinuousClock.Instant) {
        claimStore.observe(terminalID: terminalID, report: report, at: instant)
    }
    nonisolated func monitoringLost(terminalID: TerminalSessionID, bridgeID: UUID) {
        claimStore.monitoringLost(terminalID: terminalID, bridgeID: bridgeID)
    }
    func endTerminals(_ ids: Set<TerminalSessionID>,
                      commitment: HostSourceEndCommitment? = nil) async throws {
        try await end(Set(leases.values.filter { ids.contains($0.ticket.launch.terminalID) }.map(\.ticket)),
                      commitment: commitment)
    }
    func end(_ tickets: Set<OpenCodeServiceTicket>,
             commitment: HostSourceEndCommitment? = nil,
             conversationStop: HostConversationStopReceipt? = nil) async throws {
        // Explicit shutdown owns all teardown once started. New end requests must
        // not create producers that could submit after the published shutdown.
        guard !stopping else { throw OpenCodeServiceError.unavailable }
        for ticket in tickets {
            if pendingConversationStops.contains(ticket.leaseID),
               conversationStops[ticket.leaseID]?.receipt != conversationStop {
                throw OpenCodeServiceError.cleanupUnconfirmed
            }
            guard ticket.hostGeneration == hostGeneration else { throw OpenCodeServiceError.wrongGeneration }
            if unconfirmedCleanup.contains(ticket.leaseID) { throw OpenCodeServiceError.cleanupUnconfirmed }
            if let lease = leases[ticket.leaseID], lease.ticket != ticket { throw OpenCodeServiceError.wrongGeneration }
            if let operation = endingByLease[ticket.leaseID], !operation.tickets.contains(ticket) { throw OpenCodeServiceError.wrongGeneration }
        }
        var operations: [UUID: EndingOperation] = [:]
        for generation in Set(tickets.map(\.serviceGeneration)) {
            var fresh: Set<OpenCodeServiceTicket> = []
            for ticket in tickets where ticket.serviceGeneration == generation {
                if let operation = endingByLease[ticket.leaseID] {
                    operations[operation.id] = operation
                } else if leases[ticket.leaseID]?.ticket == ticket { fresh.insert(ticket) }
            }
            guard !fresh.isEmpty else { continue }
            let requested = fresh, previous = endingOperations[generation]?.task
            let task = Task {
                // Order work within one service. Duplicate callers join their original
                // ticket operation below, so this barrier cannot discard their error.
                if let previous { _ = await previous.result }
                let active = requested.filter { leases[$0.leaseID]?.ticket == $0 }
                try await endGroup(active, generation: generation, commitment: commitment)
            }
            let operation = EndingOperation(generation: generation, tickets: requested, task: task)
            endingOperations[generation] = operation
            for ticket in requested { endingByLease[ticket.leaseID] = operation }
            operations[operation.id] = operation
        }
        // Start all independent groups before joining any: the native EOF/TERM grace
        // is per group and must not accumulate past the existing GUI RPC deadline.
        var failure: (any Error)?
        for operation in operations.values {
            do { try await operation.task.value } catch { failure = error }
            for ticket in operation.tickets where endingByLease[ticket.leaseID]?.id == operation.id {
                endingByLease.removeValue(forKey: ticket.leaseID)
            }
            if endingOperations[operation.generation]?.id == operation.id { endingOperations.removeValue(forKey: operation.generation) }
        }
        if let failure { throw failure }
    }
    private func endGroup(_ tickets: Set<OpenCodeServiceTicket>, generation: UUID,
                          commitment: HostSourceEndCommitment?) async throws {
        guard let entry = entries[generation] else { return }
        let ids = Set(tickets.map(\.leaseID))
        let bound = Set(tickets.filter { leases[$0.leaseID]?.bound == true }.map(\.leaseID))
        if let barrier = submissionBarrierForTesting { await barrier() }
        var failure: OpenCodeServiceError?
        if !bound.isEmpty, !entry.leases.isSubset(of: ids) {
            let decision = claimStore.decision(service: generation, ending: bound, live: entry.leases, at: .now)
            if case .exclusive(let targets) = decision {
                do {
                    let process = try await entry.start.value
                    let deadline = ContinuousClock.now + .seconds(2)
                    for target in targets {
                        guard entries[generation] === entry,
                              claimStore.decision(service: generation, ending: bound, live: entry.leases, at: .now) == decision else { throw OpenCodeServiceError.cleanupUnconfirmed }
                        // The task is prepared before admission and resumed by the
                        // admitted synchronous submission, so no revocation can
                        // occur between the permit check and the HTTP submission.
                        let prepared = try process.prepareInterrupt(target, until: deadline)
                        defer { prepared.cancel() }
                        if let barrier = admissionSubmissionBarrierForTesting { await barrier() }
                        if let commitment {
                            try commitment.submit {
                                prepared.submit()
                                // The probe sits inside the admitted synchronous
                                // submission, not at Local caller entry.
                                cleanupSubmissionProbeForTesting?()
                            }
                        } else {
                            prepared.submit()
                            cleanupSubmissionProbeForTesting?()
                        }
                        _ = try await process.finishInterrupt(prepared)
                    }
                    guard claimStore.decision(service: generation, ending: bound, live: entry.leases, at: .now) == decision else { throw OpenCodeServiceError.cleanupUnconfirmed }
                } catch let rejection as SourceEndAdmissionFailure {
                    throw rejection
                } catch { failure = .cleanupUnconfirmed }
            } else { failure = .cleanupUnconfirmed }
        }
        // End the TUI lease even when execution ownership could not be proved. The caller
        // receives an explicit cleanup error; unrelated clients and their service survive.
        for ticket in tickets {
            if let barrier = admissionSubmissionBarrierForTesting { await barrier() }
            do {
                let drain: Task<Void, any Error>?
                if let commitment {
                    // Lease/claim removal and drain initiation are one synchronous
                    // local submission under the admitted permit.
                    drain = try commitment.submit { try beginRelease(ticket) }
                } else {
                    drain = try beginRelease(ticket)
                }
                if let drain { try await finishRelease(ticket, drain: drain) }
            } catch let rejection as SourceEndAdmissionFailure {
                throw rejection
            } catch { failure = .cleanupUnconfirmed }
        }
        if let failure {
            for ticket in tickets { unconfirmedCleanup.insert(ticket.leaseID) }
            throw failure
        }
    }

    /// Synchronous destructive prefix of a release. It removes the exact lease
    /// and claim, cancels its expiry and starts the owner's existing drain.
    private func beginRelease(_ ticket: OpenCodeServiceTicket) throws -> Task<Void, any Error>? {
        guard ticket.hostGeneration == hostGeneration else { throw OpenCodeServiceError.wrongGeneration }
        guard let lease = leases[ticket.leaseID] else { return nil } // A completed release is idempotent.
        guard lease.ticket == ticket else { throw OpenCodeServiceError.wrongGeneration }
        lease.peerLifetime?.revoke()
        leases.removeValue(forKey: ticket.leaseID)
        claimStore.remove(ticket)
        if let requestID = lease.requestID { requests.removeValue(forKey: requestID) }
        lease.expiry.cancel()
        // Only a real lease past its guards reaches this synchronous prefix.
        // An empty endTerminals set never does, and elapsed time is not evidence.
        cleanupSubmissionProbeForTesting?()
        tuiRoots[ticket.launch.terminalID] = nil
        guard let entry = entries[ticket.serviceGeneration] else { return nil }
        if let events = entry.events { Task { await events.unbind(ticket) } }
        entry.leases.remove(ticket.leaseID)
        guard entry.leases.isEmpty else { return nil }
        return drain(entry)
    }

    private func finishRelease(_ ticket: OpenCodeServiceTicket,
                               drain: Task<Void, any Error>) async throws {
        do { try await drain.value }
        catch {
            unconfirmedCleanup.insert(ticket.leaseID)
            drains.removeValue(forKey: drainIdentifier(ticket))
            throw error
        }
        drains.removeValue(forKey: drainIdentifier(ticket))
    }

    private func drainIdentifier(_ ticket: OpenCodeServiceTicket) -> UUID { ticket.serviceGeneration }

    private func checked(_ ticket: OpenCodeServiceTicket) throws -> Entry {
        guard ticket.hostGeneration == hostGeneration, let lease = leases[ticket.leaseID], lease.ticket == ticket,
              let entry = entries[ticket.serviceGeneration], entry.state != .stopping else { throw OpenCodeServiceError.wrongGeneration }
        return entry
    }

    private func drain(_ entry: Entry) -> Task<Void, any Error> {
        if let existing = drains[entry.generation] { return existing }
        entry.state = .stopping
        // A terminal pin is terminal state. Keep it until explicit unpin so a later
        // acquisition fails for the gone generation instead of starting a new core.
        if reuse[entry.key] == entry.generation { reuse.removeValue(forKey: entry.key) }
        if agentChildReuse[entry.key] == entry.generation { agentChildReuse.removeValue(forKey: entry.key) }
        entries.removeValue(forKey: entry.generation)
        peerAnswerClaims = peerAnswerClaims.filter { $0.key.generation != entry.generation }
        let start = entry.start
        let events = entry.events
        start.cancel()
        let task = Task<Void, any Error> {
            await events?.close()
            // A failed/cancelled start already performs and joins its own process cleanup.
            if case .success(let process) = await start.result { try await process.stop() }
        }
        drains[entry.generation] = task
        return task
    }

    private func becameReady(_ generation: UUID, process: OpenCodeServiceProcess) {
        guard let entry = entries[generation], entry.state == .starting else { return }
        entry.process = process; entry.state = .ready
    }

    private func failed(_ generation: UUID) {
        guard let entry = entries[generation], entry.state != .stopping else { return }
        entry.state = .failed
        if let events = entry.events { Task { await events.close() } }
        for id in entry.leases {
            if let ticket = leases[id]?.ticket { claimStore.monitoringLost(terminalID: ticket.launch.terminalID, bridgeID: ticket.launch.bridgeID) }
        }
        if reuse[entry.key] == generation { reuse.removeValue(forKey: entry.key) }
        if agentChildReuse[entry.key] == generation { agentChildReuse.removeValue(forKey: entry.key) }
    }

    private func expire(_ ticket: OpenCodeServiceTicket) async {
        guard leases[ticket.leaseID]?.ticket == ticket, leases[ticket.leaseID]?.bound == false else { return }
        do { try await release(ticket) } catch { Self.cleanupFailure() }
    }

    private static func cleanupFailure() { FileHandle.standardError.write(Data("MuxHaven: owned OpenCode service cleanup failed\n".utf8)) }
}
#endif
