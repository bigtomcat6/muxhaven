import Foundation
import MuxHavenCore

/// Durable admission floor for one verified root binding. `.open` is used only
/// when no earlier execution is possible (a root this GUI created before its
/// first prompt) or when a validated `log.synced` marker proves an empty log.
/// `.after` excludes every durable row at or below the captured watermark.
enum OpenCodeExecutionFloor: Equatable, Sendable {
    case open
    case after(UInt64)
    /// The exact-root durable fence could not be proven. The verified root may
    /// still be bound (so presentation and the TUI root check continue), but no
    /// start can be claimed and no result can be paired from it.
    case unproven
}

/// Bridge queues may ask who owns a result, but never advance the execution cursor.
/// The lock covers only this publication index; a sink is invoked after releasing it.
final class OpenCodeExecutionPublications: @unchecked Sendable {
    struct Turn: Sendable {
        let id: String
        let result: AgentTurnResult
        var historyOnly = false
    }
    typealias Sink = @Sendable (OpenCodeServiceLaunch, Turn) -> Bool
    private struct Scope {
        let root: String
        var valid = true
        var seenExpected = false
        /// Exact turn identities this Host reader claimed from a typed start.
        /// Suppression is per claimed turn, never per root.
        var claims: [String] = []
    }
    private let lock = NSLock()
    private var scopes: [OpenCodeServiceLaunch: Scope] = [:]
    private var sinks: [TerminalSessionID: Sink] = [:]
    private struct StagedReports {
        let source: OpenCodeServiceLaunch
        let replacement: TerminalSessionID
        let root: String
        var pending: [(OpenCodeServiceLaunch, Turn)] = []
    }
    private var stages: [UUID: StagedReports] = [:]

    func stage(_ operation: UUID, source: OpenCodeServiceLaunch, replacement: TerminalSessionID, root: String) {
        lock.withLock { stages[operation] = StagedReports(source: source, replacement: replacement, root: root) }
    }

    func finish(_ operation: UUID, target: OpenCodeServiceLaunch?, paired: String? = nil) {
        let pending: [Turn] = lock.withLock {
            guard let stage = stages.removeValue(forKey: operation), let target,
                  let scope = scopes[target], scope.valid, scope.root == stage.root else { return [] }
            var seen = Set(scope.claims)
            if let paired { seen.insert(paired) }
            return stage.pending.compactMap { _, turn in seen.insert(turn.id).inserted ? turn : nil }
        }
        if let target {
            for turn in pending { _ = deliver(target, turn: turn) }
        }
    }

    func bind(_ launch: OpenCodeServiceLaunch, root: String) {
        lock.withLock {
            if scopes[launch]?.root != root { scopes[launch] = Scope(root: root) }
            else { scopes[launch]?.valid = true }
        }
    }
    func validates(_ launch: OpenCodeServiceLaunch, root: String) -> Bool {
        lock.withLock { scopes[launch]?.root == root && scopes[launch]?.valid == true }
    }
    func retire(_ terminal: TerminalSessionID) {
        lock.withLock {
            sinks[terminal] = nil
            scopes = scopes.filter { $0.key.terminalID != terminal }
        }
    }
    func install(_ terminal: TerminalSessionID, _ sink: Sink?) { lock.withLock { sinks[terminal] = sink } }
    func protect(_ launch: OpenCodeServiceLaunch, start: String) {
        lock.withLock {
            guard var scope = scopes[launch], !scope.claims.contains(start) else { return }
            scope.claims.append(start)
            if scope.claims.count > 32 { scope.claims.removeFirst() }
            scopes[launch] = scope
        }
    }
    /// A transport gap or an disproven binding invalidates the start claim even
    /// when an already-paired result is retained for later settlement.
    func release(_ launch: OpenCodeServiceLaunch, start: String) {
        lock.withLock {
            scopes[launch]?.claims.removeAll { $0 == start }
        }
    }
    func suppress(_ launch: OpenCodeServiceLaunch, report: OpenCodeBridgeSnapshot, turn: Turn? = nil,
                  announcesOutcome: Bool = false) -> Bool {
        lock.withLock {
            if let scope = scopes[launch] {
                if report.complete, report.rootSessionID == scope.root { scopes[launch]?.seenExpected = true }
                if report.disposed == true || (report.complete && report.rootSessionID != scope.root &&
                    (report.rootSessionID != nil || scope.seenExpected)) {
                    // Presentation may disprove ownership; it can never establish it.
                    scopes[launch]?.valid = false
                    scopes[launch]?.claims.removeAll()
                }
            }
            if let operation = stages.first(where: {
                $0.value.source == launch || $0.value.replacement == launch.terminalID
            })?.key, var stage = stages[operation] {
                guard report.disposed != true, report.rootSessionID == stage.root else {
                    if report.complete || report.disposed == true {
                        stage.pending.removeAll { $0.0 == launch }
                        stages[operation] = stage
                    }
                    return false
                }
                if scopes[launch]?.valid != false {
                    if let index = stage.pending.firstIndex(where: { $0.0 == launch && $0.1.id == report.turnID }) {
                        if announcesOutcome { stage.pending[index].1.historyOnly = false }
                    } else if let turn {
                        stage.pending.append((launch, turn))
                        if stage.pending.count > 32 { stage.pending.removeFirst() }
                    }
                    stages[operation] = stage
                }
                return true
            }
            guard let scope = scopes[launch], scope.valid, report.rootSessionID == scope.root else {
                return false
            }
            // Restore the existing attention policy: only the exact turn this
            // reader claimed is a duplicate. An ordinary independently
            // authenticated reporter owns every other completion.
            return report.turnID.map(scope.claims.contains) == true
        }
    }
    func deliver(_ launch: OpenCodeServiceLaunch, turn: Turn) -> Bool {
        let sink: Sink? = lock.withLock {
            guard let scope = scopes[launch], scope.valid, scope.root == turn.result.session?.rawValue else { return nil }
            return sinks[launch.terminalID]
        }
        return sink?(launch, turn) ?? false
    }
}

/// The verified service entry, not a surface, owns this single HTTP subscription.
/// Presentation listeners can be dropped independently and never back up the reader.
actor OpenCodeGenerationEvents {
    struct Root: Equatable, Sendable {
        let session: HarnessSessionID
        let directory: String
    }

    struct VerifiedRoot: Sendable {
        let root: Root
        fileprivate let revision: UInt64
    }

    private struct Binding {
        let root: Root
        var peerLifetime = OpenCodePeerRootLifetime()
        var epoch: UUID
        var floor: OpenCodeExecutionFloor
        var cursor: UInt64?
        var seen: [String] = []
        var start: (id: String, date: Date)?
        var claim: String?
        var result: OpenCodeExecutionPublications.Turn?
        var delivered: AgentTurnResult?
        var stage: Stage?
    }
    private struct Stage {
        let operation: UUID
        let replacement: TerminalSessionID
    }
    /// A fully paired result observed before the reader epoch ended. The result
    /// is exact evidence; only the next settlement decides its recipient.
    private struct DetachedResult {
        let source: OpenCodeServiceTicket
        let root: Root
        let replacement: TerminalSessionID
        let result: OpenCodeExecutionPublications.Turn?
    }

    private let transport: OpenCodeV2HTTPTransport
    private let publications: OpenCodeExecutionPublications
    private var reader: Task<Void, Never>?
    private var epoch: UUID?
    private var registered: UUID?
    private var lastBodyAt: ContinuousClock.Instant?
    private var rootRevision: UInt64 = 0
    private var closed = false
    private var waiters: [UUID: AsyncStream<UUID>.Continuation] = [:]
    private var listeners: [UUID: AsyncThrowingStream<OpenCodeV2Inbound, any Error>.Continuation] = [:]
    private var bindings: [OpenCodeServiceTicket: Binding] = [:]
    private var detached: [UUID: DetachedResult] = [:]

    init(transport: OpenCodeV2HTTPTransport, publications: OpenCodeExecutionPublications) {
        self.transport = transport
        self.publications = publications
    }

    deinit { reader?.cancel() }

    private func start() {
        guard !closed, reader == nil else { return }
        let token = UUID(), stream = transport.events()
        epoch = token
        reader = Task { [weak self] in
            do {
                for try await item in stream {
                    try Task.checkCancellation()
                    guard await self?.receive(item, epoch: token) == true else { break }
                }
            } catch { /* every termination revokes the epoch */ }
            await self?.end(token, retainDetached: true)
        }
    }

    /// Only a timeout of a still-open, unregistered stream is eligible for TUI fallback.
    func registration(until deadline: ContinuousClock.Instant) async throws -> UUID? {
        try Task.checkCancellation()
        if let registered { return registered }
        guard !closed else { throw OpenCodeServiceError.unavailable }
        start()
        let token = UUID()
        let pair = AsyncStream<UUID>.makeStream(bufferingPolicy: .bufferingNewest(1))
        waiters[token] = pair.continuation
        defer { waiters.removeValue(forKey: token)?.finish() }
        let result = try await withThrowingTaskGroup(of: UUID?.self) { group in
            group.addTask {
                var iterator = pair.stream.makeAsyncIterator()
                guard let value = await iterator.next() else { throw OpenCodeServiceError.unavailable }
                return value
            }
            group.addTask {
                try await Task.sleep(until: deadline, clock: .continuous)
                return nil
            }
            defer { group.cancelAll() }
            return try await group.next() ?? nil
        }
        try Task.checkCancellation()
        guard !closed, epoch != nil, result == nil || result == registered else { throw OpenCodeServiceError.unavailable }
        return result
    }

    func presentation(startReader: Bool = true) -> AsyncThrowingStream<OpenCodeV2Inbound, any Error> {
        let pair = AsyncThrowingStream<OpenCodeV2Inbound, any Error>.makeStream(bufferingPolicy: .bufferingOldest(256))
        guard !closed else { pair.continuation.finish(); return pair.stream }
        let id = UUID()
        listeners[id] = pair.continuation
        pair.continuation.onTermination = { [weak self] _ in Task { await self?.removeListener(id) } }
        if startReader { start() }
        // Do not substitute the initial registration for presentation freshness.
        if let lastBodyAt, lastBodyAt.duration(to: .now) < .seconds(15) {
            _ = pair.continuation.yield(.activity)
        }
        return pair.stream
    }

    private func removeListener(_ id: UUID) { listeners[id] = nil }

    /// Capture the exact root's durable watermark through one bounded one-shot
    /// read on this service. A missing marker or malformed shape throws: adoption
    /// stays unknown and no start can be claimed.
    func durableFloor(_ session: HarnessSessionID, until deadline: ContinuousClock.Instant) async throws -> OpenCodeV2LogFloor {
        try await transport.durableFloor(session, until: deadline)
    }

    func bind(_ proof: VerifiedRoot, ticket: OpenCodeServiceTicket, epoch: UUID, floor: OpenCodeExecutionFloor) throws {
        guard registered == epoch, proof.revision == rootRevision else { throw OpenCodeServiceError.unavailable }
        let root = proof.root
        if let existing = bindings[ticket], existing.root == root, existing.epoch == epoch,
           publications.validates(ticket.launch, root: root.session.rawValue) {
            // An exact rebind (for example immediately before another prompt)
            // preserves the original cursor, claimed start and floor. Only a
            // previously unprovable fence may be replaced by a proven one.
            if case .unproven = existing.floor, case .unproven = floor {} else if case .unproven = existing.floor {
                var updated = existing
                updated.floor = floor
                bindings[ticket] = updated
            }
        } else {
            var binding = Binding(root: root, epoch: epoch, floor: floor)
            // A staged replacement joins the source's exact cursor/epoch. The
            // source remains the sole owner until settlement moves it across.
            if let source = bindings.first(where: {
                $0.value.stage?.replacement == ticket.launch.terminalID && $0.value.root == root
            })?.value {
                // The staged source owns the only cursor and claim. An unproven
                // source floor does not discard this target's own proof.
                if case .unproven = source.floor {} else { binding.floor = source.floor }
                binding.cursor = source.cursor
                binding.seen = source.seen
                binding.start = source.start
                binding.claim = source.claim
                if let claim = source.claim {
                    publications.protect(ticket.launch, start: claim)
                }
            }
            bindings[ticket]?.peerLifetime.revoke()
            bindings[ticket] = binding
        }
        publications.bind(ticket.launch, root: root.session.rawValue)
        if let claim = bindings[ticket]?.claim { publications.protect(ticket.launch, start: claim) }
    }

    func verifyRoot(_ session: HarnessSessionID, directory expected: String?, until deadline: ContinuousClock.Instant) async throws -> VerifiedRoot {
        let revision = rootRevision
        let directory = try await transport.verifiedRootDirectory(session, until: deadline)
        if let expected, URL(fileURLWithPath: expected).resolvingSymlinksInPath().standardizedFileURL.path != directory {
            throw OpenCodeServiceError.invalidRequest
        }
        return VerifiedRoot(root: Root(session: session, directory: directory), revision: revision)
    }

    func isCurrent(_ token: UUID) -> Bool { registered == token }
    func currentRegistration() -> UUID? { registered }

    func unbind(_ ticket: OpenCodeServiceTicket) {
        bindings[ticket]?.peerLifetime.revoke()
        if bindings[ticket]?.stage == nil {
            if let claim = bindings[ticket]?.claim { publications.release(ticket.launch, start: claim) }
            bindings[ticket] = nil
        }
    }
    func boundRoot(_ ticket: OpenCodeServiceTicket) -> Root? { bindings[ticket]?.root }
    /// One atomic snapshot for a batch of tickets on this event stream. Callers
    /// that correlate several roots take them together, with no suspension
    /// between bindings, so an unbind or rebind cannot interleave inside the
    /// listing. Registry lease/generation checks still follow the return.
    func boundRoots(for tickets: [OpenCodeServiceTicket]) -> [OpenCodeServiceTicket: Root] {
        var roots: [OpenCodeServiceTicket: Root] = [:]
        roots.reserveCapacity(tickets.count)
        for ticket in tickets {
            if let root = bindings[ticket]?.root { roots[ticket] = root }
        }
        return roots
    }

    func peerTarget(_ ticket: OpenCodeServiceTicket) -> OpenCodeAgentMessageTarget? {
        guard let binding = bindings[ticket], binding.peerLifetime.whileLive({ true }) == true else { return nil }
        return .init(ticket: ticket, root: binding.root.session, directory: binding.root.directory,
                     lifetime: binding.peerLifetime)
    }
    /// An exact rebind for the same root on the live reader already owns a
    /// captured floor; it must not replay the log again. An unproven floor is
    /// retried so a later successful read can still establish it.
    func isBound(_ ticket: OpenCodeServiceTicket, root: HarnessSessionID, directory: String?, epoch: UUID) -> Bool {
        guard registered == epoch, let binding = bindings[ticket], binding.root.session == root, binding.epoch == epoch,
              publications.validates(ticket.launch, root: root.rawValue) else { return false }
        if let directory, URL(fileURLWithPath: directory).resolvingSymlinksInPath().standardizedFileURL.path != binding.root.directory {
            return false
        }
        if case .unproven = binding.floor { return false }
        return true
    }
    func outcome(_ ticket: OpenCodeServiceTicket) -> AgentTurnResult? { bindings[ticket]?.result?.result ?? bindings[ticket]?.delivered }

    func stage(_ operation: UUID, source: OpenCodeServiceTicket, replacement: TerminalSessionID) -> Bool {
        guard var binding = bindings[source], binding.epoch == registered, binding.stage == nil,
              publications.validates(source.launch, root: binding.root.session.rawValue),
              !bindings.values.contains(where: { $0.root == binding.root && $0.stage != nil }) else { return false }
        binding.stage = Stage(operation: operation, replacement: replacement)
        bindings[source] = binding
        publications.stage(operation, source: source.launch, replacement: replacement, root: binding.root.session.rawValue)
        return true
    }

    func settle(_ operation: UUID, source: OpenCodeServiceTicket, target: OpenCodeServiceTicket?,
                stillOwns: @Sendable (OpenCodeServiceTicket) async -> Bool) async {
        if let binding = bindings[source], let stage = binding.stage, stage.operation == operation {
            settleBound(operation: operation, source: source, target: target, binding: binding, stage: stage)
            return
        }
        guard let retained = detached[operation], retained.source == source else {
            publications.finish(operation, target: nil)
            return
        }
        await settleDetached(operation: operation, retained: retained, target: target, stillOwns: stillOwns)
    }

    private func settleBound(operation: UUID, source: OpenCodeServiceTicket, target: OpenCodeServiceTicket?,
                             binding: Binding, stage: Stage) {
        guard let target else {
            // A positively invalid recipient receives nothing.
            releaseClaim(binding, on: source)
            binding.peerLifetime.revoke()
            bindings[source] = nil
            detached[operation] = nil
            publications.finish(operation, target: nil)
            return
        }
        // A fully paired result survives the epoch; only an unmatched start
        // requires the source binding to still be on the registered reader.
        guard binding.epoch == registered,
              publications.validates(source.launch, root: binding.root.session.rawValue),
              publications.validates(target.launch, root: binding.root.session.rawValue),
              target == source || (target.launch.terminalID == stage.replacement &&
                target.serviceGeneration == source.serviceGeneration &&
                target.hostGeneration == source.hostGeneration &&
                bindings[target]?.root == binding.root) else {
            releaseClaim(binding, on: source)
            binding.peerLifetime.revoke()
            bindings[source] = nil
            publications.finish(operation, target: nil)
            return
        }
        var merged = binding
        merged.epoch = bindings[target]?.epoch ?? registered ?? binding.epoch
        merged.stage = nil
        if let current = bindings[target] {
            merged.cursor = maxOf(binding.cursor, current.cursor)
            merged.seen = mergedSeen(binding.seen, current.seen)
            if merged.start == nil, let start = current.start {
                merged.start = start
                merged.claim = current.claim
            }
        }
        if target != source {
            releaseClaim(binding, on: source)
            binding.peerLifetime.revoke()
            // Settlement transfers turn history, not the source's peer identity.
            if let current = bindings[target] { merged.peerLifetime = current.peerLifetime }
        }
        bindings[source] = nil
        bindings[target] = merged
        if let claim = merged.claim { publications.protect(target.launch, start: claim) }
        flush(target)
        publications.finish(operation, target: target.launch, paired: merged.result?.id)
    }

    private func settleDetached(operation: UUID, retained: DetachedResult, target: OpenCodeServiceTicket?,
                                stillOwns: @Sendable (OpenCodeServiceTicket) async -> Bool) async {
        guard let target,
              publications.validates(target.launch, root: retained.root.session.rawValue),
              target == retained.source || (target.launch.terminalID == retained.replacement &&
                target.serviceGeneration == retained.source.serviceGeneration &&
                target.hostGeneration == retained.source.hostGeneration) else {
            detached[operation] = nil
            publications.finish(operation, target: nil)
            return
        }
        // An ended feed cannot rule out a move; its floor cannot seed a new one.
        guard let proof = try? await verifyRoot(retained.root.session, directory: retained.root.directory,
                                                until: .now + .seconds(2)), await stillOwns(target),
              proof.revision == rootRevision,
              bindings[target].map({ $0.root == proof.root }) ?? true,
              detached.removeValue(forKey: operation) != nil else {
            detached[operation] = nil
            publications.finish(operation, target: nil)
            return
        }
        if var turn = retained.result {
            if let claim = bindings[target]?.claim, claim != turn.id { turn.historyOnly = true }
            _ = publications.deliver(target.launch, turn: turn)
        }
        publications.finish(operation, target: target.launch, paired: retained.result?.id)
    }

    private func releaseClaim(_ binding: Binding, on ticket: OpenCodeServiceTicket) {
        if let claim = binding.claim { publications.release(ticket.launch, start: claim) }
    }

    private func maxOf(_ first: UInt64?, _ second: UInt64?) -> UInt64? {
        switch (first, second) {
        case (.some(let a), .some(let b)): return max(a, b)
        case (.some(let a), .none): return a
        case (.none, .some(let b)): return b
        case (.none, .none): return nil
        }
    }

    private func mergedSeen(_ first: [String], _ second: [String]) -> [String] {
        var result: [String] = []
        for id in first + second where !result.contains(id) { result.append(id) }
        if result.count > 32 { result.removeFirst(result.count - 32) }
        return result
    }

    private func flush(_ ticket: OpenCodeServiceTicket) {
        guard var binding = bindings[ticket], binding.stage == nil,
              // A fully paired result remains publishable after its reader epoch
              // ended; an unpaired binding must belong to the live epoch.
              binding.result != nil || binding.epoch == registered,
              publications.validates(ticket.launch, root: binding.root.session.rawValue),
              var result = binding.result else { return }
        if let claim = binding.claim, claim != result.id { result.historyOnly = true }
        guard publications.deliver(ticket.launch, turn: result) else { return }
        binding.delivered = result.result
        binding.result = nil
        bindings[ticket] = binding
    }

    private func receive(_ item: OpenCodeV2Inbound, epoch: UUID) -> Bool {
        guard !closed, self.epoch == epoch else { return false }
        switch item {
        case .registered:
            guard registered == nil else { return false }
            registered = epoch
            for waiter in waiters.values { waiter.yield(epoch); waiter.finish() }
        case .event(let event):
            if registered == epoch { lastBodyAt = .now; observe(event) }
        case .overflow:
            return false
        case .activity:
            if registered == epoch {
                lastBodyAt = .now
                for ticket in Array(bindings.keys) { flush(ticket) }
            }
        }
        for (id, listener) in listeners {
            switch listener.yield(item) {
            case .dropped, .terminated:
                listeners.removeValue(forKey: id)?.finish(throwing: OpenCodeV2TransportError.invalidResponse)
            default: break
            }
        }
        return true
    }

    private func observe(_ event: OpenCodeV2Event) {
        guard let owner = event.sessionID else { return }
        switch event.data {
        case .selection(.location), .session(.deleted):
            rootRevision &+= 1
            // A moved or deleted root cannot publish evidence captured before
            // that change, even when a paired result is retained elsewhere.
            detached = detached.filter { $0.value.root.session.rawValue != owner }
        default: break
        }
        let matching = bindings.filter { $0.value.root.session.rawValue == owner }
        // A staged source still owns the only cursor, even while its target has
        // already verified the same root. Unrelated overlapping leases are ambiguous.
        let ownerTicket = matching.first(where: { $0.value.stage != nil })?.key ?? (matching.count == 1 ? matching.first?.key : nil)
        for (ticket, var binding) in matching {
            switch event.data {
            case .selection(.location), .session(.deleted):
                releaseClaim(binding, on: ticket)
                binding.peerLifetime.revoke()
                bindings[ticket] = nil
                continue
            case .execution(let execution):
                guard ticket == ownerTicket else { continue }
                guard publications.validates(ticket.launch, root: owner) else {
                    releaseClaim(binding, on: ticket)
                    binding.peerLifetime.revoke()
                    bindings[ticket] = nil
                    continue
                }
                guard event.id.hasPrefix("evt_"), let durable = event.durable,
                      durable.aggregateID == owner, durable.version == 1,
                      event.location.map({ $0.directory == binding.root.directory }) ?? true else {
                    releaseClaim(binding, on: ticket)
                    binding.peerLifetime.revoke()
                    bindings[ticket] = nil
                    continue
                }
                if let cursor = binding.cursor, durable.seq <= cursor { continue }
                binding.cursor = durable.seq
                guard !binding.seen.contains(event.id) else {
                    releaseClaim(binding, on: ticket)
                    binding.start = nil
                    binding.claim = nil
                    bindings[ticket] = binding
                    continue
                }
                binding.seen.append(event.id)
                if binding.seen.count > 32 { binding.seen.removeFirst() }
                if execution.outcome == .started {
                    // A validated captured watermark excludes every durable row
                    // that was already committed when the root was adopted.
                    let admitted: Bool = switch binding.floor {
                    case .open: true
                    case .after(let minimum): durable.seq > minimum
                    case .unproven: false
                    }
                    guard admitted else {
                        binding.start = nil
                        binding.claim = nil
                        bindings[ticket] = binding
                        continue
                    }
                    binding.start = (event.id, event.created)
                    let claim = "v2:execution:\(event.id)"
                    binding.claim = claim
                    publications.protect(ticket.launch, start: claim)
                    if let stage = binding.stage, let target = matching.first(where: { $0.key.launch.terminalID == stage.replacement })?.key {
                        publications.protect(target.launch, start: claim)
                    }
                } else {
                    defer { binding.start = nil }
                    if let start = binding.start, start.id != event.id {
                        let result: AgentStatus? = switch execution.outcome {
                        case .succeeded: .completed
                        case .failed: .failed
                        case .interrupted where execution.reason == .user: .cancelled
                        default: nil
                        }
                        if let result {
                            // Ordered durable sequence plus a distinct typed start
                            // and end are the only validity proof. Backwards wall
                            // time can only degrade the displayed duration.
                            let elapsed = event.created.timeIntervalSince(start.date)
                            binding.result = .init(id: "v2:execution:\(start.id)", result: AgentTurnResult(status: result, session: binding.root.session,
                                outcome: "v2:event:\(event.id)", finishedAt: event.created,
                                duration: .seconds(max(0, elapsed))))
                        }
                    }
                }
                bindings[ticket] = binding
                flush(ticket)
            default: break
            }
        }
    }

    private func end(_ token: UUID, retainDetached: Bool) {
        guard epoch == token else { return }
        reader = nil
        epoch = nil
        registered = nil
        lastBodyAt = nil
        for (ticket, binding) in bindings {
            binding.peerLifetime.revoke()
            // Any gap invalidates an unmatched start claim; an already-paired
            // result is complete evidence and may still settle exactly.
            releaseClaim(binding, on: ticket)
            if let stage = binding.stage, retainDetached, detached[stage.operation] == nil {
                var result = binding.result
                if let claim = binding.claim, claim != result?.id { result?.historyOnly = true }
                detached[stage.operation] = DetachedResult(source: ticket, root: binding.root,
                    replacement: stage.replacement, result: result)
            } else if let stage = binding.stage, !retainDetached {
                publications.finish(stage.operation, target: nil)
            }
        }
        bindings.removeAll()
        if !retainDetached { detached.removeAll() }
        for waiter in waiters.values { waiter.finish() }
        for listener in listeners.values { listener.finish(throwing: OpenCodeV2TransportError.invalidResponse) }
        listeners.removeAll()
    }

    func close() {
        closed = true
        reader?.cancel()
        if let epoch { end(epoch, retainDetached: false) }
        for operation in detached.keys { publications.finish(operation, target: nil) }
        detached.removeAll()
    }
}
