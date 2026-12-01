import Foundation
import MuxHavenCore
@testable import MuxHavenHost
import Testing

/// Transport-boundary fake. It records calls and lets a test gate a captured HTTP
/// response so a provider event can arrive between server sampling and delivery.
private final class ConversationFakeTransport: OpenCodeV2Transport, @unchecked Sendable {
    final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private let releasesOnCancellation: Bool
        private var continuations: [CheckedContinuation<Void, Never>] = []
        private var open = false

        /// `releasesOnCancellation: false` models a transport read that keeps
        /// awaiting its captured response after the Host cancels the task.
        init(releasesOnCancellation: Bool = true) {
            self.releasesOnCancellation = releasesOnCancellation
        }

        func wait() async {
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    lock.lock()
                    if open {
                        lock.unlock()
                        continuation.resume()
                    } else {
                        continuations.append(continuation)
                        lock.unlock()
                    }
                }
            } onCancel: {
                if releasesOnCancellation { openGate() }
            }
        }

        func openGate() {
            lock.lock()
            open = true
            let pending = continuations
            continuations = []
            lock.unlock()
            pending.forEach { $0.resume() }
        }
    }

    struct InboxSample: Sendable {
        let session: HarnessSessionID
        let readIndex: Int
        let promptIDs: [String]
        let held: Bool
    }

    struct State {
        var calls: [String] = []
        var infoVersion = "2.2.5"
        var errors: [String: any Error] = [:]
        var familyByRoot: [String: [OpenCodeBridgeSnapshot.Session]] = [:]
        var permissionsBySession: [String: [OpenCodePendingPermission]] = [:]
        var formsBySession: [String: [OpenCodePendingForm]] = [:]
        var active: Set<String> = []
        var contexts: [String: OpenCodeV2SessionContext] = [:]
        var recentPages: [OpenCodeV2MessagePage] = []
        var lastRecentPage: OpenCodeV2MessagePage?
        var olderPages: [String: OpenCodeV2MessagePage] = [:]
        var messageResponses: [String: OpenCodeV2Message] = [:]
        var toolDetails: [String: OpenCodeToolDetail] = [:]
        var findResults: [String] = []
        var inboxResults: [OpenCodeQueuedPrompt] = []
        var inboxBySession: [String: [OpenCodeQueuedPrompt]] = [:]
        var inboxReads = 0
        var inboxSamples: [InboxSample] = []
        var releasedInboxReads: Set<Int> = []
        /// Bind a held response to both its session and sampled prompt, so a child
        /// or a later request with different data cannot consume its gate.
        var inboxGatesBySession: [String: [String: Gate]] = [:]
        var agentOptions: [String: [OpenCodeAgentOption]] = [:]
        var modelOptions: [String: [OpenCodeModelOption]] = [:]
        var commandOptions: [String: [OpenCodeCommandOption]] = [:]
        var globalFormOptions: [String: [OpenCodePendingForm]] = [:]
        var createResult = HarnessSessionID("ses_created")
        var performResults: [String: HarnessSessionID?] = [:]
        var performedActions: [OpenCodeConversationAction] = []
        var sentFiles: [[OpenCodePromptFile]] = []
        var environmentBatches: [[String: String]] = []

        var infoGate: Gate?
        var familyGate: Gate?
        var activeGate: Gate?
        var createGate: Gate?
        var performGates: [String: Gate] = [:]
        var permissionsGates: [String: Gate] = [:]
        var formsGates: [String: Gate] = [:]
        var contextGates: [String: Gate] = [:]
        var contextReads = 0
        var contextReadGates: [Int: Gate] = [:]
        var nextRecentGate: Gate?
        var recentGates: [Int: Gate] = [:]
        var nextMessageGate: Gate?
        var messageGates: [String: Gate] = [:]
        var messageReadGates: [Int: Gate] = [:]

        var eventStreamCount = 0
        var eventStreamTerminations = 0
        var eventContinuations: [Int: AsyncThrowingStream<OpenCodeV2Inbound, any Error>.Continuation] = [:]
        var heldEventStreamFrom = Int.max
        var inFlightReads = 0
        var maxInFlightReads = 0
        var messageReads = 0
        var recentReads = 0
        var olderReads = 0
    }

    private let lock = NSLock()
    private var state = State()

    func mutate<T>(_ body: (inout State) -> T) -> T {
        lock.withLock { body(&state) }
    }

    func read<T>(_ body: (State) throws -> T) rethrows -> T {
        try lock.withLock { try body(state) }
    }

    private func record(_ call: String) {
        lock.withLock { state.calls.append(call) }
    }

    private func takeGate(_ keyPath: WritableKeyPath<State, Gate?>) -> Gate? {
        lock.lock()
        defer { lock.unlock() }
        let gate = state[keyPath: keyPath]
        state[keyPath: keyPath] = nil
        return gate
    }

    private func takeGate(_ keyPath: WritableKeyPath<State, [String: Gate]>, key: String) -> Gate? {
        lock.lock()
        defer { lock.unlock() }
        return state[keyPath: keyPath].removeValue(forKey: key)
    }

    private func takeGate(_ keyPath: WritableKeyPath<State, [Int: Gate]>, key: Int) -> Gate? {
        lock.lock()
        defer { lock.unlock() }
        return state[keyPath: keyPath].removeValue(forKey: key)
    }

    private func takeRecentPage() -> OpenCodeV2MessagePage {
        lock.lock()
        defer { lock.unlock() }
        state.recentReads += 1
        if !state.recentPages.isEmpty {
            let page = state.recentPages.removeFirst()
            state.lastRecentPage = page
            return page
        }
        return state.lastRecentPage ?? Self.emptyPage
    }

    private func beginRead() {
        lock.lock()
        state.inFlightReads += 1
        state.maxInFlightReads = max(state.maxInFlightReads, state.inFlightReads)
        lock.unlock()
    }

    private func endRead() {
        lock.lock()
        state.inFlightReads = max(0, state.inFlightReads - 1)
        lock.unlock()
    }

    // MARK: OpenCodeV2Transport

    func events() -> AsyncThrowingStream<OpenCodeV2Inbound, any Error> {
        lock.lock()
        state.eventStreamCount += 1
        let index = state.eventStreamCount
        state.calls.append("events#\(index)")
        let (stream, continuation) = AsyncThrowingStream<OpenCodeV2Inbound, any Error>.makeStream()
        state.eventContinuations[index] = continuation
        continuation.onTermination = { [weak self] _ in
            self?.mutate { $0.eventStreamTerminations += 1 }
        }
        lock.unlock()
        // The real transport delivers an authenticated-stream activity receipt once the
        // HTTP handshake is accepted; the fixture models that baseline explicitly.
        if !lock.withLock({ state.eventStreamCount >= state.heldEventStreamFrom }) {
            continuation.yield(.activity)
        }
        return stream
    }

    func info() async throws -> String {
        record("info")
        if let gate = takeGate(\.infoGate) { await gate.wait() }
        return try read { state in
            if let error = state.errors["info"] { throw error }
            return state.infoVersion
        }
    }

    func findFiles(query: String, location: OpenCodeLocationContext) async throws -> [String] {
        record("findFiles:\(location.directory):\(query)")
        return try read { state in
            if let error = state.errors["findFiles"] { throw error }
            return state.findResults
        }
    }

    func location(_ session: HarnessSessionID) async throws -> OpenCodeLocationContext {
        try await sessionContext(session).location
    }

    func sessionContext(_ session: HarnessSessionID) async throws -> OpenCodeV2SessionContext {
        record("context:\(session.rawValue)")
        let readIndex = lock.withLock { () -> Int in
            state.contextReads += 1
            return state.contextReads
        }
        let captured = try read { state -> Result<OpenCodeV2SessionContext, any Error> in
            if let error = state.errors["context:\(session.rawValue)"] { return .failure(error) }
            if let context = state.contexts[session.rawValue] { return .success(context) }
            return .success(OpenCodeV2SessionContext(
                location: OpenCodeLocationContext(
                    owner: .session(session),
                    directory: "/fixture/\(session.rawValue)"
                ),
                revertMessageID: nil
            ))
        }
        if let gate = takeGate(\.contextReadGates, key: readIndex)
            ?? takeGate(\.contextGates, key: session.rawValue) {
            await gate.wait()
        }
        return try captured.get()
    }

    func message(_ session: HarnessSessionID, messageID: String) async throws -> OpenCodeV2Message {
        record("message:\(messageID)")
        beginRead()
        defer { endRead() }
        let messageIndex = lock.withLock { () -> Int in
            state.messageReads += 1
            return state.messageReads
        }
        let captured = try read { state -> Result<OpenCodeV2Message, any Error> in
            if let error = state.errors["message:\(messageID)"] { return .failure(error) }
            guard let message = state.messageResponses[messageID] else {
                return .failure(OpenCodeV2TransportError.httpStatus(404))
            }
            return .success(message)
        }
        if let gate = takeGate(\.messageGates, key: messageID)
            ?? takeGate(\.messageReadGates, key: messageIndex)
            ?? takeGate(\.nextMessageGate) {
            await gate.wait()
        }
        return try captured.get()
    }

    func messages(
        _ session: HarnessSessionID,
        cursor: String?,
        limit: Int
    ) async throws -> OpenCodeV2MessagePage {
        if let cursor {
            record("messages:cursor:\(cursor)")
            beginRead()
            defer { endRead() }
            lock.withLock { state.olderReads += 1 }
            if let gate = takeGate(\.nextRecentGate) { await gate.wait() }
            return try read { state in
                if let error = state.errors["messages:\(cursor)"] { throw error }
                return state.olderPages[cursor] ?? Self.emptyPage
            }
        }
        record("messages:recent")
        beginRead()
        defer { endRead() }
        let page = takeRecentPage()
        let readIndex = lock.withLock { state.recentReads }
        if let gate = takeGate(\.recentGates, key: readIndex) ?? takeGate(\.nextRecentGate) {
            await gate.wait()
        }
        return try read { state in
            if let error = state.errors["messages:recent"] { throw error }
            return page
        }
    }

    func sessionFamily(_ session: HarnessSessionID) async throws -> [OpenCodeBridgeSnapshot.Session] {
        record("family:\(session.rawValue)")
        if let gate = takeGate(\.familyGate) { await gate.wait() }
        return try read { state in
            if let error = state.errors["family:\(session.rawValue)"] { throw error }
            return state.familyByRoot[session.rawValue]
                ?? [OpenCodeBridgeSnapshot.Session(id: session.rawValue)]
        }
    }

    func active() async throws -> Set<String> {
        record("active")
        if let gate = takeGate(\.activeGate) { await gate.wait() }
        return try read { state in
            if let error = state.errors["active"] { throw error }
            return state.active
        }
    }

    func permissions(session: HarnessSessionID) async throws -> [OpenCodePendingPermission] {
        record("permissions:\(session.rawValue)")
        let captured = try read { state -> Result<[OpenCodePendingPermission], any Error> in
            if let error = state.errors["permissions:\(session.rawValue)"] {
                return .failure(error)
            }
            return .success(state.permissionsBySession[session.rawValue] ?? [])
        }
        if let gate = takeGate(\.permissionsGates, key: session.rawValue) { await gate.wait() }
        return try captured.get()
    }

    func forms(session: HarnessSessionID) async throws -> [OpenCodePendingForm] {
        record("forms:\(session.rawValue)")
        let captured = try read { state -> Result<[OpenCodePendingForm], any Error> in
            if let error = state.errors["forms:\(session.rawValue)"] {
                return .failure(error)
            }
            return .success(state.formsBySession[session.rawValue] ?? [])
        }
        if let gate = takeGate(\.formsGates, key: session.rawValue) { await gate.wait() }
        return try captured.get()
    }

    func globalForms(location: OpenCodeLocationContext) async throws -> [OpenCodePendingForm] {
        record("globalForms:\(location.directory)")
        return try read { state in
            if let error = state.errors["globalForms"] { throw error }
            return state.globalFormOptions[location.directory] ?? []
        }
    }

    func inbox(_ session: HarnessSessionID) async throws -> [OpenCodeQueuedPrompt] {
        let (captured, gate, readIndex) = lock.withLock {
            state.calls.append("inbox:\(session.rawValue)")
            state.inboxReads += 1
            let readIndex = state.inboxReads
            let captured: Result<[OpenCodeQueuedPrompt], any Error>
            let gate: Gate?
            let promptIDs: [String]
            if let error = state.errors["inbox:\(session.rawValue)"] {
                captured = .failure(error)
                gate = nil
                promptIDs = []
            } else {
                let prompts = state.inboxBySession[session.rawValue] ?? state.inboxResults
                captured = .success(prompts)
                promptIDs = prompts.map(\.id)
                if let first = prompts.first {
                    gate = state.inboxGatesBySession[session.rawValue]?.removeValue(forKey: first.id)
                } else {
                    gate = nil
                }
            }
            // Publish the receipt only after the payload and its gate are fixed.
            state.inboxSamples.append(InboxSample(
                session: session, readIndex: readIndex, promptIDs: promptIDs, held: gate != nil
            ))
            return (captured, gate, readIndex)
        }
        if let gate {
            await gate.wait()
            lock.withLock { _ = state.releasedInboxReads.insert(readIndex) }
        }
        return try captured.get()
    }

    func agents(location: OpenCodeLocationContext) async throws -> [OpenCodeAgentOption] {
        record("agents:\(location.directory)")
        return try read { state in
            if let error = state.errors["agents:\(location.directory)"] { throw error }
            return state.agentOptions[location.directory] ?? []
        }
    }

    func models(location: OpenCodeLocationContext) async throws -> [OpenCodeModelOption] {
        record("models:\(location.directory)")
        return try read { state in
            if let error = state.errors["models:\(location.directory)"] { throw error }
            return state.modelOptions[location.directory] ?? []
        }
    }

    func commands(location: OpenCodeLocationContext) async throws -> [OpenCodeCommandOption] {
        record("commands:\(location.directory)")
        return try read { state in
            if let error = state.errors["commands:\(location.directory)"] { throw error }
            return state.commandOptions[location.directory] ?? []
        }
    }

    func create(location: OpenCodeLocationContext) async throws -> HarnessSessionID {
        record("create:\(location.directory)")
        if let error = try read({ $0.errors["create"] }) { throw error }
        let captured = read { $0.createResult }
        if let gate = takeGate(\.createGate) { await gate.wait() }
        return captured
    }

    func setEnvironment(_ session: HarnessSessionID, _ variables: [String: String]) async throws {
        record("environment:\(session.rawValue)")
        if let error = try read({ $0.errors["environment"] }) { throw error }
        lock.withLock { state.environmentBatches.append(variables) }
    }

    func perform(
        _ action: OpenCodeConversationAction,
        session: HarnessSessionID,
        submitSend: OpenCodeSendSubmission?
    ) async throws -> HarnessSessionID? {
        let label = Self.label(action)
        let submit: @Sendable () -> Void = {
            self.record("perform:\(label)")
            self.lock.withLock {
                self.state.performedActions.append(action)
                if case .send(_, let files, _) = action { self.state.sentFiles.append(files) }
            }
        }
        if let submitSend { try await submitSend(submit) } else { submit() }
        let captured = try read { state -> Result<HarnessSessionID?, any Error> in
            if let error = state.errors["perform:\(label)"] { return .failure(error) }
            if case .fork = action, let result = state.performResults["fork"] {
                return .success(result)
            }
            return .success(state.performResults[label] ?? nil)
        }
        if let gate = takeGate(\.performGates, key: label) { await gate.wait() }
        return try captured.get()
    }

    func toolDetail(
        _ session: HarnessSessionID,
        messageID: String,
        toolID: String
    ) async throws -> OpenCodeToolDetail {
        record("toolDetail:\(messageID):\(toolID)")
        return try read { state in
            if let error = state.errors["toolDetail"] { throw error }
            return state.toolDetails[toolID] ?? OpenCodeToolDetail(input: "input")
        }
    }

    private static func label(_ action: OpenCodeConversationAction) -> String {
        switch action {
        case .send: "send"
        case .interrupt: "interrupt"
        case .background: "background"
        case .compact: "compact"
        case .replyPermission: "replyPermission"
        case .replyForm: "replyForm"
        case .cancelForm: "cancelForm"
        case .revert: "revert"
        case .clearRevert: "clearRevert"
        case .fork: "fork"
        case .selectAgent: "selectAgent"
        case .selectModel: "selectModel"
        case .runCommand: "runCommand"
        case .cancelQueued: "cancelQueued"
        case .steerQueued: "steerQueued"
        case .showSession: "showSession"
        case .refresh: "refresh"
        }
    }

    static let emptyPage = OpenCodeV2MessagePage(messages: [], next: nil, previous: nil)
}

// MARK: - Recording

private final class ConversationRecorder<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Value] = []

    func append(_ value: Value) {
        lock.withLock { values.append(value) }
    }

    var all: [Value] { lock.withLock { values } }
    var last: Value? { lock.withLock { values.last } }
    var count: Int { lock.withLock { values.count } }
}

private final class ConversationClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date

    init(_ date: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
        self.date = date
    }

    var now: Date { lock.withLock { date } }

    func advance(_ duration: Duration) {
        let seconds = Double(duration.components.seconds)
            + Double(duration.components.attoseconds) / 1e18
        lock.withLock { date = date.addingTimeInterval(seconds) }
    }
}

/// Monotonic clock for the status heartbeat. It is intentionally separate from the
/// presentation clock, so a test can age upstream freshness without moving the
/// 50 ms presentation tick.
private final class ConversationMonotonicClock: @unchecked Sendable {
    private let lock = NSLock()
    private let origin: ContinuousClock.Instant?
    private var offset: Duration = .zero

    init(origin: ContinuousClock.Instant? = nil) {
        self.origin = origin
    }

    var now: ContinuousClock.Instant { lock.withLock { (origin ?? ContinuousClock.now) + offset } }

    func advance(_ duration: Duration) { lock.withLock { offset += duration } }
}

/// One-shot-per-waiter heartbeat gate. Each `tick()` releases exactly one heartbeat
/// sleep; cancellation wakes every parked waiter so stop/deinit cannot leak a task.
private final class ConversationHeartbeatGate: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var cancelled = false

    func sleep(_ duration: Duration) async throws {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lock.lock()
                if cancelled {
                    lock.unlock(); continuation.resume()
                } else if pending > 0 {
                    pending -= 1; lock.unlock(); continuation.resume()
                } else {
                    waiters.append(continuation); lock.unlock()
                }
            }
        } onCancel: {
            cancel()
        }
        try Task.checkCancellation()
    }

    func tick() {
        lock.lock()
        if let waiter = waiters.first {
            waiters.removeFirst()
            lock.unlock()
            waiter.resume()
        } else {
            pending += 1
            lock.unlock()
        }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let parked = waiters
        waiters = []
        lock.unlock()
        parked.forEach { $0.resume() }
    }
}

private final class ConversationProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var updates: [OpenCodeConversationUpdate] = []
    private var task: Task<Void, Never>?
    private var finished = false

    init(_ attachment: OpenCodeConversationAttachment) {
        task = Task { [weak self] in
            guard let self else { return }
            for await update in attachment.updates {
                self.lock.withLock { self.updates.append(update) }
            }
            self.lock.withLock { self.finished = true }
        }
    }

    deinit { task?.cancel() }

    func waitForFinish(timeout: Duration = .seconds(3)) async -> Bool {
        let deadline = Date().addingTimeInterval(Self.seconds(timeout))
        while Date() < deadline {
            if lock.withLock({ finished }) { return true }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return lock.withLock { finished }
    }

    var first: OpenCodeConversationUpdate? { lock.withLock { updates.first } }
    var all: [OpenCodeConversationUpdate] { lock.withLock { updates } }
    var updateCount: Int { lock.withLock { updates.count } }

    func waitForUpdateCount(
        above count: Int,
        timeout: Duration = .seconds(15)
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(Self.seconds(timeout))
        while Date() < deadline {
            if updateCount > count { return true }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return false
    }

    func firstUpdate(timeout: Duration = .seconds(15)) async -> OpenCodeConversationUpdate? {
        let deadline = Date().addingTimeInterval(Self.seconds(timeout))
        while Date() < deadline {
            if let first = lock.withLock({ updates.first }) { return first }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return nil
    }

    var latestState: OpenCodeConversationState? {
        lock.withLock {
            updates.reversed().compactMap { update in
                if case .snapshot(_, let state) = update { return state }
                return nil
            }.first
        }
    }

    func state(
        timeout: Duration = .seconds(15),
        where predicate: @escaping @Sendable (OpenCodeConversationState) -> Bool
    ) async -> OpenCodeConversationState? {
        let deadline = Date().addingTimeInterval(Self.seconds(timeout))
        while Date() < deadline {
            if let state = lock.withLock({ updates.reversed().compactMap { update -> OpenCodeConversationState? in
                if case .snapshot(_, let state) = update { return state }
                return nil
            }.first }), predicate(state) {
                return state
            }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return nil
    }

    private static func seconds(_ duration: Duration) -> TimeInterval {
        Double(duration.components.seconds)
            + Double(duration.components.attoseconds) / 1e18
    }
}

// MARK: - Fixtures

private let root = HarnessSessionID("ses_root")
private let child = HarnessSessionID("ses_child")
private let other = HarnessSessionID("ses_other")

private func date(_ milliseconds: Double) -> Date {
    Date(timeIntervalSince1970: milliseconds / 1_000)
}

private func user(_ id: String, _ text: String, created: Double = 1) -> OpenCodeV2Message {
    OpenCodeV2Message(
        id: id,
        fact: .init(id: id, kind: .user, created: date(created)),
        parts: [.init(kind: .user(text: text, canRevert: true), created: date(created))]
    )
}

private func assistant(
    _ id: String,
    _ texts: [String] = [],
    created: Double = 2,
    completed: Double? = nil,
    tools: [OpenCodeToolSummary] = []
) -> OpenCodeV2Message {
    var parts = texts.map {
        OpenCodeV2MessagePart(kind: .text($0), created: date(created))
    }
    parts += tools.map {
        OpenCodeV2MessagePart(kind: .tool($0), created: date(created))
    }
    return OpenCodeV2Message(
        id: id,
        fact: .init(
            id: id,
            kind: .assistant,
            created: date(created),
            assistantCompleted: completed.map(date)
        ),
        parts: parts
    )
}

private func idle(_ id: String, created: Double = 10) -> OpenCodeV2Message {
    OpenCodeV2Message(
        id: id,
        fact: .init(id: id, kind: .idle, created: date(created)),
        parts: []
    )
}

private func page(_ messages: [OpenCodeV2Message], next: String? = nil) -> OpenCodeV2MessagePage {
    .init(messages: messages, next: next, previous: nil)
}

private func event(
    _ id: String,
    _ data: OpenCodeV2EventData
) -> OpenCodeV2Event {
    .init(id: id, created: date(1), type: "test", data: data, location: nil, durable: nil)
}

private func textDeltaEvent(
    _ id: String,
    messageID: String = "msg_a",
    delta: String = "x",
    sessionID: String = root.rawValue
) -> OpenCodeV2Event {
    event(id, .stream(.init(
        kind: .textDelta,
        sessionID: sessionID,
        assistantMessageID: messageID,
        ordinal: 0,
        delta: delta,
        text: nil
    )))
}

private func textEndedEvent(
    _ id: String,
    messageID: String = "msg_a",
    text: String = "x",
    sessionID: String = root.rawValue
) -> OpenCodeV2Event {
    event(id, .stream(.init(
        kind: .textEnded,
        sessionID: sessionID,
        assistantMessageID: messageID,
        ordinal: 0,
        delta: nil,
        text: text
    )))
}

private func toolEvent(
    _ id: String,
    messageID: String = "msg_a",
    toolID: String = "tool_a",
    sessionID: String = root.rawValue
) -> OpenCodeV2Event {
    event(id, .tool(.init(
        kind: .called,
        sessionID: sessionID,
        assistantMessageID: messageID,
        toolID: toolID,
        name: "shell",
        delta: nil,
        text: nil,
        input: "{}",
        content: [],
        error: nil,
        executed: nil,
        childSessionID: nil
    )))
}

private func retryEvent(
    _ id: String,
    messageID: String = "msg_a",
    attempt: Int = 1,
    sessionID: String = root.rawValue
) -> OpenCodeV2Event {
    event(id, .retry(.init(
        sessionID: sessionID,
        assistantMessageID: messageID,
        attempt: attempt,
        error: "retry"
    )))
}

private func executionEvent(
    _ id: String,
    _ outcome: OpenCodeV2ExecutionOutcome,
    sessionID: String = root.rawValue,
    reason: OpenCodeV2InterruptReason? = nil,
    seq: UInt64? = nil
) -> OpenCodeV2Event {
    OpenCodeV2Event(
        id: id,
        created: date(1),
        type: "test",
        data: .execution(.init(
            sessionID: sessionID,
            outcome: outcome,
            error: nil,
            reason: reason
        )),
        location: nil,
        durable: .init(
            aggregateID: sessionID,
            seq: seq ?? (outcome == .started ? 1 : 2),
            version: 1
        )
    )
}

private func permissionEvent(
    _ id: String,
    requestID: String = "per_1",
    sessionID: String = root.rawValue
) -> OpenCodeV2Event {
    event(id, .permissionAsked(.init(
        id: requestID,
        sessionID: sessionID,
        action: "bash",
        resources: ["ls"],
        save: ["always"],
        message: "allow?",
        toolID: nil
    )))
}

private func readPermission(
    id: String = "per_read",
    sessionID: HarnessSessionID = root,
    body: String = "README.md"
) -> OpenCodePendingPermission {
    .init(id: id, sessionID: sessionID, title: "read", body: body, allowAlways: false)
}

private func permissionReplyEvent(
    _ id: String,
    requestID: String = "per_1",
    sessionID: String = root.rawValue
) -> OpenCodeV2Event {
    event(id, .permissionReplied(.init(
        sessionID: sessionID,
        requestID: requestID,
        decision: .once
    )))
}

private func supportedForm(
    id: String = "frm_1",
    owner: OpenCodeFormOwner = .session(root)
) -> OpenCodePendingForm {
    .init(
        id: id,
        owner: owner,
        title: "Form",
        presentation: .supported([
            .init(key: "name", type: .string, required: true)
        ])
    )
}

private func unsupportedForm(
    id: String = "frm_unsupported",
    owner: OpenCodeFormOwner = .session(root)
) -> OpenCodePendingForm {
    .init(
        id: id,
        owner: owner,
        title: "Form",
        presentation: .unsupported(reason: "external field")
    )
}

private func formCreatedEvent(_ form: OpenCodePendingForm) -> OpenCodeV2Event {
    event("evt_form_\(form.id)", .formCreated(.init(form: form)))
}

private func formReplyEvent(_ form: OpenCodePendingForm) -> OpenCodeV2Event {
    event("evt_form_reply_\(form.id)", .formReplied(.init(owner: form.owner, formID: form.id)))
}

private func sessionCreatedEvent(
    _ id: String,
    parentID: String? = nil,
    seq: UInt64? = nil
) -> OpenCodeV2Event {
    OpenCodeV2Event(
        id: "evt_created_\(id)",
        created: date(1),
        type: "test",
        data: .session(.created(sessionID: id, parentID: parentID, title: nil)),
        location: nil,
        durable: seq.map { .init(aggregateID: id, seq: $0, version: 1) }
    )
}

private func sessionDeletedEvent(_ id: String) -> OpenCodeV2Event {
    event("evt_deleted_\(id)", .session(.deleted(sessionID: id)))
}

private func revertStagedEvent(
    _ id: String,
    messageID: String,
    sessionID: String = root.rawValue
) -> OpenCodeV2Event {
    event(id, .revert(.staged(sessionID: sessionID, messageID: messageID)))
}

/// Deterministic replacement for the production 50 ms presentation tick. A
/// lifecycle test parks the flush loop until cancellation or an explicit open,
/// so it can observe ownership without a hot no-delay loop.
private final class ConversationParkedSleep: @unchecked Sendable {
    private let lock = NSLock()
    private let gate = ConversationFakeTransport.Gate()
    private var flushWaits = 0

    func sleep(_ duration: Duration) async throws {
        guard duration == .milliseconds(50) else {
            try await Task.sleep(for: duration)
            return
        }
        lock.withLock { flushWaits += 1 }
        await gate.wait()
        try Task.checkCancellation()
    }

    var flushWaitCount: Int { lock.withLock { flushWaits } }

    func releaseAll() {
        gate.openGate()
    }
}

private final class WeakClientBox: @unchecked Sendable {
    weak var client: OpenCodeConversationClient?

    init(_ client: OpenCodeConversationClient) {
        self.client = client
    }
}

private struct ClientFixture {
    let terminalID: TerminalSessionID
    let surfaceID: UUID
    let ticket: OpenCodeServiceTicket
    let transport: ConversationFakeTransport
    let client: OpenCodeConversationClient
    let clock: ConversationClock
    let reports: ConversationRecorder<OpenCodeBridgeSnapshot>
    let losses: ConversationRecorder<Void>
    let tabUpdates: ConversationRecorder<([HarnessSessionID], HarnessSessionID?)>
    let sleeps: ConversationRecorder<Duration>
    let heartbeatSleeps: ConversationRecorder<Duration>
    let heartbeat: ConversationHeartbeatGate
    let monotonic: ConversationMonotonicClock

    init(
        variables: [String: String]? = nil,
        directory: String = "/launch",
        sleepOverride: (@Sendable (Duration) async throws -> Void)? = nil,
        heartbeat: ConversationHeartbeatGate? = nil,
        monotonic: ConversationMonotonicClock? = nil
    ) {
        let transport = ConversationFakeTransport()
        self.transport = transport
        let terminalID = TerminalSessionID(), surfaceID = UUID()
        self.terminalID = terminalID
        self.surfaceID = surfaceID
        let ticket = OpenCodeServiceTicket(hostGeneration: UUID(), serviceGeneration: UUID(),
            leaseID: UUID(), launch: .init(terminalID: terminalID, bridgeID: surfaceID))
        self.ticket = ticket
        let clock = ConversationClock()
        self.clock = clock
        let reports = ConversationRecorder<OpenCodeBridgeSnapshot>()
        let losses = ConversationRecorder<Void>()
        let tabUpdates = ConversationRecorder<([HarnessSessionID], HarnessSessionID?)>()
        let sleeps = ConversationRecorder<Duration>()
        let heartbeatSleeps = ConversationRecorder<Duration>()
        let heartbeat = heartbeat ?? ConversationHeartbeatGate()
        let monotonic = monotonic ?? ConversationMonotonicClock()
        self.reports = reports
        self.losses = losses
        self.tabUpdates = tabUpdates
        self.sleeps = sleeps
        self.heartbeatSleeps = heartbeatSleeps
        self.heartbeat = heartbeat
        self.monotonic = monotonic
        self.client = OpenCodeConversationClient(
            terminalID: terminalID,
            surfaceID: surfaceID,
            version: "2.2.5",
            directory: directory,
            variables: variables,
            transport: transport,
            serviceTicket: ticket,
            onReport: { reports.append($0) },
            onLost: { losses.append(()) },
            onTabs: { tabs, selected, _ in tabUpdates.append((tabs, selected)) },
            sleep: { duration in
                sleeps.append(duration)
                if let sleepOverride {
                    try await sleepOverride(duration)
                    return
                }
                if duration == .milliseconds(50) {
                    // Advance only after a cancellable tick, never on an idle yield loop.
                    try await Task.sleep(for: duration)
                    clock.advance(duration)
                } else {
                    await Task.yield()
                }
                try Task.checkCancellation()
            },
            now: { clock.now },
            heartbeatSleep: { duration in
                heartbeatSleeps.append(duration)
                try await heartbeat.sleep(duration)
            },
            monotonicNow: { monotonic.now }
        )
    }

    func attachAndStart(
        tabs: [HarnessSessionID] = [root],
        selected: HarnessSessionID? = root
    ) async throws -> ConversationProbe {
        let (probe, _) = try await attachProbeAndStart(tabs: tabs, selected: selected)
        return probe
    }

    func attachProbeAndStart(
        tabs: [HarnessSessionID] = [root],
        selected: HarnessSessionID? = root
    ) async throws -> (ConversationProbe, OpenCodeConversationAttachment) {
        let attachment = await client.attach()
        let probe = ConversationProbe(attachment)
        try await client.start(tabs: tabs, selected: selected)
        return (probe, attachment)
    }

    func waitForRecentReads(_ count: Int, timeout: TimeInterval = 15) async -> Bool {
        await waitUntil(timeout: timeout) {
            transport.read { $0.recentReads >= count }
        }
    }

    func waitForMessageReads(_ count: Int, timeout: TimeInterval = 15) async -> Bool {
        await waitUntil(timeout: timeout) {
            transport.read { $0.messageReads >= count }
        }
    }

    func waitUntil(
        timeout: TimeInterval = 15,
        _ condition: @escaping @Sendable () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return false
    }

    func waitForCall(_ call: String, timeout: TimeInterval = 15) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if transport.read({ $0.calls.contains(call) }) { return true }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return false
    }

    func waitForEventStream(_ count: Int = 1, timeout: TimeInterval = 15) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if transport.read({ $0.eventStreamCount >= count }) { return true }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return false
    }

    func emit(_ event: OpenCodeV2Event, stream: Int? = nil) {
        let index = stream ?? transport.read { $0.eventStreamCount }
        let continuation = transport.read { $0.eventContinuations[index] }
        continuation?.yield(.event(event))
    }

    func overflow(stream: Int? = nil) {
        let index = stream ?? transport.read { $0.eventStreamCount }
        let continuation = transport.read { $0.eventContinuations[index] }
        continuation?.yield(.overflow)
    }

    func emitActivity(stream: Int? = nil) {
        let index = stream ?? transport.read { $0.eventStreamCount }
        let continuation = transport.read { $0.eventContinuations[index] }
        continuation?.yield(.activity)
    }

    func endEventStream(error: (any Error)? = nil, stream: Int? = nil) {
        let index = stream ?? transport.read { $0.eventStreamCount }
        let continuation = transport.read { $0.eventContinuations[index] }
        continuation?.finish(throwing: error)
    }

    func lastReport() -> OpenCodeBridgeSnapshot? {
        reports.last
    }

    func stopIdentity(purpose: HostConversationStopPurpose = .replacementRelease) -> HostConversationStopIdentity {
        .init(recordID: SessionRecordID(), allocationID: UUID(), operationID: UUID(),
              terminal: .init(host: .init(hostID: UUID(), generation: ticket.hostGeneration),
                              terminalID: terminalID), ticket: ticket, purpose: purpose)
    }
}

private func fixtureWait(
    timeout: TimeInterval,
    _ condition: @escaping @Sendable () async -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(2))
    }
    return false
}

@Suite("OpenCode conversation client") struct OpenCodeConversationClientTests {
    @Test func privateAttachmentSnapshotsDoNotConsumeBroadcastSequence() async throws {
        let fixture = ClientFixture()
        let first = await fixture.client.attach()
        let second = await fixture.client.attach()
        let a = ConversationProbe(first), b = ConversationProbe(second)
        func sequence(_ update: OpenCodeConversationUpdate?) -> UInt64? {
            guard case .snapshot(let sequence, _) = update else { return nil }
            return sequence
        }
        #expect(sequence(await a.firstUpdate()) == 0)
        #expect(sequence(await b.firstUpdate()) == 0)
        do {
            try await fixture.client.start(tabs: [root], selected: root)
            #expect(await a.state { $0.sessionID == root } != nil)
            #expect(await b.state { $0.sessionID == root } != nil)
            // Reattaching one viewer must not create a hole for the other.
            await fixture.client.detach(second.id)
            let replacement = await fixture.client.attach()
            let c = ConversationProbe(replacement)
            let baseline = sequence(await c.firstUpdate())
            #expect(await fixture.waitUntil {
                a.all.contains { update in
                    guard case .snapshot(let sequence, _) = update else { return false }
                    return sequence == baseline
                }
            })
            for _ in 0..<2 {
                try await fixture.client.perform(.new)
                #expect(await a.state { $0.sessionID == nil } != nil)
                #expect(await c.state { $0.sessionID == nil } != nil)
                try await fixture.client.perform(.select(root))
                #expect(await a.state { $0.sessionID == root } != nil)
                #expect(await c.state { $0.sessionID == root } != nil)
            }
            for probe in [a, b, c] {
                let values = probe.all.compactMap { sequence($0) }
                #expect(values.count >= 2)
                for (previous, next) in zip(values, values.dropFirst()) {
                    #expect(next == previous + 1)
                }
            }
            #expect(a.all.compactMap { sequence($0) }.contains(1))
            #expect(b.all.compactMap { sequence($0) }.contains(1))
            await fixture.client.detach(first.id)
            await fixture.client.detach(replacement.id)
        } catch {
            await fixture.client.stop()
            throw error
        }
        await fixture.client.stop()
        #expect(await a.waitForFinish())
        #expect(await b.waitForFinish())
    }

    @Test func publishedTabCapabilitiesFollowHomeClosedTabsAndAuthorization() async throws {
        let fixture = ClientFixture()
        let (_, attachment) = try await fixture.attachProbeAndStart()
        do {
            let initial = try #require(fixture.lastReport())
            let initialTabs = try #require(initial.nativeTabs)
            #expect(initialTabs.canCreate && !initialTabs.canReopen)
            var validation = OpenCodeTabState(bridgeID: fixture.surfaceID)
            validation.setControlAvailable(true)
            try validation.apply(initial, at: Date())
            #expect(validation.nativeTabs?.controlsAvailable == true)
            let authorization = OpenCodeTabMutationAuthorization(attachmentID: attachment.id,
                bridgeID: fixture.surfaceID, layoutGeneration: initialTabs.layoutGeneration)
            try await fixture.client.perform(.new, authorization: authorization)
            let home = try #require(fixture.lastReport())
            #expect(home.nativeTabs?.route == .home && home.nativeTabs?.canCreate == true)
            try validation.apply(home, at: Date())
            try await fixture.client.perform(.close(root))
            let closed = try #require(fixture.lastReport())
            let closedTabs = try #require(closed.nativeTabs)
            #expect(closedTabs.canCreate && closedTabs.canReopen)
            #expect(closedTabs.layoutGeneration > initialTabs.layoutGeneration)
            try validation.apply(closed, at: Date())
            do {
                try await fixture.client.perform(.reopen, authorization: authorization)
                Issue.record("A pre-close layout must not authorize reopen")
            } catch {
                #expect(error as? OpenCodeTabError == .staleTarget)
            }
            try await fixture.client.perform(.reopen, authorization: .init(attachmentID: attachment.id,
                bridgeID: fixture.surfaceID, layoutGeneration: closedTabs.layoutGeneration))
            let reopened = try #require(fixture.lastReport())
            #expect(reopened.nativeTabs?.canCreate == true && reopened.nativeTabs?.canReopen == false)
            #expect(reopened.nativeTabs?.route == .session(root))
            try validation.apply(reopened, at: Date())
        } catch {
            await fixture.client.stop()
            throw error
        }
        await fixture.client.stop()
    }

    @Test func sourceContextStampRejectsSelectionRoundTripAndFencesPublication() async throws {
        let fixture = ClientFixture()
        _ = try await fixture.attachAndStart()
        let reviewed = await fixture.client.sourceContext()
        try await fixture.client.perform(.new)
        try await fixture.client.perform(.select(root))
        let identity = HostSourceEndAdmission.Identity(operationID: UUID(), recordID: SessionRecordID(),
            terminalID: fixture.terminalID, hostID: UUID(), generation: fixture.ticket.hostGeneration,
            contextRevision: 1)
        await #expect(throws: SourceEndAdmissionFailure.self) {
            _ = try await fixture.client.beginContextPublication(identity, expectedStamp: reviewed.stamp)
        }
        let current = await fixture.client.sourceContext()
        let commitment = try await fixture.client.beginContextPublication(identity, expectedStamp: current.stamp)
        await #expect(throws: SourceEndAdmissionFailure.self) {
            try await fixture.client.perform(.new)
        }
        try commitment.assertAdmitted()
        #expect(await fixture.client.tabs().selected == root)
        await fixture.client.finishContextPublication(identity)
        try await fixture.client.perform(.new)
        #expect(await fixture.client.tabs().selected == nil)
        await fixture.client.stop()
    }

    @Test func suspendedContextMutationCannotAcquirePublicationFence() async throws {
        let fixture = ClientFixture()
        _ = try await fixture.attachAndStart()
        let gate = ConversationFakeTransport.Gate(releasesOnCancellation: false)
        fixture.transport.mutate { $0.createGate = gate }
        try await fixture.client.perform(.new)
        let send = Task { try await fixture.client.perform(.send(text: "fixture", files: [], requestID: UUID()), requestSequence: 1) }
        #expect(await fixture.waitForCall("create:/launch"))
        let context = await fixture.client.sourceContext()
        let identity = HostSourceEndAdmission.Identity(operationID: UUID(), recordID: SessionRecordID(),
            terminalID: fixture.terminalID, hostID: UUID(), generation: fixture.ticket.hostGeneration,
            contextRevision: 1)
        await #expect(throws: SourceEndAdmissionFailure.self) {
            _ = try await fixture.client.beginContextPublication(identity, expectedStamp: context.stamp)
        }
        gate.openGate()
        try await send.value
        await fixture.client.stop()
    }

    @Test func foreignGenerationAndStaleFinisherCannotReleaseContextFence() async throws {
        let fixture = ClientFixture()
        _ = try await fixture.attachAndStart()
        let context = await fixture.client.sourceContext()
        let identity = HostSourceEndAdmission.Identity(operationID: UUID(), recordID: SessionRecordID(),
            terminalID: fixture.terminalID, hostID: UUID(), generation: fixture.ticket.hostGeneration,
            contextRevision: 1)
        let foreign = HostSourceEndAdmission.Identity(operationID: UUID(), recordID: identity.recordID,
            terminalID: identity.terminalID, hostID: identity.hostID, generation: UUID(), contextRevision: 1)
        await #expect(throws: SourceEndAdmissionFailure.self) {
            _ = try await fixture.client.beginContextPublication(foreign, expectedStamp: context.stamp)
        }
        _ = try await fixture.client.beginContextPublication(identity, expectedStamp: context.stamp)
        await fixture.client.finishContextPublication(foreign)
        await #expect(throws: SourceEndAdmissionFailure.self) { try await fixture.client.perform(.new) }
        await fixture.client.finishContextPublication(identity)
        try await fixture.client.perform(.new)
        await fixture.client.stop()
    }

    @Test func providerContextMutationWaitsUntilPublicationReleases() async throws {
        let fixture = ClientFixture()
        _ = try await fixture.attachAndStart()
        #expect(await fixture.waitUntil { await fixture.client.isReadyForSwitch(selected: root) })
        let context = await fixture.client.sourceContext()
        let identity = HostSourceEndAdmission.Identity(operationID: UUID(), recordID: SessionRecordID(),
            terminalID: fixture.terminalID, hostID: UUID(), generation: fixture.ticket.hostGeneration,
            contextRevision: 1)
        let commitment = try await fixture.client.beginContextPublication(identity, expectedStamp: context.stamp)
        let reports = fixture.reports.count
        fixture.emit(revertStagedEvent("evt_fenced", messageID: "msg_fenced"))
        fixture.emitActivity()
        // The ordered stream's following activity report proves the mutation
        // reached the owner while the publication was suspended.
        #expect(await fixture.waitUntil { fixture.reports.count > reports })
        #expect(await fixture.client.sourceContext().stamp == context.stamp)
        try commitment.assertAdmitted()
        await fixture.client.finishContextPublication(identity)
        #expect(await fixture.waitUntil { await fixture.client.sourceContext().stamp > context.stamp })
        #expect(throws: SourceEndAdmissionFailure.self) { try commitment.assertAdmitted() }
        await fixture.client.stop()
    }

    @Test func cancelledStopCallerStillJoinsDetachedUncooperativeRead() async throws {
        let fixture = ClientFixture()
        let (probe, attachment) = try await fixture.attachProbeAndStart()
        _ = probe.latestState
        let gate = ConversationFakeTransport.Gate(releasesOnCancellation: false)
        let beforeReads = fixture.transport.read { $0.inboxReads }
        fixture.transport.mutate {
            $0.inboxResults = [.init(id: "msg_held", text: "fixture")]
            $0.inboxGatesBySession[root.rawValue] = ["msg_held": gate]
        }
        fixture.emit(event("evt_inbox_held", .inbox(.enqueued(sessionID: root.rawValue, inboxID: "msg_held", itemType: "user"))))
        #expect(await fixture.waitUntil { fixture.transport.read { $0.inboxReads > beforeReads } })
        await fixture.client.detach(attachment.id)
        let receipts = ConversationRecorder<HostConversationStopReceipt>()
        let identity = fixture.stopIdentity()
        let stop = Task { receipts.append(try await fixture.client.stop(acknowledging: identity)) }
        #expect(await fixture.waitUntil { await fixture.client.actionAdmissionClosed })
        stop.cancel()
        #expect(receipts.count == 0)
        gate.openGate()
        try await stop.value
        #expect(receipts.count == 1)
    }

    @Test func positiveStopJoinsUncooperativeCreateAndPreventsLateSendAndCallbacks() async throws {
        let fixture = ClientFixture()
        _ = try await fixture.attachAndStart(tabs: [], selected: nil)
        let gate = ConversationFakeTransport.Gate(releasesOnCancellation: false)
        fixture.transport.mutate { $0.createGate = gate }
        let send = Task { try await fixture.client.perform(.send(text: "fixture", files: [], requestID: UUID()), requestSequence: 1) }
        #expect(await fixture.waitForCall("create:/launch"))
        let identity = fixture.stopIdentity()
        let receipts = ConversationRecorder<HostConversationStopReceipt>()
        let stop = Task {
            let receipt = try await fixture.client.stop(acknowledging: identity)
            receipts.append(receipt)
            return receipt
        }
        #expect(await fixture.waitUntil { await fixture.client.actionAdmissionClosed })
        #expect(receipts.count == 0)
        let callbackCount = fixture.tabUpdates.count
        gate.openGate()
        await #expect(throws: OpenCodeConversationClientError.stopped) { try await send.value }
        let receipt = try await stop.value
        try receipt.validate(expected: identity)
        #expect(fixture.tabUpdates.count == callbackCount)
        #expect(!fixture.transport.read { $0.calls.contains("perform:send") })
        #expect(try await fixture.client.stop(acknowledging: identity) == receipt)
        let changedPurpose = HostConversationStopIdentity(recordID: identity.recordID,
            allocationID: identity.allocationID, operationID: identity.operationID,
            terminal: identity.terminal, ticket: identity.ticket, purpose: .userEnd)
        await #expect(throws: HostLifecycleIssue.wrongOwner) {
            _ = try await fixture.client.stop(acknowledging: changedPurpose)
        }
    }

    @Test func ordinaryStopOrForeignTicketCannotBecomePositiveEvidence() async throws {
        let fixture = ClientFixture()
        _ = try await fixture.attachAndStart()
        let identity = fixture.stopIdentity()
        let foreign = HostConversationStopIdentity(recordID: identity.recordID,
            allocationID: identity.allocationID, operationID: identity.operationID,
            terminal: identity.terminal,
            ticket: .init(hostGeneration: fixture.ticket.hostGeneration, serviceGeneration: UUID(),
                          leaseID: UUID(), launch: fixture.ticket.launch), purpose: identity.purpose)
        await #expect(throws: HostLifecycleIssue.wrongOwner) {
            _ = try await fixture.client.stop(acknowledging: foreign)
        }
        #expect(!(await fixture.client.actionAdmissionClosed))
        let admission = HostSourceEndAdmission()
        let foreignPermit = HostSourceEndAdmission.Identity(operationID: UUID(), recordID: identity.recordID,
            terminalID: identity.terminal.terminalID, hostID: identity.terminal.host.hostID,
            generation: identity.terminal.host.generation, contextRevision: 1)
        try admission.arm(foreignPermit, expectedStamp: 0)
        let commitment = HostSourceEndCommitment(identity: foreignPermit, admission: admission)
        await #expect(throws: HostLifecycleIssue.wrongOwner) {
            _ = try await fixture.client.stop(acknowledging: identity, commitment: commitment)
        }
        await fixture.client.stop()
        await #expect(throws: HostLifecycleIssue.sourceEndUnconfirmed) {
            _ = try await fixture.client.stop(acknowledging: identity)
        }
    }

    @Test func ordinaryStopRevokesSuspendedContextPublication() async throws {
        let fixture = ClientFixture()
        _ = try await fixture.attachAndStart()
        let context = await fixture.client.sourceContext()
        let identity = HostSourceEndAdmission.Identity(operationID: UUID(), recordID: SessionRecordID(),
            terminalID: fixture.terminalID, hostID: UUID(), generation: fixture.ticket.hostGeneration,
            contextRevision: 1)
        let commitment = try await fixture.client.beginContextPublication(identity, expectedStamp: context.stamp)
        await fixture.client.stop()
        #expect(throws: SourceEndAdmissionFailure.self) { try commitment.assertAdmitted() }
        await #expect(throws: HostLifecycleIssue.sourceEndUnconfirmed) {
            _ = try await fixture.client.stop(acknowledging: fixture.stopIdentity())
        }
    }

    @Test func firstAttachUpdateIsSnapshot() async throws {
        let fixture = ClientFixture()
        let probe = ConversationProbe(await fixture.client.attach())
        guard case .snapshot? = await probe.firstUpdate() else {
            Issue.record("first update was not a snapshot")
            return
        }
    }

    @Test func snapshotCarriesOptions() async throws {
        let fixture = ClientFixture()
        fixture.transport.mutate {
            $0.agentOptions["/fixture/ses_root"] = [.init(name: "build", colour: 0x336699)]
            $0.modelOptions["/fixture/ses_root"] = [
                .init(providerID: "p", providerName: "p", id: "m", name: "Model", variants: ["high"])
            ]
            $0.commandOptions["/fixture/ses_root"] = [.init(name: "review", description: "Review")]
        }
        let probe = try await fixture.attachAndStart()
        let state = await probe.state { !$0.options.agents.isEmpty }
        #expect(state?.options.agents.first?.name == "build")
        #expect(state?.options.models.first?.variants == ["high"])
        #expect(state?.options.commands.first?.name == "review")
    }

    @Test func duplicateRequestSequenceSendsOnce() async throws {
        let fixture = ClientFixture()
        _ = try await fixture.attachAndStart()
        let attachment = try #require(await firstAttachmentID(fixture))
        let action = OpenCodeConversationAction.send(
            text: "hello", files: [], requestID: UUID()
        )
        try await fixture.client.perform(action, requestSequence: 7, attachmentID: attachment)
        try await fixture.client.perform(action, requestSequence: 7, attachmentID: attachment)
        let sends = fixture.transport.read { state in
            state.calls.filter { $0 == "perform:send" }.count
        }
        #expect(sends == 1)
    }

    @Test func sequenceDeduplicationIsPerAttachment() async throws {
        let fixture = ClientFixture()
        _ = try await fixture.attachAndStart()
        let first = await fixture.client.attach()
        let second = await fixture.client.attach()
        let action = OpenCodeConversationAction.send(
            text: "hello", files: [], requestID: UUID()
        )
        try await fixture.client.perform(action, requestSequence: 9, attachmentID: first.id)
        try await fixture.client.perform(action, requestSequence: 9, attachmentID: second.id)
        let sends = fixture.transport.read { state in
            state.calls.filter { $0 == "perform:send" }.count
        }
        #expect(sends == 2)
    }

    @Test func queuedInboxRefreshesComposerQueueAndClearsOnCancel() async throws {
        let fixture = ClientFixture()
        fixture.transport.mutate {
            $0.inboxResults = [OpenCodeQueuedPrompt(id: "msg_q", text: "next")]
        }
        let probe = try await fixture.attachAndStart()
        fixture.emit(OpenCodeV2Event(
            id: "evt_inbox_enqueued", created: Date(timeIntervalSince1970: 1),
            type: "session.inbox.enqueued",
            data: .inbox(.enqueued(sessionID: root.rawValue, inboxID: "msg_q", itemType: "user")),
            location: nil, durable: nil
        ))
        let queued = await probe.state { $0.bottom.queued.map(\.id) == ["msg_q"] }
        #expect(queued != nil)
        fixture.transport.mutate { $0.inboxResults = [] }
        fixture.emit(OpenCodeV2Event(
            id: "evt_inbox_cancelled", created: Date(timeIntervalSince1970: 2),
            type: "session.inbox.cancelled",
            data: .inbox(.cancelled(sessionID: root.rawValue, inboxID: "msg_q")),
            location: nil, durable: nil
        ))
        let cleared = await probe.state { $0.bottom.queued.isEmpty }
        #expect(cleared != nil)
        let reads = fixture.transport.read { state in
            state.calls.filter { $0 == "inbox:\(root.rawValue)" }.count
        }
        #expect(reads >= 2)
    }

    /// R3: a switch/reattach prepares the projection without any new provider event.
    /// The provider inbox must be read for the prepared session so already queued
    /// prompts appear in the restored composer.
    @Test func preparedProjectionHydratesAlreadyQueuedPromptsWithoutNewInboxEvent() async throws {
        let fixture = ClientFixture()
        fixture.transport.mutate {
            $0.inboxBySession[root.rawValue] = [OpenCodeQueuedPrompt(id: "msg_queued", text: "parked")]
        }
        let (probe, attachment) = try await fixture.attachProbeAndStart()
        // Preparing the initial projection is already a hydration boundary: no
        // provider inbox event is emitted anywhere in this test.
        let hydrated = await probe.state(timeout: .seconds(2)) {
            $0.bottom.queued.map(\.id) == ["msg_queued"]
        }
        #expect(hydrated != nil)
        await fixture.client.detach(attachment.id)
        let second = ConversationProbe(await fixture.client.attach())
        let restored = await second.state(timeout: .seconds(2)) { $0.bottom.queued.map(\.id) == ["msg_queued"] }
        #expect(restored != nil)
        #expect(fixture.transport.read { $0.calls.filter { $0.hasPrefix("inbox:") }.count } >= 2)
        await fixture.client.stop()
    }

    /// R4: an inbox response belongs to the selected projection that requested it.
    /// A response captured before A->child->A plus a full detach/reattach must not
    /// overwrite the new projection's queue, and the follow-up read must apply the
    /// queue observed after the reattachment.
    @Test func lateInboxResponseCannotReplaceReattachedProjectionQueue() async throws {
        let fixture = ClientFixture()
        fixture.transport.mutate {
            $0.familyByRoot[root.rawValue] = [
                .init(id: root.rawValue),
                .init(id: child.rawValue, parentID: root.rawValue)
            ]
        }
        let staleGate = ConversationFakeTransport.Gate(releasesOnCancellation: false)
        defer { staleGate.openGate() }
        let (probe, attachment) = try await fixture.attachProbeAndStart()
        let readsAtStart = fixture.transport.read { $0.inboxReads }
        fixture.transport.mutate {
            $0.inboxBySession[root.rawValue] = [OpenCodeQueuedPrompt(id: "msg_stale", text: "stale A")]
            $0.inboxGatesBySession[root.rawValue] = ["msg_stale": staleGate]
        }
        fixture.emit(OpenCodeV2Event(
            id: "evt_inbox_before_round_trip", created: Date(timeIntervalSince1970: 3),
            type: "session.inbox.enqueued",
            data: .inbox(.enqueued(sessionID: root.rawValue, inboxID: "msg_stale", itemType: "user")),
            location: nil, durable: nil
        ))
        #expect(await fixture.waitUntil(timeout: 3) {
            fixture.transport.read { state in
                state.inboxSamples.contains {
                    $0.session == root && $0.readIndex > readsAtStart
                        && $0.promptIDs == ["msg_stale"] && $0.held
                }
            }
        })
        let staleRead = fixture.transport.read { state in
            state.inboxSamples.first {
                $0.session == root && $0.readIndex > readsAtStart
                    && $0.promptIDs == ["msg_stale"] && $0.held
            }
        }
        #expect(staleRead != nil)
        // A->child->A plus last detach/reattach advance every selection and
        // projection fence while the stale request is parked.
        try await fixture.client.perform(.showSession(child), requestSequence: 1)
        try await fixture.client.perform(.showSession(nil), requestSequence: 2)
        await fixture.client.detach(attachment.id)
        let readsBeforeReattach = fixture.transport.mutate {
            $0.inboxBySession[root.rawValue] = [OpenCodeQueuedPrompt(id: "msg_fresh", text: "fresh A")]
            return $0.inboxReads
        }
        let second = ConversationProbe(await fixture.client.attach())
        #expect(await fixture.waitUntil(timeout: 3) {
            fixture.transport.read { state in
                state.inboxSamples.contains {
                    $0.session == root && $0.readIndex > readsBeforeReattach
                        && $0.promptIDs == ["msg_fresh"] && !$0.held
                }
            }
        })
        let fresh = await second.state(timeout: .seconds(2)) { $0.bottom.queued.map(\.id) == ["msg_fresh"] }
        #expect(fresh != nil)
        #expect(fixture.transport.read { state in
            staleRead.map { !state.releasedInboxReads.contains($0.readIndex) } ?? false
        })
        staleGate.openGate()
        #expect(await fixture.waitUntil(timeout: 3) {
            guard let staleRead else { return false }
            return fixture.transport.read { $0.releasedInboxReads.contains(staleRead.readIndex) }
        })
        // Observe owner and presentation progress after delivery, not a sleep.
        fixture.emit(permissionEvent("evt_permission_after_stale_inbox_release"))
        let afterRelease = await second.state(timeout: .seconds(2)) {
            $0.bottom.permission?.id == "per_1" && $0.bottom.queued.map(\.id) == ["msg_fresh"]
        }
        #expect(afterRelease != nil)
        await fixture.client.stop()
        #expect(await second.waitForFinish())
        #expect(second.latestState?.bottom.queued.map(\.id) == ["msg_fresh"])
        #expect(second.all.allSatisfy { update in
            guard case .snapshot(_, let state) = update else { return true }
            return state.bottom.queued.map(\.id) != ["msg_stale"]
        })
        #expect(probe.updateCount > 0)
    }

    /// R5: the provider inbox GET is presentation only. Holding it must not stall
    /// the single SSE reader, so a later permission and root result still arrive.
    @Test func heldInboxReadDoesNotBlockSsePermissionAndResultIngestion() async throws {
        let fixture = ClientFixture()
        let held = ConversationFakeTransport.Gate(releasesOnCancellation: false)
        let probe = try await fixture.attachAndStart()
        fixture.transport.mutate {
            $0.inboxBySession[root.rawValue] = [OpenCodeQueuedPrompt(id: "msg_q", text: "held")]
            $0.inboxGatesBySession[root.rawValue] = ["msg_q": held]
        }
        fixture.emit(OpenCodeV2Event(
            id: "evt_inbox_held", created: Date(timeIntervalSince1970: 4),
            type: "session.inbox.enqueued",
            data: .inbox(.enqueued(sessionID: root.rawValue, inboxID: "msg_q", itemType: "user")),
            location: nil, durable: nil
        ))
        #expect(await fixture.waitUntil(timeout: 3) {
            fixture.transport.read { $0.inboxReads } >= 1
        })
        fixture.emit(permissionEvent("evt_permission_after_held_inbox"))
        fixture.emit(executionEvent("evt_result_after_held_inbox", .started))
        fixture.emit(executionEvent("evt_result_after_held_inbox_end", .succeeded))
        let permission = await probe.state(timeout: .seconds(2)) { $0.bottom.permission?.id == "per_1" }
        #expect(permission != nil)
        #expect(await fixture.waitUntil(timeout: 2) {
            fixture.lastReport()?.outcome?.status == .completed
        })
        held.openGate()
        await fixture.client.stop()
    }

    @Test func newTabCreatesSessionOnFirstSendOnly() async throws {
        let fixture = ClientFixture()
        _ = try await fixture.attachAndStart(tabs: [], selected: nil)
        try await fixture.client.perform(.new)
        #expect(await fixture.client.tabs().list.isEmpty)
        #expect(await fixture.client.tabs().selected == nil)
        try await fixture.client.perform(.send(text: "one", files: [], requestID: UUID()), requestSequence: 1)
        try await fixture.client.perform(.send(text: "two", files: [], requestID: UUID()), requestSequence: 2)
        let creates = fixture.transport.read { state in
            state.calls.filter { $0.hasPrefix("create:") }.count
        }
        #expect(creates == 1)
        #expect(await fixture.client.tabs().selected == HarnessSessionID("ses_created"))
    }

    @Test func environmentIsSetOncePerSession() async throws {
        let fixture = ClientFixture(variables: ["HOME": "/home/test", "PATH": "/bin"])
        _ = try await fixture.attachAndStart(tabs: [], selected: nil)
        try await fixture.client.perform(.send(text: "one", files: [], requestID: UUID()), requestSequence: 1)
        try await fixture.client.perform(.send(text: "two", files: [], requestID: UUID()), requestSequence: 2)
        let environments = fixture.transport.read { state in
            state.calls.filter { $0.hasPrefix("environment:") }
        }
        #expect(environments == ["environment:ses_created"])
        #expect(fixture.transport.read { $0.environmentBatches.count } == 1)
    }

    @Test func nilVariablesSendsNoEnvironment() async throws {
        let fixture = ClientFixture(variables: nil)
        _ = try await fixture.attachAndStart(tabs: [], selected: nil)
        try await fixture.client.perform(.send(text: "one", files: [], requestID: UUID()), requestSequence: 1)
        #expect(fixture.transport.read { state in
            state.calls.contains { $0.hasPrefix("environment:") }
        } == false)
    }

    @Test func legacyMentionRejectedBeforeHomeCreateOrAnyMutation() async throws {
        let fixture = ClientFixture(variables: ["HOME": "/synthetic/home"])
        _ = try await fixture.attachAndStart(tabs: [], selected: nil)
        let attachment = try #require(await firstAttachmentID(fixture))

        // The 2.2.5 provider mention is structured, not this legacy string. Both a
        // populated and a present-but-empty value are unsafe before any mutation.
        for (offset, mention) in ["legacy mention", ""].enumerated() {
            let action = OpenCodeConversationAction.send(
                text: "blocked",
                files: [OpenCodePromptFile(
                    uri: "file:///synthetic/notes.txt",
                    name: "notes.txt",
                    description: "Synthetic notes",
                    mention: mention
                )],
                requestID: UUID()
            )
            await #expect(throws: OpenCodeConversationClientError.unsupportedLegacyMention) {
                try await fixture.client.perform(
                    action,
                    requestSequence: UInt64(offset + 1),
                    attachmentID: attachment
                )
            }
        }

        let calls = fixture.transport.read { $0.calls }
        #expect(!calls.contains { $0.hasPrefix("create:") })
        #expect(!calls.contains { $0.hasPrefix("environment:") })
        #expect(!calls.contains { $0.hasPrefix("perform:") })

        // Reusing a rejected sequence proves the guard ran before the ledger mutated.
        let allowed = OpenCodePromptFile(
            uri: "file:///synthetic/notes.txt",
            name: "notes.txt",
            description: "Synthetic notes",
            mention: nil
        )
        try await fixture.client.perform(
            .send(text: "allowed", files: [allowed], requestID: UUID()),
            requestSequence: 1,
            attachmentID: attachment
        )
        #expect(fixture.transport.read { state in
            state.calls.filter { $0.hasPrefix("create:") }.count
        } == 1)
        #expect(fixture.transport.read { $0.calls.filter { $0 == "perform:send" }.count } == 1)
        #expect(fixture.transport.read { $0.sentFiles } == [[allowed]])
    }

    @Test func nilMentionSendPreservesAttachmentFields() async throws {
        let fixture = ClientFixture()
        _ = try await fixture.attachAndStart()
        let attachment = try #require(await firstAttachmentID(fixture))
        let file = OpenCodePromptFile(
            uri: "file:///work/source%20file.swift",
            name: "source file.swift",
            description: "literal + 100% & 界",
            mention: nil
        )
        try await fixture.client.perform(
            .send(text: "explain", files: [file], requestID: UUID()),
            requestSequence: 1,
            attachmentID: attachment
        )
        #expect(fixture.transport.read { $0.sentFiles } == [[file]])
    }

    @Test func failedSendKeepsNoPhantomEntry() async throws {
        let fixture = ClientFixture()
        fixture.transport.mutate { $0.errors["perform:send"] = OpenCodeV2TransportError.httpStatus(500) }
        let probe = try await fixture.attachAndStart()
        _ = await probe.state { $0.messages.isEmpty }
        await #expect(throws: OpenCodeV2TransportError.httpStatus(500)) {
            try await fixture.client.perform(
                .send(text: "never admitted", files: [], requestID: UUID()),
                requestSequence: 1
            )
        }
        let state = probe.latestState
        #expect(state?.messages.isEmpty == true)
        #expect(state?.entries.isEmpty == true)
    }

    @Test func tabOperationsSelectNewCloseMoveReopen() async throws {
        let a = HarnessSessionID("ses_a")
        let b = HarnessSessionID("ses_b")
        let c = HarnessSessionID("ses_c")
        let fixture = ClientFixture()
        _ = try await fixture.attachAndStart(tabs: [a, b, c], selected: a)
        try await fixture.client.perform(.new)
        #expect(await fixture.client.tabs().selected == nil)
        try await fixture.client.perform(.select(b))
        #expect(await fixture.client.tabs().selected == b)
        try await fixture.client.perform(.move(sessionID: b, before: a))
        #expect(await fixture.client.tabs().list == [b, a, c])
        try await fixture.client.perform(.close(b))
        #expect(await fixture.client.tabs().list == [a, c])
        try await fixture.client.perform(.reopen)
        #expect(await fixture.client.tabs().list == [a, c, b])
        #expect(await fixture.client.tabs().selected == b)
        #expect(fixture.tabUpdates.count >= 5)
    }

    @Test func stopNeverCallsInterrupt() async throws {
        let fixture = ClientFixture()
        _ = try await fixture.attachAndStart()
        await fixture.client.stop()
        #expect(fixture.transport.read { state in
            !state.calls.contains("perform:interrupt")
        })
    }

    @Test func startRejectsLossThatOccursDuringSuspendedOptionLoad() async throws {
        let fixture = ClientFixture()
        let gate = ConversationFakeTransport.Gate()
        fixture.transport.mutate { $0.contextGates[root.rawValue] = gate }
        let start = Task { try await fixture.client.start(tabs: [root], selected: root) }
        #expect(await fixture.waitForCall("context:\(root.rawValue)"))
        let marker = fixture.reports.count
        fixture.transport.mutate { $0.errors["info"] = OpenCodeV2TransportError.httpStatus(500) }
        fixture.endEventStream()
        #expect(await fixture.waitUntil { fixture.losses.count == 1 })
        gate.openGate()
        await #expect(throws: OpenCodeConversationClientError.lost) {
            _ = try await start.value
        }
        #expect(fixture.reports.all.dropFirst(marker).allSatisfy { !$0.complete })
    }

    @Test func startRejectsStopThatOccursDuringSuspendedOptionLoad() async throws {
        let fixture = ClientFixture()
        let gate = ConversationFakeTransport.Gate()
        fixture.transport.mutate { $0.contextGates[root.rawValue] = gate }
        let start = Task { try await fixture.client.start(tabs: [root], selected: root) }
        #expect(await fixture.waitForCall("context:\(root.rawValue)"))
        let stop = Task { await fixture.client.stop() }
        #expect(await fixture.waitUntil { await fixture.client.actionAdmissionClosed })
        gate.openGate()
        await stop.value
        await #expect(throws: OpenCodeConversationClientError.stopped) {
            _ = try await start.value
        }
    }

    @Test func droppedUnstoppedClientReleasesOwnerAndFinishesAttachmentStreams() async throws {
        let parked = ConversationParkedSleep()
        let box: WeakClientBox
        let probe: ConversationProbe
        let droppedTransport: ConversationFakeTransport
        do {
            let fixture = ClientFixture(sleepOverride: { try await parked.sleep($0) })
            let attachment = await fixture.client.attach()
            probe = ConversationProbe(attachment)
            try await fixture.client.start(tabs: [root], selected: root)
            box = WeakClientBox(fixture.client)
            droppedTransport = fixture.transport
            #expect(await fixture.waitUntil {
                parked.flushWaitCount > 0
            })
        }
        #expect(await fixtureWait(timeout: 5) { box.client == nil })
        #expect(await probe.waitForFinish())
        #expect(await fixtureWait(timeout: 5) {
            droppedTransport.read { $0.eventStreamTerminations >= 1 }
        })
        parked.releaseAll()
    }

    @Test func stopCancelsFlushAndEventLoopsAndFinishesStreams() async throws {
        let parked = ConversationParkedSleep()
        let fixture = ClientFixture(sleepOverride: { try await parked.sleep($0) })
        let (probe, attachment) = try await fixture.attachProbeAndStart()
        #expect(await fixture.waitUntil { parked.flushWaitCount > 0 })
        await fixture.client.stop()
        #expect(await probe.waitForFinish())
        #expect(await fixture.waitUntil {
            fixture.transport.read { $0.eventStreamTerminations >= 1 }
        })
        let parkedWaits = parked.flushWaitCount
        parked.releaseAll()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(parked.flushWaitCount == parkedWaits)
        await fixture.client.detach(attachment.id)
    }

    @Test func lastDetachStopsFlushButKeepsStatusSubscription() async throws {
        let parked = ConversationParkedSleep()
        let fixture = ClientFixture(sleepOverride: { try await parked.sleep($0) })
        let (probe, attachment) = try await fixture.attachProbeAndStart()
        #expect(await fixture.waitUntil { parked.flushWaitCount > 0 })
        await fixture.client.detach(attachment.id)
        #expect(await probe.waitForFinish())
        let parkedWaits = parked.flushWaitCount
        parked.releaseAll()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(parked.flushWaitCount == parkedWaits)
        #expect(fixture.transport.read { $0.eventStreamTerminations } == 0)
    }

    // MARK: - Status freshness (quiet surfaces)

    @Test func upstreamActivityKeepsStatusFreshAcrossTheLocalWindow() async throws {
        let fixture = ClientFixture()
        _ = try await fixture.attachAndStart()
        #expect(await fixture.waitUntil { fixture.reports.count > 0 })
        fixture.monotonic.advance(.seconds(50))
        let before = fixture.reports.count
        fixture.emitActivity()
        #expect(await fixture.waitUntil { fixture.reports.count > before })
        #expect(fixture.lastReport()?.complete == true)
    }

    @Test func localHeartbeatTicksAloneCannotExtendUpstreamFreshness() async throws {
        let fixture = ClientFixture()
        _ = try await fixture.attachAndStart()
        #expect(await fixture.waitUntil { fixture.reports.count > 0 })
        #expect(fixture.heartbeatSleeps.all.first == .seconds(5))
        fixture.monotonic.advance(.seconds(46))
        fixture.heartbeat.tick()
        #expect(await fixture.waitUntil {
            fixture.reports.all.contains { $0.complete == false && $0.outcome == nil }
        })
        #expect(await fixture.waitForEventStream(2))
    }

    @Test func switchReadinessRequiresACurrentAuthenticatedReceipt() async throws {
        let fixture = ClientFixture()
        fixture.transport.mutate { $0.heldEventStreamFrom = 1 }
        _ = try await fixture.attachAndStart()
        #expect(!(await fixture.client.isReadyForSwitch(selected: root)))
        #expect(!(await fixture.client.waitUntilReadyForSwitch(selected: root, timeout: .milliseconds(120))))
        fixture.emitActivity()
        #expect(await fixture.waitUntil { await fixture.client.isReadyForSwitch(selected: root) })
        #expect(await fixture.client.waitUntilReadyForSwitch(selected: root, timeout: .seconds(1)))
        await fixture.client.stop()
    }

    @Test func lateOldSubscriptionReceiptCannotSatisfySwitchReadiness() async throws {
        let fixture = ClientFixture()
        _ = try await fixture.attachAndStart()
        #expect(await fixture.waitUntil { await fixture.client.isReadyForSwitch(selected: root) })
        fixture.transport.mutate { $0.heldEventStreamFrom = 2 }
        fixture.endEventStream()
        #expect(await fixture.waitForEventStream(2))
        fixture.emitActivity(stream: 1)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(!(await fixture.client.isReadyForSwitch(selected: root)))
        fixture.emitActivity(stream: 2)
        #expect(await fixture.waitUntil { await fixture.client.isReadyForSwitch(selected: root) })
        await fixture.client.stop()
    }

    @Test func selectedContextReadFailureCannotSatisfySwitchReadiness() async throws {
        let fixture = ClientFixture()
        fixture.transport.mutate { $0.errors["context:\(root.rawValue)"] = URLError(.badServerResponse) }
        _ = try await fixture.attachAndStart()
        #expect(!(await fixture.client.isReadyForSwitch(selected: root)))
        #expect(!(await fixture.client.waitUntilReadyForSwitch(selected: root, timeout: .milliseconds(100))))
        await fixture.client.stop()
    }

    @Test func activityCannotClearAnOutstandingTransportGap() async throws {
        let fixture = ClientFixture()
        _ = try await fixture.attachAndStart()
        #expect(await fixture.waitUntil { fixture.reports.count > 0 })
        let gate = ConversationFakeTransport.Gate()
        fixture.transport.mutate { $0.infoGate = gate }
        fixture.endEventStream()
        #expect(await fixture.waitForEventStream(2))
        let marker = fixture.reports.count
        fixture.emitActivity(stream: 2)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(fixture.reports.all.dropFirst(marker).allSatisfy { !$0.complete })
        gate.openGate()
    }

    @Test func reconnectPublishesOnlyIncompleteReportsUntilCurrentGenerationBarrier() async throws {
        let fixture = ClientFixture()
        fixture.transport.mutate {
            $0.familyByRoot[root.rawValue] = [
                .init(id: root.rawValue), .init(id: child.rawValue, parentID: root.rawValue)
            ]
            $0.permissionsBySession[child.rawValue] = [
                .init(id: "per_reconnect", sessionID: child, title: "bash", body: "ls", allowAlways: true)
            ]
            $0.formsBySession[child.rawValue] = [
                supportedForm(id: "frm_reconnect", owner: .session(child))
            ]
            $0.active = [root.rawValue]
        }
        _ = try await fixture.attachAndStart(tabs: [root, child], selected: root)
        #expect(await fixture.waitUntil {
            fixture.lastReport()?.complete == true && fixture.lastReport()?.requests.count == 2
        })

        let permissionCalls = fixture.transport.read {
            $0.calls.filter { $0 == "permissions:\(child.rawValue)" }.count
        }
        let formCalls = fixture.transport.read {
            $0.calls.filter { $0 == "forms:\(child.rawValue)" }.count
        }
        let contextCalls = fixture.transport.read {
            $0.calls.filter { $0 == "context:\(root.rawValue)" }.count
        }
        let recentReads = fixture.transport.read { $0.recentReads }

        let permissionsGate = ConversationFakeTransport.Gate()
        let formsGate = ConversationFakeTransport.Gate()
        let contextGate = ConversationFakeTransport.Gate()
        let windowGate = ConversationFakeTransport.Gate()
        fixture.transport.mutate {
            $0.permissionsGates[child.rawValue] = permissionsGate
            $0.formsGates[child.rawValue] = formsGate
            $0.contextGates[root.rawValue] = contextGate
            $0.nextRecentGate = windowGate
        }
        let marker = fixture.reports.count
        fixture.endEventStream()
        #expect(await fixture.waitForEventStream(2))

        // Hold the replayed permission/form hydration. No report may be complete while
        // the current generation's family barrier is still open.
        #expect(await fixture.waitUntil {
            fixture.transport.read {
                $0.calls.filter { $0 == "permissions:\(child.rawValue)" }.count
            } > permissionCalls
        })
        #expect(await fixture.waitUntil { fixture.reports.count > marker })
        let gapReports = fixture.reports.count
        fixture.emitActivity(stream: 2)
        try? await Task.sleep(for: .milliseconds(50))
        // A healthy in-flight resynchronization is a deferred no-op, not a new sequence.
        #expect(fixture.reports.count == gapReports)
        assertIncompleteReports(fixture, after: marker)

        permissionsGate.openGate()
        #expect(await fixture.waitUntil {
            fixture.transport.read {
                $0.calls.filter { $0 == "forms:\(child.rawValue)" }.count
            } > formCalls
        })
        formsGate.openGate()

        // Hydration has committed, but logout/reconnect context and the window replay
        // still fence the barrier. Every report up to here must stay incomplete.
        #expect(await fixture.waitUntil {
            fixture.transport.read {
                $0.calls.filter { $0 == "context:\(root.rawValue)" }.count
            } > contextCalls
        })
        assertIncompleteReports(fixture, after: marker)
        fixture.emitActivity(stream: 2)
        try? await Task.sleep(for: .milliseconds(50))
        assertIncompleteReports(fixture, after: marker)

        contextGate.openGate()
        #expect(await fixture.waitUntil {
            fixture.transport.read { $0.recentReads } > recentReads
        })
        assertIncompleteReports(fixture, after: marker)
        windowGate.openGate()
        fixture.emitActivity(stream: 2)

        #expect(await fixture.waitUntil { fixture.lastReport()?.complete == true })
        let complete = try #require(fixture.lastReport())
        #expect(complete.nativeTabs?.complete == true)
        #expect(complete.tabAttention?.complete == true)
        #expect(complete.requests.count == 2)

        let all = fixture.reports.all
        #expect(all.map(\.sequence) == all.map(\.sequence).sorted())
        #expect(Set(all.map(\.sequence)).count == all.count)
        await fixture.client.stop()
    }

    private func assertIncompleteReports(_ fixture: ClientFixture, after marker: Int) {
        let pending = fixture.reports.all.dropFirst(marker)
        #expect(!pending.isEmpty)
        for report in pending {
            #expect(report.complete == false)
            #expect(report.nativeTabs?.complete == false)
            #expect(report.tabAttention?.complete == false)
            #expect(Set(report.requests.map(\.id)) == ["per_reconnect", "frm_reconnect"])
            #expect(report.outcome == nil)
        }
    }

    @Test func statusHeartbeatRemainsIndependentOfAttachments() async throws {
        // Pin the heartbeat clock to the fixture's creation instant. Under full-suite
        // load `start` can take several real seconds before the test resumes, and that
        // latency would add to the simulated 40 s below. Crossing the real 45 s
        // upstream-expiry threshold would make the tick publish an incomplete gap
        // report (and reconnect) instead of the attachment-independent heartbeat
        // report this test proves, so the simulated age must not depend on wall time.
        let monotonic = ConversationMonotonicClock(origin: ContinuousClock.now)
        let fixture = ClientFixture(monotonic: monotonic)
        let attachment = await fixture.client.attach()
        try await fixture.client.start(tabs: [root], selected: root)
        #expect(await fixture.waitUntil { fixture.reports.count > 0 })
        await fixture.client.detach(attachment.id)
        fixture.monotonic.advance(.seconds(40))
        let before = fixture.reports.count
        fixture.heartbeat.tick()
        #expect(await fixture.waitUntil { fixture.reports.count > before })
        #expect(fixture.lastReport()?.complete == true)
    }

    @Test func stopCancelsStatusHeartbeat() async throws {
        let fixture = ClientFixture()
        _ = try await fixture.attachAndStart()
        #expect(await fixture.waitUntil { fixture.reports.count > 0 })
        await fixture.client.stop()
        let after = fixture.reports.count
        fixture.monotonic.advance(.seconds(46))
        fixture.heartbeat.tick()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(fixture.reports.count == after)
    }

    @Test func explicitLossReportsIncompleteMonitoringWithoutOutcome() async throws {
        let fixture = ClientFixture()
        _ = try await fixture.attachAndStart()
        #expect(await fixture.waitUntil { fixture.lastReport()?.complete == true })
        fixture.transport.mutate { $0.errors["info"] = OpenCodeV2TransportError.httpStatus(500) }
        fixture.endEventStream()
        #expect(await fixture.waitUntil { fixture.losses.count == 1 })
        #expect(fixture.reports.all.contains { $0.complete == false && $0.outcome == nil })
    }

    @Test func permissionRepliedElsewhereClearsCard() async throws {
        let fixture = ClientFixture()
        let probe = try await fixture.attachAndStart()
        fixture.emit(permissionEvent("evt_permission_asked"))
        _ = await probe.state { $0.bottom.permission?.id == "per_1" }
        fixture.emit(permissionReplyEvent("evt_permission_replied"))
        let state = await probe.state { $0.bottom.permission == nil }
        #expect(state?.bottom.permission == nil)
    }

    @Test func forkOpensResultAsNewTab() async throws {
        let forked = HarnessSessionID("ses_forked")
        let fixture = ClientFixture()
        fixture.transport.mutate {
            $0.performResults["fork"] = forked
            $0.contexts[forked.rawValue] = .init(
                location: .init(owner: .session(forked), directory: "/forked"),
                revertMessageID: nil
            )
        }
        let probe = try await fixture.attachAndStart()
        try await fixture.client.perform(
            .fork(before: nil), requestSequence: 3
        )
        #expect(await fixture.client.tabs().list.contains(forked))
        #expect(await fixture.client.tabs().selected == forked)
        let state = await probe.state { $0.sessionID == forked }
        #expect(state != nil)
    }

    @Test func createdRootResponseRegistersFamilyBeforeEarlyCreationEvent() async throws {
        let created = HarnessSessionID("ses_created")
        let fixture = ClientFixture()
        let gate = ConversationFakeTransport.Gate()
        let hydrationGate = ConversationFakeTransport.Gate()
        fixture.transport.mutate {
            $0.createGate = gate
            $0.permissionsGates[created.rawValue] = hydrationGate
            $0.permissionsBySession[created.rawValue] = [
                .init(id: "per_created", sessionID: created, title: "bash", body: "ls", allowAlways: true)
            ]
            $0.formsBySession[created.rawValue] = [
                supportedForm(id: "frm_created", owner: .session(created))
            ]
            $0.permissionsBySession[child.rawValue] = [
                .init(id: "per_child", sessionID: child, title: "bash", body: "ls", allowAlways: false)
            ]
            $0.formsBySession[child.rawValue] = [supportedForm(id: "frm_child", owner: .session(child))]
        }
        _ = try await fixture.attachAndStart(tabs: [], selected: nil)
        let send = Task {
            try await fixture.client.perform(
                .send(text: "create", files: [], requestID: UUID()), requestSequence: 1
            )
        }
        #expect(await fixture.waitForCall("create:/launch"))
        // The provider publishes root creation before the HTTP response. The
        // response itself must still establish the owned root.
        fixture.emit(sessionCreatedEvent(created.rawValue))
        gate.openGate()
        try await send.value

        // The first prompt can start events while the new root's request
        // hydration is still reading. Replay them through the existing buffer.
        #expect(await fixture.waitForCall("permissions:\(created.rawValue)"))
        fixture.emit(executionEvent("evt_created_start", .started, sessionID: created.rawValue))
        fixture.emit(executionEvent("evt_created_end", .succeeded, sessionID: created.rawValue))
        fixture.emit(permissionEvent(
            "evt_created_permission", requestID: "per_created", sessionID: created.rawValue
        ))
        fixture.emit(formCreatedEvent(supportedForm(id: "frm_created", owner: .session(created))))
        hydrationGate.openGate()

        #expect(await fixture.waitForCall("forms:\(created.rawValue)"))
        #expect(await fixture.waitUntil {
            fixture.lastReport()?.outcome?.status == .completed
        })
        #expect(await fixture.waitUntil {
            fixture.lastReport()?.requests.map(\.id).sorted() == ["frm_created", "per_created"]
        })

        fixture.emit(sessionCreatedEvent(child.rawValue, parentID: created.rawValue, seq: 1))
        #expect(await fixture.waitForCall("permissions:\(child.rawValue)"))
        #expect(await fixture.waitForCall("forms:\(child.rawValue)"))
        #expect(await fixture.waitUntil {
            let requests = fixture.lastReport()?.requests.map(\.id) ?? []
            return requests.contains("per_child") && requests.contains("frm_child")
        })

        let report = try #require(fixture.lastReport())
        #expect(report.selectedSessionID == created.rawValue)
        #expect(report.tabAttention?.requests.allSatisfy { $0.rootSessionID == created.rawValue } == true)
        #expect(await fixture.client.tabs().list == [created])
        await fixture.client.stop()
    }

    @Test func createdRootResponseRegistersFamilyWithoutCreationEvent() async throws {
        let created = HarnessSessionID("ses_created")
        let fixture = ClientFixture()
        fixture.transport.mutate {
            $0.permissionsBySession[created.rawValue] = [
                .init(id: "per_created", sessionID: created, title: "bash", body: "ls", allowAlways: true)
            ]
            $0.formsBySession[created.rawValue] = [
                supportedForm(id: "frm_created", owner: .session(created))
            ]
        }
        _ = try await fixture.attachAndStart(tabs: [], selected: nil)
        try await fixture.client.perform(
            .send(text: "create", files: [], requestID: UUID()), requestSequence: 1
        )
        // No session.created event is ever replayed for this new root.
        #expect(await fixture.waitForCall("permissions:\(created.rawValue)"))
        #expect(await fixture.waitForCall("forms:\(created.rawValue)"))
        fixture.emit(executionEvent("evt_no_event_start", .started, sessionID: created.rawValue))
        fixture.emit(executionEvent("evt_no_event_end", .succeeded, sessionID: created.rawValue))
        #expect(await fixture.waitUntil {
            fixture.lastReport()?.outcome?.status == .completed
        })
        fixture.emit(permissionEvent(
            "evt_no_event_permission", requestID: "per_created", sessionID: created.rawValue
        ))
        fixture.emit(formCreatedEvent(supportedForm(id: "frm_created", owner: .session(created))))
        #expect(await fixture.waitUntil {
            fixture.lastReport()?.requests.map(\.id).sorted() == ["frm_created", "per_created"]
        })

        fixture.emit(sessionCreatedEvent("ses_foreign_after_create"))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(!fixture.transport.read { state in
            state.calls.contains { $0.contains("ses_foreign_after_create") }
        })
        await #expect(throws: OpenCodeConversationClientError.foreignSession) {
            try await fixture.client.perform(
                .showSession(HarnessSessionID("ses_foreign_after_create")), requestSequence: 2
            )
        }
        await fixture.client.stop()
    }

    @Test func forkedRootResponseRegistersFamilyBeforeEarlyCreationEvent() async throws {
        let forked = HarnessSessionID("ses_forked")
        let fixture = ClientFixture()
        let gate = ConversationFakeTransport.Gate()
        fixture.transport.mutate {
            $0.performResults["fork"] = forked
            $0.performGates["fork"] = gate
            $0.contexts[forked.rawValue] = .init(
                location: .init(owner: .session(forked), directory: "/forked"),
                revertMessageID: nil
            )
            $0.permissionsBySession[forked.rawValue] = [
                .init(id: "per_forked", sessionID: forked, title: "bash", body: "ls", allowAlways: true)
            ]
            $0.formsBySession[forked.rawValue] = [
                supportedForm(id: "frm_forked", owner: .session(forked))
            ]
        }
        _ = try await fixture.attachAndStart()
        let fork = Task {
            try await fixture.client.perform(.fork(before: nil), requestSequence: 3)
        }
        #expect(await fixture.waitForCall("perform:fork"))
        fixture.emit(sessionCreatedEvent(forked.rawValue))
        gate.openGate()
        try await fork.value

        #expect(await fixture.waitForCall("permissions:\(forked.rawValue)"))
        #expect(await fixture.waitForCall("forms:\(forked.rawValue)"))
        fixture.emit(executionEvent("evt_forked_start", .started, sessionID: forked.rawValue))
        fixture.emit(executionEvent("evt_forked_end", .succeeded, sessionID: forked.rawValue))
        #expect(await fixture.waitUntil {
            fixture.lastReport()?.outcome?.status == .completed
        })
        fixture.emit(permissionEvent(
            "evt_forked_permission", requestID: "per_forked", sessionID: forked.rawValue
        ))
        fixture.emit(formCreatedEvent(supportedForm(id: "frm_forked", owner: .session(forked))))
        #expect(await fixture.waitUntil {
            fixture.lastReport()?.requests.map(\.id).sorted() == ["frm_forked", "per_forked"]
        })
        #expect(await fixture.client.tabs().selected == forked)
        await fixture.client.stop()
    }


    // MARK: - Active discovery

    @Test func transcriptEventDuringInitialReadLeavesDirtyWithoutPayloadReplay() async throws {
        let fixture = ClientFixture()
        let gate = ConversationFakeTransport.Gate()
        fixture.transport.mutate {
            $0.recentPages = [
                page([user("msg_u", "question")]),
                page([user("msg_u", "question"), assistant("msg_a", ["final"])])
            ]
            $0.nextRecentGate = gate
        }
        let probe = ConversationProbe(await fixture.client.attach())
        let start = Task { try await fixture.client.start(tabs: [root], selected: root) }
        #expect(await fixture.waitForCall("messages:recent"))
        let beforeEvent = probe.updateCount
        fixture.emit(textEndedEvent("evt_during", text: "final"))
        #expect(await probe.waitForUpdateCount(above: beforeEvent))
        gate.openGate()
        try await start.value
        let state = await probe.state { $0.messages.contains { $0.id == "msg_a" } }
        #expect(state?.replyText(through: nil) == "final")
        #expect(fixture.transport.read { $0.recentReads } == 2)
        #expect(state?.messages.count == 2)
    }

    @Test func nonresidentEndAfterPageCaptureBeforeDeliveryTriggersOneWindowFollowup() async throws {
        let fixture = ClientFixture()
        let gate = ConversationFakeTransport.Gate()
        fixture.transport.mutate {
            $0.recentPages = [page([user("msg_u", "question")])]
            $0.nextRecentGate = gate
        }
        let probe = ConversationProbe(await fixture.client.attach())
        let start = Task { try await fixture.client.start(tabs: [root], selected: root) }
        #expect(await fixture.waitForCall("messages:recent"))
        fixture.transport.mutate {
            $0.recentPages.append(page([
                user("msg_u", "question"),
                assistant("msg_a", ["authoritative end"])
            ]))
        }
        let beforeEvent = probe.updateCount
        fixture.emit(textEndedEvent("evt_after_capture", text: "authoritative end"))
        #expect(await probe.waitForUpdateCount(above: beforeEvent))
        gate.openGate()
        try await start.value
        let state = await probe.state { $0.messages.contains { $0.id == "msg_a" } }
        #expect(state?.replyText(through: nil) == "authoritative end")
        #expect(fixture.transport.read { $0.recentReads } == 2)
    }

    @Test func nonresidentToolUpdateAfterPageCaptureBeforeDeliveryTriggersOneWindowFollowup() async throws {
        let fixture = ClientFixture()
        let gate = ConversationFakeTransport.Gate()
        fixture.transport.mutate {
            $0.recentPages = [page([user("msg_u", "question")])]
            $0.nextRecentGate = gate
        }
        let probe = ConversationProbe(await fixture.client.attach())
        let start = Task { try await fixture.client.start(tabs: [root], selected: root) }
        #expect(await fixture.waitForCall("messages:recent"))
        fixture.transport.mutate {
            $0.recentPages.append(page([
                user("msg_u", "question"),
                assistant("msg_a", tools: [.init(
                    toolID: "tool_a", name: "shell", display: .shell,
                    summary: "ls", state: .completed
                )])
            ]))
        }
        let beforeEvent = probe.updateCount
        fixture.emit(toolEvent("evt_tool_after_capture"))
        #expect(await probe.waitForUpdateCount(above: beforeEvent))
        gate.openGate()
        try await start.value
        let state = await probe.state { $0.messages.contains { $0.id == "msg_a" } }
        #expect(state?.entries.contains { entry in
            if case .tool(let tool) = entry.kind { return tool.state == .completed }
            return false
        } == true)
        #expect(fixture.transport.read { $0.recentReads } == 2)
    }

    @Test func oldGenerationAndForeignOwnerCannotDirtyActiveDiscovery() async throws {
        let fixture = ClientFixture()
        let gate = ConversationFakeTransport.Gate()
        fixture.transport.mutate {
            $0.recentPages = [page([user("msg_u", "question")])]
            $0.nextRecentGate = gate
        }
        let probe = ConversationProbe(await fixture.client.attach())
        let start = Task { try await fixture.client.start(tabs: [root], selected: root) }
        #expect(await fixture.waitForCall("messages:recent"))
        fixture.emit(textEndedEvent(
            "evt_foreign", messageID: "msg_foreign", sessionID: other.rawValue
        ))
        gate.openGate()
        try await start.value
        _ = await probe.state { $0.messages.contains { $0.id == "msg_u" } }
        #expect(fixture.transport.read { $0.recentReads } == 1)
        #expect(fixture.transport.read { $0.messageReads } == 0)
    }

    @Test func discoveryFollowupMutationRemainsPendingWithoutThirdAutomaticRead() async throws {
        let fixture = ClientFixture()
        let firstGate = ConversationFakeTransport.Gate()
        let followUpGate = ConversationFakeTransport.Gate()
        fixture.transport.mutate {
            $0.recentPages = [
                page([user("msg_u", "question"), assistant("msg_a", ["base"])]),
                page([user("msg_u", "question"), assistant("msg_a", ["first"])])
            ]
            $0.recentGates[1] = firstGate
            $0.recentGates[2] = followUpGate
        }
        let probe = ConversationProbe(await fixture.client.attach())
        let start = Task { try await fixture.client.start(tabs: [root], selected: root) }
        #expect(await fixture.waitForRecentReads(1))
        let beforeFirst = probe.updateCount
        fixture.emit(textDeltaEvent("evt_first_delta"))
        #expect(await probe.waitForUpdateCount(above: beforeFirst))
        firstGate.openGate()
        #expect(await fixture.waitForRecentReads(2))
        let beforeFollowUp = probe.updateCount
        fixture.emit(textDeltaEvent("evt_during_followup"))
        #expect(await probe.waitForUpdateCount(above: beforeFollowUp))
        followUpGate.openGate()
        try await start.value
        let state = await probe.state { $0.replyText(through: nil) == "first" }
        #expect(state?.syncReasons.contains(.recovering) == true)
        #expect(fixture.transport.read { $0.recentReads } == 2)
        try? await Task.sleep(for: .milliseconds(100))
        #expect(fixture.transport.read { $0.recentReads } == 2)
    }

    // MARK: - Revert context fencing

    @Test func staleContextCannotClearObservedRevertFence() async throws {
        let fixture = ClientFixture()
        fixture.transport.mutate {
            $0.recentPages = [page([
                user("msg_u", "question"),
                assistant("msg_a", ["reverted answer"]),
                user("msg_u2", "later")
            ])]
        }
        let (probe, attachment) = try await fixture.attachProbeAndStart()
        _ = await probe.state { $0.messages.count == 3 }

        let gate = ConversationFakeTransport.Gate()
        // The response is captured before the gate: it reports no revert, as a
        // server sampled before the staged event would.
        fixture.transport.mutate {
            $0.contexts[root.rawValue] = .init(
                location: .init(owner: .session(root), directory: "/fixture/ses_root"),
                revertMessageID: nil
            )
            $0.contextReadGates[2] = gate
        }
        let generation = try #require(probe.latestState?.selectionGeneration)
        try await fixture.client.perform(
            .refresh(sessionID: root, selectionGeneration: generation),
            requestSequence: 20, attachmentID: attachment.id
        )
        #expect(await fixture.waitUntil {
            fixture.transport.read { $0.contextReads >= 2 }
        })
        fixture.emit(revertStagedEvent("evt_revert_staged", messageID: "msg_a"))
        _ = await probe.state { $0.revertedAt == "msg_a" }
        gate.openGate()
        try? await Task.sleep(for: .milliseconds(100))
        let state = probe.latestState
        #expect(state?.revertedAt == "msg_a")
        #expect(state?.messages.map(\.id) == ["msg_u"])
        #expect(state?.replyText(through: nil) == nil)
        await fixture.client.stop()
    }

    // MARK: - Reconnect and presentation

    @Test func reconnectResolvesDisplayedChildNotTabRoot() async throws {
        let fixture = ClientFixture()
        fixture.transport.mutate {
            $0.familyByRoot[root.rawValue] = [
                .init(id: root.rawValue), .init(id: child.rawValue, parentID: root.rawValue)
            ]
            $0.contexts[root.rawValue] = .init(
                location: .init(owner: .session(root), directory: "/root-dir"),
                revertMessageID: nil
            )
            $0.contexts[child.rawValue] = .init(
                location: .init(owner: .session(child), directory: "/child-dir"),
                revertMessageID: nil
            )
            $0.recentPages = [
                page([user("msg_root", "root")]),
                page([user("msg_child", "child one")])
            ]
        }
        let (probe, attachment) = try await fixture.attachProbeAndStart()
        _ = await probe.state { $0.messages.first?.id == "msg_root" }
        try await fixture.client.perform(
            .showSession(child), requestSequence: 1, attachmentID: attachment.id
        )
        _ = await probe.state { $0.sessionID == child && $0.messages.first?.id == "msg_child" }
        let rootOptionCalls = fixture.transport.read { state in
            state.calls.filter { $0 == "agents:/root-dir" }.count
        }
        let rootContextCalls = fixture.transport.read { state in
            state.calls.filter { $0 == "context:ses_root" }.count
        }
        let childContextCalls = fixture.transport.read { state in
            state.calls.filter { $0 == "context:ses_child" }.count
        }
        fixture.transport.mutate {
            $0.recentPages = [
                page([user("msg_child", "child one"), user("msg_child2", "child two")])
            ]
        }
        fixture.endEventStream()
        #expect(await fixture.waitForEventStream(2))
        #expect(await fixture.waitUntil {
            fixture.transport.read {
                $0.calls.filter { $0 == "context:ses_child" }.count > childContextCalls
            }
        })
        let state = await probe.state {
            $0.sessionID == child
                && $0.location?.directory == "/child-dir"
                && $0.messages.map(\.id) == ["msg_child", "msg_child2"]
        }
        #expect(state != nil)
        #expect(state?.parent == root)
        #expect(fixture.transport.read { state in
            state.calls.filter { $0 == "agents:/root-dir" }.count
        } == rootOptionCalls)
        #expect(fixture.transport.read { state in
            state.calls.filter { $0 == "context:ses_root" }.count
        } == rootContextCalls)
        #expect(try await fixture.client.findFiles(query: "child-search") == [])
        #expect(fixture.transport.read {
            $0.calls.contains("findFiles:/child-dir:child-search")
        })
        #expect(!fixture.transport.read {
            $0.calls.contains("findFiles:/root-dir:child-search")
        })
        await fixture.client.stop()
    }

    @Test func disconnectFencesParkedReadAndReconnectStillRecovers() async throws {
        let fixture = ClientFixture()
        let gate = ConversationFakeTransport.Gate(releasesOnCancellation: false)
        fixture.transport.mutate {
            $0.recentPages = [
                page([user("msg_u", "one"), assistant("msg_a", ["base"])]),
                page([user("msg_u", "two"), assistant("msg_a", ["fresh"])])
            ]
            $0.messageResponses["msg_a"] = assistant("msg_a", ["stale old"])
            $0.messageGates["msg_a"] = gate
        }
        let probe = try await fixture.attachAndStart()
        _ = await probe.state { $0.messages.count == 2 }
        let beforeReads = fixture.transport.read { $0.recentReads }
        fixture.emit(textDeltaEvent("evt_held"))
        #expect(await fixture.waitForMessageReads(1))
        fixture.endEventStream()
        #expect(await fixture.waitForEventStream(2))
        // The new generation reads its own window without waiting for the parked
        // old response, and clears the gap without an extra external trigger.
        let recovered = await probe.state(timeout: .seconds(5)) { state in
            state.gap == false && state.messages.map(\.id) == ["msg_u", "msg_a"]
                && state.entries.contains { entry in
                    if case .user(let text, _) = entry.kind { return text == "two" }
                    return false
                }
        }
        #expect(recovered != nil)
        #expect(fixture.transport.read { $0.recentReads } > beforeReads)
        gate.openGate()
        try? await Task.sleep(for: .milliseconds(100))
        let after = probe.latestState
        #expect(after?.entries.contains { entry in
            if case .text(let text) = entry.kind { return text == "stale old" }
            return false
        } == false)
        #expect(after?.gap == false)
        await fixture.client.stop()
    }

    // MARK: - Agent hard gate

    @Test func agentPermissionReplyWorksWithoutUIAttachment() async throws {
        let fixture = ClientFixture()
        let permission = readPermission(id: "per_read")
        fixture.transport.mutate { $0.permissionsBySession[root.rawValue] = [permission] }
        try await fixture.client.start(tabs: [root], selected: root)
        let authorized = ConversationRecorder<Void>()
        let result = try await fixture.client.performAgentAction(
            .replyPermission(id: "per_read", decision: .once, message: nil)
        ) { authorized.append(()) }
        #expect(result == .permissionApplied(permission))
        #expect(authorized.count == 1)
        #expect(fixture.transport.read { $0.performedActions.last }
                == .replyPermission(id: "per_read", decision: .once, message: nil))
        await fixture.client.stop()
    }

    @Test func agentAlwaysAndUnsafeRequestsAreGatedBeforeNetwork() async throws {
        let fixture = ClientFixture()
        let permission = OpenCodePendingPermission(
            id: "per_bash", sessionID: root, title: "bash", body: "rm -rf build", allowAlways: true
        )
        fixture.transport.mutate { $0.permissionsBySession[root.rawValue] = [permission] }
        try await fixture.client.start(tabs: [root], selected: root)
        do {
            _ = try await fixture.client.performAgentAction(
                .replyPermission(id: "per_bash", decision: .always, message: nil)
            ) {}
            Issue.record("An agent always decision unexpectedly applied")
        } catch let error as OpenCodeAgentActionError {
            #expect(error == .gated(permission: permission, reason: .alwaysDecision))
        }
        do {
            _ = try await fixture.client.performAgentAction(
                .replyPermission(id: "per_bash", decision: .once, message: nil)
            ) {}
            Issue.record("An agent bash permission unexpectedly applied")
        } catch let error as OpenCodeAgentActionError {
            #expect(error == .gated(permission: permission, reason: .commandExecution))
        }
        #expect(fixture.transport.read { $0.performedActions.isEmpty })
        await fixture.client.stop()
    }

    @Test func agentReplyRequiresTheExactLiveRequestAndOwnedSession() async throws {
        let fixture = ClientFixture()
        let otherPermission = readPermission(id: "per_other", sessionID: other)
        fixture.transport.mutate {
            $0.permissionsBySession[root.rawValue] = [readPermission(id: "per_current")]
        }
        try await fixture.client.start(tabs: [root, other], selected: root)
        do {
            _ = try await fixture.client.performAgentAction(
                .replyPermission(id: "per_missing", decision: .once, message: nil)
            ) {}
            Issue.record("A stale request unexpectedly applied")
        } catch let error as OpenCodeAgentActionError {
            #expect(error == .stalePermission(requestID: "per_missing"))
        }
        fixture.transport.mutate { $0.permissionsBySession[root.rawValue] = [otherPermission] }
        do {
            _ = try await fixture.client.performAgentAction(
                .replyPermission(id: "per_other", decision: .once, message: nil)
            ) {}
            Issue.record("A request for another session unexpectedly applied")
        } catch let error as OpenCodeAgentActionError {
            #expect(error == .requestSessionMismatch(other.rawValue))
        }
        #expect(fixture.transport.read { $0.performedActions.isEmpty })
        await fixture.client.stop()
    }

    @Test func agentPermissionReplyAcceptsAnOwnedChildButNotAnotherSessionsRequest() async throws {
        let fixture = ClientFixture()
        let childPermission = readPermission(id: "per_child", sessionID: child)
        fixture.transport.mutate {
            $0.familyByRoot[root.rawValue] = [
                .init(id: root.rawValue), .init(id: child.rawValue, parentID: root.rawValue)
            ]
            $0.permissionsBySession[child.rawValue] = [childPermission]
        }
        let (probe, attachment) = try await fixture.attachProbeAndStart()
        try await fixture.client.perform(
            .showSession(child), requestSequence: 1, attachmentID: attachment.id
        )
        _ = await probe.state { $0.sessionID == child }
        await fixture.client.detach(attachment.id)
        let result = try await fixture.client.performAgentAction(
            .replyPermission(id: "per_child", decision: .once, message: nil)
        ) {}
        #expect(result == .permissionApplied(childPermission))

        fixture.transport.mutate {
            $0.permissionsBySession[child.rawValue] = [readPermission(id: "per_root", sessionID: root)]
        }
        do {
            _ = try await fixture.client.performAgentAction(
                .replyPermission(id: "per_root", decision: .once, message: nil)
            ) {}
            Issue.record("A root request while a child was displayed unexpectedly applied")
        } catch let error as OpenCodeAgentActionError {
            #expect(error == .requestSessionMismatch(root.rawValue))
        }
        await fixture.client.stop()
    }

    @Test func agentPermissionRequiresTheExactRequiredRoot() async throws {
        let fixture = ClientFixture()
        let permission = readPermission(id: "per_root_guard")
        fixture.transport.mutate { $0.permissionsBySession[root.rawValue] = [permission] }
        try await fixture.client.start(tabs: [root, other], selected: root)
        do {
            _ = try await fixture.client.performAgentAction(
                .replyPermission(id: "per_root_guard", decision: .once, message: nil),
                requiredRoot: other
            ) {}
            Issue.record("A mismatched required root unexpectedly dispatched")
        } catch let error as OpenCodeAgentActionError {
            #expect(error == .foreignSession)
        }
        #expect(fixture.transport.read { $0.performedActions.isEmpty })
        let result = try await fixture.client.performAgentAction(
            .replyPermission(id: "per_root_guard", decision: .once, message: nil),
            requiredRoot: root
        ) {}
        #expect(result == .permissionApplied(permission))
        await fixture.client.stop()
    }

    @Test func agentPermissionUsesFinalAuthorizationAfterTheLiveRead() async throws {
        let fixture = ClientFixture()
        let gate = ConversationFakeTransport.Gate()
        let permission = readPermission(id: "per_auth")
        fixture.transport.mutate { $0.permissionsBySession[root.rawValue] = [permission] }
        try await fixture.client.start(tabs: [root], selected: root)
        fixture.transport.mutate { $0.permissionsGates[root.rawValue] = gate }
        let userInControl = ConversationRecorder<Bool>()
        let client = fixture.client
        let transport = fixture.transport
        let task = Task {
            try await client.performAgentAction(
                .replyPermission(id: "per_auth", decision: .once, message: nil)
            ) {
                if userInControl.last == true {
                    throw OpenCodeAgentActionError.operationMismatch
                }
            }
        }
        let reading = await fixture.waitUntil {
            transport.read { state in
                state.calls.filter { $0 == "permissions:\(root.rawValue)" }.count >= 2
            }
        }
        #expect(reading)
        userInControl.append(true)
        gate.openGate()
        do {
            _ = try await task.value
            Issue.record("Takeover during the live read did not block dispatch")
        } catch let error as OpenCodeAgentActionError {
            #expect(error == .operationMismatch)
        }
        #expect(transport.read { $0.performedActions.isEmpty })
        await fixture.client.stop()
    }

    @Test func agentFormReplyDoesNotTreatProvider404AsSuccess() async throws {
        let fixture = ClientFixture()
        let form = supportedForm(id: "frm_agent")
        fixture.transport.mutate {
            $0.formsBySession[root.rawValue] = [form]
            $0.errors["perform:replyForm"] = OpenCodeV2TransportError.httpStatus(404)
        }
        try await fixture.client.start(tabs: [root], selected: root)
        do {
            _ = try await fixture.client.performAgentAction(
                .replyForm(id: "frm_agent", values: ["name": .text("value")])
            ) {}
            Issue.record("A 404 form reply unexpectedly succeeded")
        } catch let error as OpenCodeAgentActionError {
            #expect(error == .staleForm(requestID: "frm_agent"))
        }
        #expect(fixture.transport.read { $0.performedActions.last }
                == .replyForm(id: "frm_agent", values: ["name": .text("value")]))
        await fixture.client.stop()
    }

    @Test func agentFormReplyUsesLiveRequestWithoutUIAttachment() async throws {
        let fixture = ClientFixture()
        let form = supportedForm(id: "frm_agent")
        fixture.transport.mutate { $0.formsBySession[root.rawValue] = [form] }
        try await fixture.client.start(tabs: [root], selected: root)
        let result = try await fixture.client.performAgentAction(
            .replyForm(id: "frm_agent", values: ["name": .text("value")])
        ) {}
        #expect(result == .applied)
        #expect(fixture.transport.read { $0.performedActions.last }
                == .replyForm(id: "frm_agent", values: ["name": .text("value")]))
        await fixture.client.stop()
    }

    @Test func agentRechecksAnAnsweredRequestAfterFinalAuthorizationSuspends() async throws {
        let fixture = ClientFixture()
        let authorizationGate = ConversationFakeTransport.Gate()
        let permission = readPermission(id: "per_auth_race")
        fixture.transport.mutate { $0.permissionsBySession[root.rawValue] = [permission] }
        try await fixture.client.start(tabs: [root], selected: root)
        let authorized = ConversationRecorder<Void>()
        let client = fixture.client
        let task = Task {
            try await client.performAgentAction(
                .replyPermission(id: "per_auth_race", decision: .once, message: nil)
            ) {
                authorized.append(())
                await authorizationGate.wait()
            }
        }
        let began = await fixture.waitUntil { authorized.count == 1 }
        #expect(began)
        fixture.emit(permissionReplyEvent("evt_agent_auth_race", requestID: "per_auth_race"))
        try? await Task.sleep(for: .milliseconds(50))
        authorizationGate.openGate()
        do {
            _ = try await task.value
            Issue.record("An answered request survived the final authorization")
        } catch let error as OpenCodeAgentActionError {
            #expect(error == .stalePermission(requestID: "per_auth_race"))
        }
        #expect(fixture.transport.read { $0.performedActions.isEmpty })
        await fixture.client.stop()
    }

    @Test func agentRechecksAnAnsweredRequestAfterTheLiveReadSuspends() async throws {
        let fixture = ClientFixture()
        let gate = ConversationFakeTransport.Gate()
        let permission = readPermission(id: "per_race")
        fixture.transport.mutate { $0.permissionsBySession[root.rawValue] = [permission] }
        try await fixture.client.start(tabs: [root], selected: root)
        fixture.transport.mutate { $0.permissionsGates[root.rawValue] = gate }
        let client = fixture.client
        let transport = fixture.transport
        let task = Task {
            try await client.performAgentAction(
                .replyPermission(id: "per_race", decision: .once, message: nil)
            ) {}
        }
        let reading = await fixture.waitUntil {
            transport.read { state in
                state.calls.filter { $0 == "permissions:\(root.rawValue)" }.count >= 2
            }
        }
        #expect(reading)
        fixture.emit(permissionReplyEvent("evt_agent_race", requestID: "per_race"))
        try? await Task.sleep(for: .milliseconds(50))
        gate.openGate()
        do {
            _ = try await task.value
            Issue.record("An answered request unexpectedly applied")
        } catch let error as OpenCodeAgentActionError {
            #expect(error == .stalePermission(requestID: "per_race"))
        }
        #expect(fixture.transport.read { $0.performedActions.isEmpty })
        await fixture.client.stop()
    }

    @Test func guiPermissionReplyKeepsExistingAllowAlwaysBehavior() async throws {
        let fixture = ClientFixture()
        let permission = OpenCodePendingPermission(
            id: "per_gui", sessionID: root, title: "bash", body: "ls", allowAlways: true
        )
        fixture.transport.mutate { $0.permissionsBySession[root.rawValue] = [permission] }
        let (probe, attachment) = try await fixture.attachProbeAndStart()
        _ = await probe.state { $0.bottom.permission?.id == "per_gui" }
        try await fixture.client.perform(
            .replyPermission(id: "per_gui", decision: .always, message: nil),
            requestSequence: 1, attachmentID: attachment.id
        )
        #expect(fixture.transport.read { $0.performedActions.last }
                == .replyPermission(id: "per_gui", decision: .always, message: nil))
        await fixture.client.stop()
    }

    // MARK: - Request cache coherence

    @Test func answeredRequestsDoNotReturnAfterSelectingAwayAndBack() async throws {
        let fixture = ClientFixture()
        fixture.transport.mutate {
            $0.permissionsBySession[root.rawValue] = [
                .init(id: "per_1", sessionID: root, title: "bash", body: "ls", allowAlways: true)
            ]
            $0.formsBySession[root.rawValue] = [supportedForm(id: "frm_1")]
        }
        let probe = try await fixture.attachAndStart(tabs: [root, other], selected: root)
        _ = await probe.state {
            $0.bottom.permission?.id == "per_1" && $0.bottom.form?.id == "frm_1"
        }
        fixture.emit(permissionReplyEvent("evt_clear_permission"))
        fixture.emit(formReplyEvent(supportedForm(id: "frm_1")))
        _ = await probe.state { $0.bottom.permission == nil && $0.bottom.form == nil }
        try await fixture.client.perform(.showSession(other), requestSequence: 1)
        try await fixture.client.perform(.showSession(root), requestSequence: 2)
        try? await Task.sleep(for: .milliseconds(100))
        #expect(probe.latestState?.bottom.permission == nil)
        #expect(probe.latestState?.bottom.form == nil)
        await fixture.client.stop()
    }

    @Test func requestCreatedWhileUnselectedAppearsOnSelection() async throws {
        let fixture = ClientFixture()
        fixture.transport.mutate {
            $0.familyByRoot[root.rawValue] = [
                .init(id: root.rawValue), .init(id: child.rawValue, parentID: root.rawValue)
            ]
        }
        let (probe, attachment) = try await fixture.attachProbeAndStart()
        fixture.transport.mutate {
            $0.permissionsBySession[child.rawValue] = [
                .init(id: "per_child", sessionID: child, title: "bash", body: "ls", allowAlways: false)
            ]
            $0.formsBySession[child.rawValue] = [supportedForm(id: "frm_child", owner: .session(child))]
        }
        fixture.emit(permissionEvent("evt_child_asked", requestID: "per_child", sessionID: child.rawValue))
        fixture.emit(formCreatedEvent(supportedForm(id: "frm_child", owner: .session(child))))
        #expect(await fixture.waitUntil {
            fixture.lastReport()?.requests.count == 2
        })
        #expect(probe.latestState?.bottom.permission == nil)
        try await fixture.client.perform(
            .showSession(child), requestSequence: 3, attachmentID: attachment.id
        )
        let childState = await probe.state {
            $0.sessionID == child
                && $0.bottom.permission?.id == "per_child"
                && $0.bottom.form?.id == "frm_child"
        }
        #expect(childState != nil)
        try await fixture.client.perform(
            .showSession(nil), requestSequence: 4, attachmentID: attachment.id
        )
        _ = await probe.state { $0.sessionID == root }
        #expect(probe.latestState?.bottom.permission == nil)
        await fixture.client.stop()
    }

    @Test func memberHydrationReplyDoesNotResurrectAnsweredRequest() async throws {
        let fixture = ClientFixture()
        let gate = ConversationFakeTransport.Gate()
        fixture.transport.mutate {
            $0.permissionsGates[child.rawValue] = gate
            $0.permissionsBySession[child.rawValue] = [
                .init(id: "per_race", sessionID: child, title: "bash", body: "ls", allowAlways: false)
            ]
        }
        let probe = try await fixture.attachAndStart()
        fixture.emit(sessionCreatedEvent(child.rawValue, parentID: root.rawValue))
        #expect(await fixture.waitForCall("permissions:ses_child"))
        fixture.emit(permissionEvent(
            "evt_race_asked", requestID: "per_race", sessionID: child.rawValue
        ))
        fixture.emit(permissionReplyEvent(
            "evt_race_replied", requestID: "per_race", sessionID: child.rawValue
        ))
        gate.openGate()
        try? await Task.sleep(for: .milliseconds(100))
        #expect(fixture.lastReport()?.requests.isEmpty == true)
        try await fixture.client.perform(.showSession(child), requestSequence: 5)
        let state = await probe.state { $0.sessionID == child }
        #expect(state != nil)
        #expect(state?.bottom.permission == nil)
        await fixture.client.stop()
    }

    @Test func reconnectRejectsContextWithWrongOwner() async throws {
        let fixture = ClientFixture()
        fixture.transport.mutate {
            $0.familyByRoot[root.rawValue] = [
                .init(id: root.rawValue), .init(id: child.rawValue, parentID: root.rawValue)
            ]
            $0.contexts[child.rawValue] = .init(
                location: .init(owner: .session(child), directory: "/child-dir"),
                revertMessageID: nil
            )
            $0.recentPages = [
                page([user("msg_root", "root")]),
                page([user("msg_child", "child one")])
            ]
        }
        let (probe, attachment) = try await fixture.attachProbeAndStart()
        _ = await probe.state { $0.messages.first?.id == "msg_root" }
        try await fixture.client.perform(
            .showSession(child), requestSequence: 1, attachmentID: attachment.id
        )
        _ = await probe.state { $0.sessionID == child && $0.location?.directory == "/child-dir" }
        fixture.transport.mutate {
            $0.contexts[child.rawValue] = .init(
                location: .init(owner: .session(root), directory: "/wrong-owner-dir"),
                revertMessageID: nil
            )
            $0.recentPages = [page([user("msg_child", "child one")])]
        }
        fixture.endEventStream()
        #expect(await fixture.waitForEventStream(2))
        #expect(await fixture.waitUntil {
            fixture.transport.read { state in
                state.calls.filter { $0 == "context:ses_child" }.count >= 3
            }
        })
        // The wrong-owner context refusal fails the reconnect's window read; wait
        // for that failed read to reach this probe instead of racing the client's
        // presentation flush with a fixed sleep.
        #expect(await probe.state {
            $0.location?.directory == "/child-dir"
                && $0.gap
                && $0.syncReasons.contains(.readFailed)
        } != nil)
        #expect(probe.latestState?.location?.directory == "/child-dir")
        #expect(probe.latestState?.gap == true)
        #expect(!fixture.transport.read { $0.calls.contains("agents:/wrong-owner-dir") })
        #expect(try await fixture.client.findFiles(query: "owner-check") == [])
        #expect(fixture.transport.read {
            $0.calls.contains("findFiles:/child-dir:owner-check")
        })
        await fixture.client.stop()
    }

    @Test func reconnectRereadsAndClearsGap() async throws {
        let fixture = ClientFixture()
        fixture.transport.mutate {
            $0.recentPages = [page([user("msg_u", "one")]),
                              page([user("msg_u", "two")])]
        }
        let probe = try await fixture.attachAndStart()
        _ = await probe.state { $0.replyText(through: nil) == nil && $0.messages.count == 1 }
        fixture.endEventStream()
        #expect(await fixture.waitForEventStream(2))
        let state = await probe.state { state in
            state.messages.first?.id == "msg_u"
                && state.entries.first.map {
                    if case .user(let text, _) = $0.kind { return text == "two" }
                    return false
                } == true
        }
        #expect(state?.gap == false)
        #expect(fixture.transport.read { $0.recentReads } >= 2)
    }

    @Test func reconnectBackoffSequence() async throws {
        let fixture = ClientFixture()
        _ = try await fixture.attachAndStart(tabs: [root], selected: root)
        fixture.transport.mutate { $0.errors["active"] = OpenCodeV2TransportError.httpStatus(500) }
        for expected in 1...5 {
            fixture.endEventStream()
            #expect(await fixture.waitForEventStream(expected + 1))
        }
        try? await Task.sleep(for: .milliseconds(100))
        let delays = fixture.sleeps.all.filter { $0 != .milliseconds(50) }
        #expect(Array(delays.prefix(5)) == [
            .milliseconds(500), .milliseconds(1_000), .milliseconds(2_000),
            .milliseconds(5_000), .milliseconds(5_000)
        ])
    }

    @Test func overflowTriggersReread() async throws {
        let fixture = ClientFixture()
        fixture.transport.mutate {
            $0.recentPages = [page([user("msg_u", "one")]),
                              page([user("msg_u", "overflow")])]
        }
        let probe = try await fixture.attachAndStart()
        _ = await probe.state { $0.messages.count == 1 }
        fixture.overflow()
        #expect(await fixture.waitForEventStream(2))
        let state = await probe.state { state in
            state.entries.first.map {
                if case .user(let text, _) = $0.kind { return text == "overflow" }
                return false
            } == true
        }
        #expect(state?.gap == false)
    }

    @Test func coreLossReportsOnceAndNeverInventsResult() async throws {
        let fixture = ClientFixture()
        _ = try await fixture.attachAndStart()
        fixture.transport.mutate { $0.errors["info"] = OpenCodeV2TransportError.httpStatus(500) }
        fixture.endEventStream()
        #expect(await fixture.waitUntil { fixture.losses.count == 1 })
        try? await Task.sleep(for: .milliseconds(100))
        #expect(fixture.losses.count == 1)
        #expect(fixture.lastReport()?.outcome == nil)
    }

    @Test func detachDropsTranscriptAndKeepsStatus() async throws {
        let fixture = ClientFixture()
        fixture.transport.mutate {
            $0.recentPages = [page([user("msg_u", "kept only while attached")])]
        }
        let (probe, attachment) = try await fixture.attachProbeAndStart()
        _ = await probe.state { $0.messages.count == 1 }
        let reportsBefore = fixture.reports.count
        await fixture.client.detach(attachment.id)
        let reattached = await fixture.client.attach()
        let second = ConversationProbe(reattached)
        let first = await second.firstUpdate()
        guard case .snapshot(_, let state)? = first else {
            Issue.record("expected a snapshot after reattaching")
            return
        }
        #expect(state.messages.isEmpty)
        #expect(state.entries.isEmpty)
        #expect(fixture.reports.count >= reportsBefore)
    }

    @Test func backgroundHintAfterThreeSecondsOfShellOrSubagent() async throws {
        let fixture = ClientFixture()
        fixture.transport.mutate {
            $0.recentPages = [page([
                user("msg_u", "run"),
                assistantTool(
                    "msg_tool", toolID: "tool_shell", name: "shell",
                    display: .shell, state: .running
                )
            ])]
        }
        let probe = try await fixture.attachAndStart()
        let state = await probe.state { $0.bottom.backgroundHint }
        #expect(state?.bottom.backgroundHint == true)
    }

    @Test func backgroundHintNotShownForOtherTools() async throws {
        let fixture = ClientFixture()
        fixture.transport.mutate {
            $0.recentPages = [page([
                user("msg_u", "run"),
                assistantTool(
                    "msg_tool", toolID: "tool_read", name: "read",
                    display: .read, state: .running
                )
            ])]
        }
        let probe = try await fixture.attachAndStart()
        _ = await probe.state { $0.messages.count == 2 }
        let ticks = fixture.sleeps.all.filter { $0 == .milliseconds(50) }.count
        fixture.clock.advance(.seconds(3))
        #expect(await fixture.waitUntil {
            fixture.sleeps.all.filter { $0 == .milliseconds(50) }.count > ticks
        })
        #expect(probe.latestState?.bottom.backgroundHint == false)
    }

    @Test func showChildProjectsChildAndNilReturnsToRoot() async throws {
        let fixture = ClientFixture()
        fixture.transport.mutate {
            $0.familyByRoot[root.rawValue] = [
                .init(id: root.rawValue), .init(id: child.rawValue, parentID: root.rawValue)
            ]
            $0.contexts[child.rawValue] = .init(
                location: .init(owner: .session(child), directory: "/child"),
                revertMessageID: nil
            )
            $0.recentPages = [
                page([user("msg_root", "root")]),
                page([user("msg_child", "child")]),
                page([user("msg_root2", "root again")])
            ]
        }
        let (probe, attachment) = try await fixture.attachProbeAndStart()
        _ = await probe.state { $0.messages.first?.id == "msg_root" }
        try await fixture.client.perform(
            .showSession(child), requestSequence: 1, attachmentID: attachment.id
        )
        let childState = await probe.state { state in
            state.sessionID == child && state.entries.contains { entry in
                if case .user(let text, _) = entry.kind { return text == "child" }
                return false
            }
        }
        #expect(childState?.parent == root)
        #expect(childState?.entries.first.map {
            if case .user(let text, _) = $0.kind { return text == "child" }
            return false
        } == true)
        try await fixture.client.perform(
            .showSession(nil), requestSequence: 2, attachmentID: attachment.id
        )
        let rootState = await probe.state {
            $0.sessionID == root && $0.parent == nil
                && $0.entries.first.map {
                    if case .user(let text, _) = $0.kind { return text == "root again" }
                    return false
                } == true
        }
        #expect(rootState != nil)
        #expect(fixture.lastReport()?.nativeTabs?.route == .session(root))
    }

    @Test func homeRootAndChildUseTheirOwnLocations() async throws {
        let fixture = ClientFixture(directory: "/home")
        fixture.transport.mutate {
            $0.familyByRoot[root.rawValue] = [
                .init(id: root.rawValue), .init(id: child.rawValue, parentID: root.rawValue)
            ]
            $0.contexts[root.rawValue] = .init(
                location: .init(owner: .session(root), directory: "/root-location"),
                revertMessageID: nil
            )
            $0.contexts[child.rawValue] = .init(
                location: .init(owner: .session(child), directory: "/child-location"),
                revertMessageID: nil
            )
            $0.agentOptions["/home"] = [.init(name: "home-agent")]
            $0.agentOptions["/root-location"] = [.init(name: "root-agent")]
            $0.agentOptions["/child-location"] = [.init(name: "child-agent")]
        }
        let (_, attachment) = try await fixture.attachProbeAndStart(tabs: [root], selected: nil)
        #expect(try await fixture.client.findFiles(query: "a") == [])
        try await fixture.client.perform(.select(root))
        #expect(try await fixture.client.findFiles(query: "b") == [])
        try await fixture.client.perform(
            .showSession(child), requestSequence: 2, attachmentID: attachment.id
        )
        #expect(try await fixture.client.findFiles(query: "c") == [])
        let calls = fixture.transport.read { $0.calls }
        #expect(calls.contains("findFiles:/home:a"))
        #expect(calls.contains("findFiles:/root-location:b"))
        #expect(calls.contains("findFiles:/child-location:c"))
        #expect(calls.contains("agents:/root-location"))
        #expect(calls.contains("agents:/child-location"))
    }

    @Test func unresolvedChildNeverReadsServerDefault() async throws {
        let fixture = ClientFixture(directory: "/home")
        fixture.transport.mutate {
            $0.familyByRoot[root.rawValue] = [
                .init(id: root.rawValue), .init(id: child.rawValue, parentID: root.rawValue)
            ]
            $0.errors["context:ses_child"] = OpenCodeV2TransportError.httpStatus(500)
        }
        let (probe, attachment) = try await fixture.attachProbeAndStart()
        try await fixture.client.perform(
            .showSession(child), requestSequence: 1, attachmentID: attachment.id
        )
        let state = await probe.state { $0.sessionID == child }
        #expect(state?.location == nil)
        await #expect(throws: OpenCodeConversationClientError.staleSelection) {
            try await fixture.client.findFiles(query: "never")
        }
        let calls = fixture.transport.read { $0.calls }
        #expect(!calls.contains { $0.hasPrefix("agents:/fixture/ses_child") })
        #expect(!calls.contains { $0.hasPrefix("agents:/home") && state?.location == nil })
    }

    @Test func selectionChangeDiscardsOldLocationResponse() async throws {
        let fixture = ClientFixture()
        let gate = ConversationFakeTransport.Gate()
        fixture.transport.mutate {
            $0.contextGates[root.rawValue] = gate
            $0.contexts[other.rawValue] = .init(
                location: .init(owner: .session(other), directory: "/other"),
                revertMessageID: nil
            )
            $0.recentPages = [page([user("msg_other", "other")])]
        }
        let attachment = await fixture.client.attach()
        let probe = ConversationProbe(attachment)
        let start = Task { try await fixture.client.start(tabs: [root, other], selected: root) }
        #expect(await fixture.waitForCall("context:ses_root"))
        try await fixture.client.perform(.select(other))
        gate.openGate()
        try await start.value
        let state = await probe.state { $0.sessionID == other && $0.messages.first?.id == "msg_other" }
        #expect(state?.location?.directory == "/other")
        #expect(state?.sessionID == other)
    }

    @Test func reconnectRefreshesLocationAndOptions() async throws {
        let fixture = ClientFixture()
        fixture.transport.mutate {
            $0.recentPages = [page([user("msg_u", "one")]), page([user("msg_u", "two")])]
            $0.contexts[root.rawValue] = .init(
                location: .init(owner: .session(root), directory: "/one"),
                revertMessageID: nil
            )
            $0.agentOptions["/one"] = [.init(name: "one")]
        }
        let probe = try await fixture.attachAndStart()
        _ = await probe.state { $0.location?.directory == "/one" }
        fixture.transport.mutate {
            $0.contexts[root.rawValue] = .init(
                location: .init(owner: .session(root), directory: "/two"),
                revertMessageID: nil
            )
            $0.agentOptions["/two"] = [.init(name: "two")]
        }
        fixture.endEventStream()
        #expect(await fixture.waitForEventStream(2))
        let state = await probe.state {
            $0.location?.directory == "/two" && $0.options.agents.first?.name == "two"
        }
        #expect(state != nil)
    }

    // MARK: - Family request hydration

    @Test func foreignRootCreationNeverSchedulesHydrationOrMembership() async throws {
        let fixture = ClientFixture()
        let probe = try await fixture.attachAndStart()
        // `start` queues the initial root presentation behind the flush tick.
        // Observe that publication before using reports to fence later events.
        let initial = await probe.state { $0.sessionID == root }
        #expect(initial != nil)
        let marker = await fixture.reports.count
        fixture.emit(sessionCreatedEvent("ses_foreign_root"))
        fixture.emit(executionEvent("evt_marker_foreign", .started))
        #expect(await fixture.waitUntil { fixture.reports.count > marker })
        let calls = fixture.transport.read { $0.calls }
        #expect(!calls.contains("permissions:ses_foreign_root"))
        #expect(!calls.contains("forms:ses_foreign_root"))
        await #expect(throws: OpenCodeConversationClientError.foreignSession) {
            try await fixture.client.perform(
                .showSession(HarnessSessionID("ses_foreign_root")), requestSequence: 90
            )
        }
        await #expect(throws: OpenCodeConversationClientError.foreignSession) {
            try await fixture.client.toolDetail(
                HarnessSessionID("ses_foreign_root"),
                messageID: "msg_foreign",
                toolID: "tool_foreign"
            )
        }
        #expect(probe.latestState?.sessionID == root)
        await fixture.client.stop()
    }

    @Test func foreignChildOfForeignRootNeverBecomesFamily() async throws {
        let fixture = ClientFixture()
        _ = try await fixture.attachAndStart()
        let marker = await fixture.reports.count
        fixture.emit(sessionCreatedEvent("ses_foreign_root"))
        fixture.emit(sessionCreatedEvent("ses_foreign_child", parentID: "ses_foreign_root"))
        fixture.emit(executionEvent("evt_marker_foreign_child", .started))
        #expect(await fixture.waitUntil { fixture.reports.count > marker })
        let calls = fixture.transport.read { $0.calls }
        #expect(!calls.contains { $0.contains("ses_foreign") })
        await #expect(throws: OpenCodeConversationClientError.foreignSession) {
            try await fixture.client.perform(
                .showSession(HarnessSessionID("ses_foreign_child")), requestSequence: 91
            )
        }
        await #expect(throws: OpenCodeConversationClientError.foreignSession) {
            try await fixture.client.toolDetail(
                HarnessSessionID("ses_foreign_child"),
                messageID: "msg_foreign",
                toolID: "tool_foreign"
            )
        }
        await fixture.client.stop()
    }

    @Test func authorizedNewChildHydratesBothRequests() async throws {
        let fixture = ClientFixture()
        fixture.transport.mutate {
            $0.permissionsBySession[child.rawValue] = [
                .init(id: "per_new", sessionID: child, title: "bash", body: "ls", allowAlways: true)
            ]
            $0.formsBySession[child.rawValue] = [supportedForm(id: "frm_new", owner: .session(child))]
        }
        _ = try await fixture.attachAndStart()
        fixture.emit(sessionCreatedEvent(child.rawValue, parentID: root.rawValue))
        #expect(await fixture.waitUntil {
            fixture.lastReport()?.requests.count == 2
        })
        #expect(fixture.transport.read { $0.calls.contains("permissions:ses_child") })
        #expect(fixture.transport.read { $0.calls.contains("forms:ses_child") })
        try await fixture.client.perform(.showSession(child), requestSequence: 92)
        #expect(await fixture.client.tabs().selected == root)
        await #expect(throws: Never.self) {
            _ = try await fixture.client.toolDetail(
                child, messageID: "msg_child", toolID: "tool_child"
            )
        }
        await fixture.client.stop()
    }

    @Test func delayedMembershipCannotGrantAfterRootDeleted() async throws {
        let fixture = ClientFixture()
        let gate = ConversationFakeTransport.Gate()
        fixture.transport.mutate {
            $0.permissionsGates[child.rawValue] = gate
            $0.permissionsBySession[child.rawValue] = [
                .init(id: "per_delayed", sessionID: child, title: "bash", body: "ls", allowAlways: true)
            ]
        }
        let probe = try await fixture.attachAndStart()
        fixture.emit(sessionCreatedEvent(child.rawValue, parentID: root.rawValue))
        #expect(await fixture.waitForCall("permissions:ses_child"))
        let contextCalls = fixture.transport.read { state in
            state.calls.filter { $0 == "context:\(root.rawValue)" }.count
        }
        fixture.emit(sessionDeletedEvent(root.rawValue))
        // The deletion and the following location event share the SSE stream.
        // Its context read proves the deletion was recorded before the gated
        // permission response is allowed to return, so this does not race the
        // independent HTTP resume.
        fixture.emit(event("evt_deletion_sentinel", .selection(.location(
            sessionID: root.rawValue, directory: "/sentinel"
        ))))
        #expect(await fixture.waitUntil {
            fixture.transport.read { state in
                state.calls.filter { $0 == "context:\(root.rawValue)" }.count > contextCalls
            }
        })
        let reportsBeforeResume = fixture.reports.count
        gate.openGate()
        // The resumed member read must return without committing; flushing the
        // buffered deletion then completes and publishes a report.
        #expect(await fixture.waitUntil { fixture.reports.count > reportsBeforeResume })
        let calls = fixture.transport.read { $0.calls }
        #expect(!calls.contains("forms:ses_child"))
        #expect(fixture.lastReport()?.requests.isEmpty == true)
        await #expect(throws: OpenCodeConversationClientError.foreignSession) {
            try await fixture.client.perform(.showSession(child), requestSequence: 93)
        }
        await #expect(throws: OpenCodeConversationClientError.foreignSession) {
            try await fixture.client.toolDetail(child, messageID: "msg_child", toolID: "tool_child")
        }
        _ = probe.latestState
        await fixture.client.stop()
    }

    @Test func ownedRootHydrationCannotCommitAfterRootDeletion() async throws {
        let created = HarnessSessionID("ses_created")
        let fixture = ClientFixture()
        let gate = ConversationFakeTransport.Gate()
        fixture.transport.mutate {
            $0.permissionsGates[created.rawValue] = gate
            $0.permissionsBySession[created.rawValue] = [
                .init(id: "per_created", sessionID: created, title: "bash", body: "ls", allowAlways: true)
            ]
        }
        _ = try await fixture.attachAndStart(tabs: [], selected: nil)
        try await fixture.client.perform(
            .send(text: "create", files: [], requestID: UUID()), requestSequence: 1
        )
        #expect(await fixture.waitForCall("permissions:\(created.rawValue)", timeout: 3))
        let contextCalls = fixture.transport.read { state in
            state.calls.filter { $0 == "context:\(created.rawValue)" }.count
        }
        fixture.emit(sessionDeletedEvent(created.rawValue))
        // A non-buffered location event follows the deletion on the same stream.
        // Its context read proves the deletion was recorded before the gated
        // permission response is allowed to return.
        fixture.emit(event("evt_deletion_sentinel", .selection(.location(
            sessionID: created.rawValue, directory: "/sentinel"
        ))))
        #expect(await fixture.waitUntil {
            fixture.transport.read { state in
                state.calls.filter { $0 == "context:\(created.rawValue)" }.count > contextCalls
            }
        })
        gate.openGate()
        try? await Task.sleep(for: .milliseconds(100))
        #expect(!fixture.transport.read { $0.calls.contains("forms:\(created.rawValue)") })
        #expect(fixture.lastReport()?.requests.isEmpty == true)
        #expect(fixture.transport.read { $0.calls.contains("permissions:\(created.rawValue)") })
        await fixture.client.stop()
    }

    @Test func ownedRootReadFailureSurvivesConcurrentFamilyCommit() async throws {
        let created = HarnessSessionID("ses_created")
        let fixture = ClientFixture()
        let fullPermissionsGate = ConversationFakeTransport.Gate()
        let fullFormsGate = ConversationFakeTransport.Gate()
        let memberGate = ConversationFakeTransport.Gate()
        fixture.transport.mutate {
            $0.errors["permissions:\(created.rawValue)"] = OpenCodeV2TransportError.httpStatus(500)
            $0.permissionsGates[created.rawValue] = memberGate
        }
        _ = try await fixture.attachAndStart()
        try await fixture.client.perform(.new)
        fixture.transport.mutate {
            $0.permissionsGates[root.rawValue] = fullPermissionsGate
            $0.formsGates[root.rawValue] = fullFormsGate
        }
        let rootPermissionCalls = fixture.transport.read { state in
            state.calls.filter { $0 == "permissions:ses_root" }.count
        }
        let rootFormCalls = fixture.transport.read { state in
            state.calls.filter { $0 == "forms:ses_root" }.count
        }
        fixture.endEventStream()
        #expect(await fixture.waitForEventStream(2))
        #expect(await fixture.waitUntil {
            fixture.transport.read { state in
                state.calls.filter { $0 == "permissions:ses_root" }.count > rootPermissionCalls
            }
        })

        // Create the root while the reconnect family read is parked. Its member
        // read fails, but the family read must not later declare health.
        let send = Task {
            try await fixture.client.perform(
                .send(text: "create", files: [], requestID: UUID()), requestSequence: 1
            )
        }
        #expect(await fixture.waitForCall("permissions:\(created.rawValue)", timeout: 3))
        try await send.value

        fullPermissionsGate.openGate()
        #expect(await fixture.waitUntil {
            fixture.transport.read { state in
                state.calls.filter { $0 == "forms:ses_root" }.count > rootFormCalls
            }
        })
        let beforeFailure = fixture.reports.count
        memberGate.openGate()
        #expect(await fixture.waitUntil { fixture.reports.count > beforeFailure })

        let beforeCommit = fixture.reports.count
        fullFormsGate.openGate()
        #expect(await fixture.waitUntil { fixture.reports.count > beforeCommit })
        try? await Task.sleep(for: .milliseconds(50))
        #expect(fixture.lastReport()?.complete == false)
        #expect(fixture.lastReport()?.tabAttention?.complete == false)
        await fixture.client.stop()
    }

    @Test func initialHydrationFindsPredatingUnselectedChildRequests() async throws {
        let fixture = ClientFixture()
        fixture.transport.mutate {
            $0.familyByRoot[root.rawValue] = [
                .init(id: root.rawValue), .init(id: child.rawValue, parentID: root.rawValue)
            ]
            $0.permissionsBySession[child.rawValue] = [
                .init(id: "per_child", sessionID: child, title: "bash", body: "ls", allowAlways: true)
            ]
            $0.formsBySession[child.rawValue] = [supportedForm(id: "frm_child", owner: .session(child))]
        }
        _ = try await fixture.attachAndStart()
        let report = try #require(fixture.lastReport())
        #expect(report.requests.count == 2)
        #expect(report.requests.allSatisfy { $0.sessionID == child.rawValue })
        #expect(report.tabAttention?.requests.allSatisfy { $0.rootSessionID == root.rawValue } == true)
        let calls = fixture.transport.read { $0.calls }
        let childPermission = try #require(calls.firstIndex(of: "permissions:ses_child"))
        let firstMessage = try #require(calls.firstIndex(where: { $0.hasPrefix("messages:") }))
        #expect(childPermission < firstMessage)
    }

    @Test func reconnectHydratesUnselectedChildInOtherDirectory() async throws {
        let fixture = ClientFixture()
        _ = try await fixture.attachAndStart()
        fixture.transport.mutate {
            $0.familyByRoot[root.rawValue] = [
                .init(id: root.rawValue), .init(id: child.rawValue, parentID: root.rawValue)
            ]
            $0.permissionsBySession[child.rawValue] = [
                .init(id: "per_child", sessionID: child, title: "bash", body: "ls", allowAlways: false)
            ]
            $0.formsBySession[child.rawValue] = [supportedForm(id: "frm_child", owner: .session(child))]
            $0.contexts[child.rawValue] = .init(
                location: .init(owner: .session(child), directory: "/other-directory"),
                revertMessageID: nil
            )
        }
        fixture.endEventStream()
        #expect(await fixture.waitForEventStream(2))
        // Hydration replay may publish the requests before the reconnect context and
        // window barrier closes; only the final barrier report is authoritative.
        #expect(await fixture.waitUntil {
            fixture.lastReport()?.requests.count == 2 && fixture.lastReport()?.complete == true
        })
        let report = try #require(fixture.lastReport())
        #expect(report.complete)
        #expect(report.outcome == nil)
        #expect(report.tabAttention?.requests.allSatisfy { $0.rootSessionID == root.rawValue } == true)
        #expect(report.requests.allSatisfy { $0.sessionID == child.rawValue })
    }

    @Test func reconnectChildKeepsStagedRevertAndOwnOptions() async throws {
        let rootDirectory = "/root-options"
        let childDirectory = "/child-options"
        let boundary = "msg_child_boundary"
        let fixture = ClientFixture()
        fixture.transport.mutate {
            $0.familyByRoot[root.rawValue] = [
                .init(id: root.rawValue), .init(id: child.rawValue, parentID: root.rawValue)
            ]
            $0.contexts[root.rawValue] = .init(
                location: .init(owner: .session(root), directory: rootDirectory),
                revertMessageID: nil
            )
            $0.contexts[child.rawValue] = .init(
                location: .init(owner: .session(child), directory: childDirectory),
                revertMessageID: nil
            )
            $0.agentOptions[rootDirectory] = [.init(name: "root-agent")]
            $0.modelOptions[rootDirectory] = [
                .init(providerID: "p", providerName: "p", id: "root-model", name: "Root", variants: ["root"])
            ]
            $0.commandOptions[rootDirectory] = [.init(name: "root-command")]
            $0.agentOptions[childDirectory] = [.init(name: "child-agent")]
            $0.modelOptions[childDirectory] = [
                .init(providerID: "p", providerName: "p", id: "child-model", name: "Child", variants: ["child"])
            ]
            $0.commandOptions[childDirectory] = [.init(name: "child-command")]
            $0.recentPages = [
                page([user("msg_root", "root")]),
                page([
                    user("msg_child_keep", "keep"),
                    assistant(boundary, ["reverted answer"]),
                    user("msg_child_after", "after")
                ])
            ]
        }
        let (probe, attachment) = try await fixture.attachProbeAndStart()
        _ = await probe.state { $0.sessionID == root && $0.messages.first?.id == "msg_root" }
        try await fixture.client.perform(
            .showSession(child), requestSequence: 1, attachmentID: attachment.id
        )
        let childState = await probe.state {
            $0.sessionID == child
                && $0.location?.directory == childDirectory
                && $0.messages.count == 3
        }
        #expect(childState?.options.agents.map(\.name) == ["child-agent"])
        #expect(childState?.options.models.map(\.id) == ["child-model"])
        #expect(childState?.options.commands.map(\.name) == ["child-command"])

        // Stage the revert while the current child context reports it, so the
        // context read followed by the event cannot clear the fence.
        fixture.transport.mutate {
            $0.contexts[child.rawValue] = .init(
                location: .init(owner: .session(child), directory: childDirectory),
                revertMessageID: boundary
            )
        }
        fixture.emit(revertStagedEvent(
            "evt_child_revert", messageID: boundary, sessionID: child.rawValue
        ))
        let fenced = await probe.state {
            $0.sessionID == child
                && $0.revertedAt == boundary
                && $0.messages.map(\.id) == ["msg_child_keep"]
        }
        #expect(fenced != nil)
        #expect(fenced?.replyText(through: nil) == nil)

        let gate = ConversationFakeTransport.Gate()
        fixture.transport.mutate {
            $0.contextGates[child.rawValue] = gate
            $0.recentPages = [page([
                user("msg_child_keep", "keep"),
                assistant(boundary, ["reverted answer"]),
                user("msg_child_after", "after")
            ])]
        }
        let rootContextCalls = fixture.transport.read { state in
            state.calls.filter { $0 == "context:ses_root" }.count
        }
        let childContextCalls = fixture.transport.read { state in
            state.calls.filter { $0 == "context:ses_child" }.count
        }
        fixture.endEventStream()
        #expect(await fixture.waitForEventStream(2))
        #expect(await fixture.waitUntil {
            fixture.transport.read { state in
                state.calls.filter { $0 == "context:ses_child" }.count > childContextCalls
            }
        })
        // The fake captured the typed child context before its gate. A later
        // mock mutation to a nil revert cannot change that in-flight response.
        fixture.transport.mutate {
            $0.contexts[child.rawValue] = .init(
                location: .init(owner: .session(child), directory: childDirectory),
                revertMessageID: nil
            )
        }
        gate.openGate()
        let reconnected = await probe.state {
            $0.sessionID == child
                && $0.location?.directory == childDirectory
                && $0.revertedAt == boundary
                && $0.messages.map(\.id) == ["msg_child_keep"]
                && $0.options.agents.map(\.name) == ["child-agent"]
        }
        #expect(reconnected != nil)
        #expect(reconnected?.replyText(through: nil) == nil)
        #expect(reconnected?.options.models.map(\.id) == ["child-model"])
        #expect(reconnected?.options.commands.map(\.name) == ["child-command"])
        #expect(reconnected?.parent == root)
        #expect(fixture.transport.read { state in
            state.calls.filter { $0 == "context:ses_root" }.count
        } == rootContextCalls)
        #expect(try await fixture.client.findFiles(query: "child-search") == [])
        #expect(fixture.transport.read {
            $0.calls.contains("findFiles:\(childDirectory):child-search")
        })
        #expect(!fixture.transport.read {
            $0.calls.contains("findFiles:\(rootDirectory):child-search")
        })
        await fixture.client.stop()
    }

    @Test func familyRequestHydrationWorksDetachedAndAcrossSelectionChanges() async throws {
        let fixture = ClientFixture()
        fixture.transport.mutate {
            $0.familyByRoot[root.rawValue] = [
                .init(id: root.rawValue), .init(id: child.rawValue, parentID: root.rawValue)
            ]
            $0.permissionsBySession[child.rawValue] = [
                .init(id: "per_child", sessionID: child, title: "bash", body: "ls", allowAlways: true)
            ]
        }
        try await fixture.client.start(tabs: [root, other], selected: root)
        #expect(await fixture.waitUntil { fixture.lastReport()?.requests.count == 1 })
        try await fixture.client.perform(.select(other))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(fixture.lastReport()?.tabAttention?.requests.first?.sessionID == child.rawValue)
    }

    @Test func cancelledQueuedTabMutationDoesNotChangeTabs() async throws {
        let fixture = ClientFixture()
        _ = try await fixture.attachAndStart(tabs: [root, other], selected: root)
        let gate = ConversationFakeTransport.Gate()
        let operation = Task {
            await gate.wait()
            try await fixture.client.perform(.new)
        }
        operation.cancel()
        gate.openGate()
        await #expect(throws: CancellationError.self) {
            try await operation.value
        }
        let tabs = await fixture.client.tabs()
        #expect(tabs.list == [root, other])
        #expect(tabs.selected == root)
        await fixture.client.stop()
    }

    @Test func focusAttentionNavigatesExactOwnerAndRejectsStaleKeys() async throws {
        let fixture = ClientFixture()
        fixture.transport.mutate {
            $0.familyByRoot[root.rawValue] = [.init(id: root.rawValue)]
            $0.familyByRoot[other.rawValue] = [
                .init(id: other.rawValue), .init(id: child.rawValue, parentID: other.rawValue)
            ]
        }
        let (probe, _) = try await fixture.attachProbeAndStart(tabs: [root, other], selected: root)
        fixture.emit(permissionEvent("evt_attention_root", requestID: "per_root", sessionID: root.rawValue))
        fixture.emit(permissionEvent("evt_attention_other", requestID: "per_other", sessionID: other.rawValue))
        fixture.emit(permissionEvent("evt_attention_child", requestID: "per_child", sessionID: child.rawValue))
        #expect(await fixture.waitUntil {
            let ids = fixture.lastReport()?.tabAttention?.requests.map(\.id) ?? []
            return ids.contains("per_root") && ids.contains("per_other") && ids.contains("per_child")
        })
        let first = try #require(fixture.lastReport())
        let firstScope = try #require(first.tabAttention?.scopeGeneration)
        try await fixture.client.perform(.focusAttention(.init(
            bridgeID: first.bridgeID, scopeGeneration: firstScope,
            key: .init(bridgeID: first.bridgeID, kind: .permission, requestID: "per_other",
                       sessionID: other)
        )))
        let otherState = await probe.state(timeout: .milliseconds(500)) { $0.sessionID == other }
        #expect(otherState != nil)
        #expect(await fixture.client.tabs().selected == other)

        let second = try #require(fixture.lastReport())
        let secondScope = try #require(second.tabAttention?.scopeGeneration)
        try await fixture.client.perform(.focusAttention(.init(
            bridgeID: second.bridgeID, scopeGeneration: secondScope,
            key: .init(bridgeID: second.bridgeID, kind: .permission, requestID: "per_child",
                       sessionID: child)
        )))
        let childState = await probe.state(timeout: .milliseconds(500)) {
            $0.sessionID == child && $0.parent == other
        }
        #expect(childState != nil)

        let before = await fixture.client.tabs()
        do {
            try await fixture.client.perform(.focusAttention(.init(
                bridgeID: second.bridgeID, scopeGeneration: secondScope,
                key: .init(bridgeID: second.bridgeID, kind: .permission, requestID: "per_missing",
                           sessionID: other)
            )))
            Issue.record("A missing attention key must not navigate")
        } catch {
            #expect((error as? OpenCodeTabError)?.rawValue == "staleTarget")
        }
        do {
            try await fixture.client.perform(.focusAttention(.init(
                bridgeID: second.bridgeID, scopeGeneration: secondScope,
                key: .init(bridgeID: second.bridgeID, kind: .permission, requestID: "per_child",
                           sessionID: other)
            )))
            Issue.record("A cross-session attention key must not navigate")
        } catch {
            #expect((error as? OpenCodeTabError)?.rawValue == "staleTarget")
        }
        let after = await fixture.client.tabs()
        #expect(after.list == before.list)
        #expect(after.selected == before.selected)
        await fixture.client.stop()
    }

    @Test func failedMemberReadKeepsMonitoringIncompleteAndPendingEvidence() async throws {
        let fixture = ClientFixture()
        fixture.transport.mutate {
            $0.permissionsBySession[root.rawValue] = [
                .init(id: "per_root", sessionID: root, title: "bash", body: "ls", allowAlways: true)
            ]
        }
        _ = try await fixture.attachAndStart()
        #expect(await fixture.waitUntil { fixture.lastReport()?.requests.count == 1 })
        fixture.transport.mutate {
            $0.familyByRoot[root.rawValue] = [
                .init(id: root.rawValue), .init(id: child.rawValue, parentID: root.rawValue)
            ]
            $0.errors["permissions:ses_child"] = OpenCodeV2TransportError.httpStatus(500)
        }
        fixture.endEventStream()
        #expect(await fixture.waitForEventStream(2))
        #expect(await fixture.waitUntil { fixture.lastReport()?.complete == false })
        let report = try #require(fixture.lastReport())
        #expect(report.requests.contains { $0.id == "per_root" })
    }

    @Test func mismatchedRequestOwnerIsNotReattributed() async throws {
        let fixture = ClientFixture()
        fixture.transport.mutate {
            $0.familyByRoot[root.rawValue] = [
                .init(id: root.rawValue), .init(id: child.rawValue, parentID: root.rawValue)
            ]
            $0.permissionsBySession[root.rawValue] = [
                .init(id: "per_wrong", sessionID: child, title: "bash", body: "ls", allowAlways: true)
            ]
            $0.formsBySession[root.rawValue] = [
                supportedForm(id: "frm_wrong", owner: .session(child))
            ]
        }
        _ = try await fixture.attachAndStart()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(fixture.lastReport()?.requests.isEmpty == true)
    }

    @Test func bufferedReplyAfterMemberReadClearsPendingRequest() async throws {
        let fixture = ClientFixture()
        let gate = ConversationFakeTransport.Gate()
        let form = supportedForm(id: "frm_1")
        fixture.transport.mutate {
            $0.permissionsGates[root.rawValue] = gate
            $0.permissionsBySession[root.rawValue] = [
                .init(id: "per_1", sessionID: root, title: "bash", body: "ls", allowAlways: true)
            ]
            $0.formsBySession[root.rawValue] = [form]
        }
        let start = Task { try await fixture.client.start(tabs: [root, other], selected: root) }
        #expect(await fixture.waitForCall("permissions:ses_root"))
        fixture.emit(permissionEvent("evt_asked_during_hydration"))
        fixture.emit(permissionReplyEvent("evt_replied_during_hydration"))
        fixture.emit(formCreatedEvent(form))
        fixture.emit(formReplyEvent(form))
        gate.openGate()
        try await start.value
        #expect(await fixture.waitUntil { fixture.lastReport()?.requests.isEmpty == true })
        #expect(fixture.lastReport()?.requests.isEmpty == true)
        #expect(fixture.lastReport()?.tabAttention?.requests.isEmpty == true)
        #expect(fixture.lastReport()?.nativeTabs?.tabs.first?.attention == false)
        #expect(fixture.lastReport()?.activity == .idle)

        // Seeding an attachment after the read commit and buffered replay must
        // not resurrect either answered request in the composer.
        let attachment = await fixture.client.attach()
        let probe = ConversationProbe(attachment)
        let initial = await probe.state {
            $0.sessionID == root && $0.bottom.permission == nil && $0.bottom.form == nil
        }
        #expect(initial != nil)
        try await fixture.client.perform(.select(other))
        _ = await probe.state { $0.sessionID == other }
        try await fixture.client.perform(.select(root))
        let restored = await probe.state {
            $0.sessionID == root && $0.bottom.permission == nil && $0.bottom.form == nil
        }
        #expect(restored != nil)
        #expect(restored?.bottom.permission == nil)
        #expect(restored?.bottom.form == nil)
        #expect(fixture.lastReport()?.requests.isEmpty == true)
        #expect(fixture.transport.read { $0.calls.contains("permissions:ses_root") })
        #expect(fixture.transport.read { $0.calls.contains("forms:ses_root") })
        await fixture.client.stop()
    }


    // MARK: - Forms and permission ownership

    @Test func unsupportedOrGlobalFormCannotSubmitOrCancel() async throws {
        let fixture = ClientFixture()
        let (probe, attachment) = try await fixture.attachProbeAndStart()
        let unsupported = unsupportedForm()
        fixture.emit(formCreatedEvent(unsupported))
        _ = await probe.state { $0.bottom.form?.id == unsupported.id }
        for action in [
            OpenCodeConversationAction.replyForm(id: unsupported.id, values: ["name": .text("x")]),
            OpenCodeConversationAction.cancelForm(id: unsupported.id)
        ] {
            do {
                try await fixture.client.perform(
                    action, requestSequence: UInt64.random(in: 1...1000),
                    attachmentID: attachment.id
                )
                Issue.record("unsupported form action unexpectedly succeeded")
            } catch {}
        }
        #expect(probe.latestState?.bottom.form?.id == unsupported.id)
        #expect(!fixture.transport.read { $0.calls.contains { $0.hasPrefix("perform:replyForm") || $0.hasPrefix("perform:cancelForm") } })

        let global = unsupportedForm(id: "frm_global", owner: .global)
        fixture.emit(formCreatedEvent(global))
        _ = await probe.state { $0.bottom.form?.id == "frm_global" }
        do {
            try await fixture.client.perform(
                .cancelForm(id: global.id), requestSequence: 999,
                attachmentID: attachment.id
            )
            Issue.record("global form cancel unexpectedly succeeded")
        } catch {}
        #expect(probe.latestState?.bottom.form?.id == "frm_global")
    }

    @Test func wrongOwnerFormReplyRejected() async throws {
        let fixture = ClientFixture()
        let (_, attachment) = try await fixture.attachProbeAndStart()
        fixture.emit(formCreatedEvent(supportedForm(id: "frm_child", owner: .session(child))))
        try? await Task.sleep(for: .milliseconds(50))
        do {
            try await fixture.client.perform(
                .replyForm(id: "frm_child", values: ["name": .text("x")]),
                requestSequence: 1, attachmentID: attachment.id
            )
            Issue.record("wrong-owner reply unexpectedly succeeded")
        } catch {}
        #expect(!fixture.transport.read { $0.calls.contains { $0 == "perform:replyForm" } })
    }

    // MARK: - Transcript recovery

    @Test func executionEndRereadsFooterBoundaryWithoutInventingOne() async throws {
        let fixture = ClientFixture()
        fixture.transport.mutate {
            $0.recentPages = [page([user("msg_u", "question"), assistant("msg_a", ["answer"])])]
        }
        let probe = try await fixture.attachAndStart()
        _ = await probe.state { $0.messages.count == 2 }
        #expect(probe.latestState?.replyFooters.isEmpty == true)
        fixture.transport.mutate {
            $0.recentPages.append(page([
                user("msg_u", "question"),
                assistant("msg_a", ["answer"]),
                idle("msg_idle")
            ]))
        }
        fixture.emit(executionEvent("evt_start", .started))
        fixture.emit(executionEvent("evt_end", .succeeded))
        let state = await probe.state { !$0.replyFooters.isEmpty }
        #expect(state?.replyFooters.first?.boundaryMessageID == "msg_idle")
        #expect(state?.replyFooters.first?.lastEntryID == "msg_a:0")
        #expect(fixture.lastReport()?.outcome?.status == .completed)
    }

    @Test func endedTextRecoveredByWholeMessageReadWithoutReplayingDelta() async throws {
        let fixture = ClientFixture()
        fixture.transport.mutate {
            $0.recentPages = [page([user("msg_u", "q"), assistant("msg_a", ["old"])])]
            $0.messageResponses["msg_a"] = assistant("msg_a", ["final"])
        }
        let probe = try await fixture.attachAndStart()
        _ = await probe.state { $0.messages.count == 2 }
        fixture.emit(textEndedEvent("evt_end_text", text: "final"))
        let state = await probe.state { $0.replyText(through: nil) == "final" }
        #expect(state?.entries.compactMap { entry -> String? in
            if case .text(let text) = entry.kind { return text }
            return nil
        } == ["final"])
    }

    @Test func unfinishedTextRemainsAbsentAndHardKillNeverInventsRecoveryOrResult() async throws {
        let fixture = ClientFixture()
        fixture.transport.mutate {
            $0.recentPages = [page([user("msg_u", "q"), assistant("msg_a", [])])]
        }
        let probe = try await fixture.attachAndStart()
        _ = await probe.state { $0.messages.count == 2 }
        fixture.emit(textDeltaEvent("evt_unfinished", delta: "partial"))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(probe.latestState?.entries.contains { entry in
            if case .text = entry.kind { return true }
            return false
        } == false)
        fixture.transport.mutate { $0.errors["info"] = OpenCodeV2TransportError.httpStatus(500) }
        fixture.endEventStream()
        #expect(await fixture.waitUntil { fixture.losses.count == 1 })
        #expect(fixture.lastReport()?.outcome == nil)
        #expect(probe.latestState?.entries.contains { entry in
            if case .text = entry.kind { return true }
            return false
        } == false)
    }

    @Test func deltaAlreadyIncludedInReadIsNotAppendedAgain() async throws {
        let fixture = ClientFixture()
        fixture.transport.mutate {
            $0.recentPages = [page([user("msg_u", "q"), assistant("msg_a", ["final"])])]
            $0.messageResponses["msg_a"] = assistant("msg_a", ["final"])
        }
        let probe = try await fixture.attachAndStart()
        _ = await probe.state { $0.messages.count == 2 }
        fixture.emit(textDeltaEvent("evt_delta_same"))
        #expect(await fixture.waitForMessageReads(1))
        let state = await probe.state { $0.entries.count == 2 }
        #expect(state?.replyText(through: nil) == "final")
        #expect(state?.entries.compactMap { entry -> String? in
            if case .text(let text) = entry.kind { return text }
            return nil
        } == ["final"])
    }

    @Test func endedDuringHydrationLeavesDirtyForBoundedFollowup() async throws {
        let fixture = ClientFixture()
        let gate = ConversationFakeTransport.Gate()
        fixture.transport.mutate {
            $0.recentPages = [
                page([user("msg_u", "q")]),
                page([user("msg_u", "q"), assistant("msg_a", ["ended"])])
            ]
            $0.nextRecentGate = gate
        }
        let probe = ConversationProbe(await fixture.client.attach())
        let start = Task { try await fixture.client.start(tabs: [root], selected: root) }
        #expect(await fixture.waitForRecentReads(1))
        let beforeEvent = probe.updateCount
        fixture.emit(textEndedEvent("evt_ended_hydration", text: "ended"))
        #expect(await probe.waitForUpdateCount(above: beforeEvent))
        gate.openGate()
        try await start.value
        let state = await probe.state { $0.replyText(through: nil) == "ended" }
        #expect(state != nil)
        #expect(fixture.transport.read { $0.recentReads } == 2)
    }

    @Test func missedStartAndRetryOrdinalResetUseWholeMessageRead() async throws {
        let fixture = ClientFixture()
        fixture.transport.mutate {
            $0.recentPages = [page([user("msg_u", "q"), assistant("msg_a", ["base"])])]
            $0.messageResponses["msg_a"] = assistant("msg_a", ["retried"])
        }
        let probe = try await fixture.attachAndStart()
        _ = await probe.state { $0.messages.count == 2 }
        fixture.emit(retryEvent("evt_retry", attempt: 1))
        #expect(await fixture.waitForMessageReads(1))
        let first = await probe.state { $0.replyText(through: nil) == "retried" }
        #expect(first != nil)
        fixture.transport.mutate { $0.messageResponses["msg_a"] = assistant("msg_a", ["retried twice"]) }
        fixture.emit(textDeltaEvent("evt_ordinal_zero", delta: "raw"))
        #expect(await fixture.waitForMessageReads(2))
        let second = await probe.state { $0.replyText(through: nil) == "retried twice" }
        #expect(second != nil)
    }

    @Test func duplicateInvalidationsCoalesceWithOneReadInFlight() async throws {
        let fixture = ClientFixture()
        let gate = ConversationFakeTransport.Gate()
        fixture.transport.mutate {
            $0.recentPages = [page([user("msg_u", "q"), assistant("msg_a", ["base"])])]
            $0.messageResponses["msg_a"] = assistant("msg_a", ["final"])
            $0.messageGates["msg_a"] = gate
        }
        let probe = try await fixture.attachAndStart()
        _ = await probe.state { $0.messages.count == 2 }
        fixture.emit(textDeltaEvent("evt_one"))
        fixture.emit(textDeltaEvent("evt_two"))
        fixture.emit(textDeltaEvent("evt_three"))
        #expect(await fixture.waitForMessageReads(1))
        try? await Task.sleep(for: .milliseconds(20))
        #expect(fixture.transport.read { $0.maxInFlightReads } == 1)
        gate.openGate()
        let state = await probe.state { $0.replyText(through: nil) == "final" }
        #expect(state != nil)
        #expect(fixture.transport.read { $0.maxInFlightReads } == 1)
    }

    @Test func mutationsDuringFollowupWaitForNextConcreteTrigger() async throws {
        let fixture = ClientFixture()
        let firstGate = ConversationFakeTransport.Gate()
        let followGate = ConversationFakeTransport.Gate()
        fixture.transport.mutate {
            $0.recentPages = [page([user("msg_u", "q"), assistant("msg_a", ["base"])])]
            $0.messageResponses["msg_a"] = assistant("msg_a", ["first"])
            $0.messageGates["msg_a"] = firstGate
            $0.messageReadGates[2] = followGate
        }
        let probe = try await fixture.attachAndStart()
        _ = await probe.state { $0.messages.count == 2 }
        fixture.emit(textDeltaEvent("evt_read"))
        #expect(await fixture.waitForMessageReads(1))
        let beforeDuring = probe.updateCount
        fixture.emit(textDeltaEvent("evt_during_read"))
        #expect(await probe.waitForUpdateCount(above: beforeDuring))
        fixture.transport.mutate { $0.messageResponses["msg_a"] = assistant("msg_a", ["second"]) }
        firstGate.openGate()
        #expect(await fixture.waitForMessageReads(2))
        let beforeFollowUp = probe.updateCount
        fixture.emit(textDeltaEvent("evt_during_followup"))
        #expect(await probe.waitForUpdateCount(above: beforeFollowUp))
        followGate.openGate()
        let state = await probe.state { $0.replyText(through: nil) == "second" }
        #expect(state?.syncReasons.contains(.recovering) == true)
        #expect(fixture.transport.read { $0.messageReads } == 2)
    }

    @Test func failedOrStalledReadKeepsBoundedDirtyEvidenceAndOtherOperationsLive() async throws {
        let fixture = ClientFixture()
        fixture.transport.mutate {
            $0.recentPages = [page([user("msg_u", "q"), assistant("msg_a", ["base"])])]
            $0.errors["message:msg_a"] = OpenCodeV2TransportError.httpStatus(500)
        }
        let probe = try await fixture.attachAndStart()
        _ = await probe.state { $0.messages.count == 2 }
        fixture.emit(textDeltaEvent("evt_failed"))
        #expect(await fixture.waitForMessageReads(1))
        let failed = await probe.state { $0.syncReasons.contains(.readFailed) }
        #expect(failed?.replyText(through: nil) == "base")

        fixture.transport.mutate {
            $0.errors["message:msg_a"] = nil
            $0.messageGates["msg_a"] = ConversationFakeTransport.Gate()
        }
        fixture.emit(textDeltaEvent("evt_stalled"))
        #expect(await fixture.waitForMessageReads(2))
        let tabs = await fixture.client.tabs()
        #expect(tabs.list == [root])
        await fixture.client.stop()
    }

    @Test func staleSelectionSubscriptionResidencyAndRevertTicketsCannotReviveRows() async throws {
        let fixture = ClientFixture()
        let gate = ConversationFakeTransport.Gate()
        fixture.transport.mutate {
            $0.recentPages = [
                page([user("msg_root", "root"), assistant("msg_a", ["root answer"])]),
                page([user("msg_other", "other")])
            ]
            $0.messageResponses["msg_a"] = assistant("msg_a", ["late response"])
            $0.messageGates["msg_a"] = gate
        }
        let (probe, attachment) = try await fixture.attachProbeAndStart(tabs: [root, other], selected: root)
        _ = await probe.state { $0.messages.count == 2 }
        fixture.emit(textDeltaEvent("evt_late"))
        #expect(await fixture.waitForMessageReads(1))
        try await fixture.client.perform(.select(other))
        gate.openGate()
        let state = await probe.state { $0.sessionID == other && $0.messages.first?.id == "msg_other" }
        #expect(state != nil)
        #expect(state?.messages.allSatisfy { $0.id != "msg_a" } == true)
    }

    @Test func oversizeOmissionDoesNotLoopOnPartEventsOrReadCompletion() async throws {
        let huge = String(repeating: "x", count: (16 << 20) + 1)
        let fixture = ClientFixture()
        fixture.transport.mutate {
            $0.recentPages = [page([user("msg_u", "q"), assistant("msg_huge", [huge])])]
        }
        let probe = try await fixture.attachAndStart()
        let state = await probe.state { $0.syncReasons.contains(.locallyOmitted) }
        #expect(state?.entries.contains { entry in
            entry.messageID == "msg_huge"
        } == false)
        #expect(state?.messages.contains { $0.id == "msg_huge" } == true)
        fixture.emit(textDeltaEvent("evt_huge_part", messageID: "msg_huge"))
        try? await Task.sleep(for: .milliseconds(100))
        #expect(fixture.transport.read { $0.messageReads } == 0)
        #expect(fixture.transport.read { $0.recentReads } == 1)
    }

    @Test func wholeMessageReplacementPreservesNeighboursCopyAndFooters() async throws {
        let fixture = ClientFixture()
        fixture.transport.mutate {
            $0.recentPages = [page([
                user("msg_u", "question", created: 1),
                assistant("msg_a", ["first answer"], created: 2, completed: 3),
                idle("msg_idle", created: 4),
                user("msg_u2", "next", created: 5),
                assistant("msg_b", ["second answer"], created: 6)
            ], next: nil)]
            $0.messageResponses["msg_a"] = assistant(
                "msg_a", ["replaced answer"], created: 2, completed: 3
            )
        }
        let probe = try await fixture.attachAndStart()
        _ = await probe.state { $0.replyFooters.count == 1 }
        let before = try #require(probe.latestState)
        fixture.emit(textDeltaEvent("evt_replace"))
        let state = await probe.state { $0.replyText(through: "msg_a") == "replaced answer" }
        #expect(state?.messages.map(\.id) == before.messages.map(\.id))
        #expect(state?.replyFooters == before.replyFooters)
        #expect(state?.entries.contains { $0.id == "msg_b:0" } == true)
    }

    @Test func recoveryAndCompletionPresentationNeverBecomeStatusEvidence() async throws {
        let fixture = ClientFixture()
        fixture.transport.mutate {
            $0.recentPages = [page([
                user("msg_u", "q"), assistant("msg_a", ["answer"]), idle("msg_idle")
            ])]
        }
        let probe = try await fixture.attachAndStart()
        _ = await probe.state { !$0.replyFooters.isEmpty }
        #expect(fixture.reports.all.allSatisfy { $0.outcome == nil })
        #expect(fixture.lastReport()?.requests.isEmpty == true)
    }

    // MARK: - Explicit Refresh

    @Test func finalMutationDuringFollowupThenExplicitRefreshRecoversWithoutNewEvent() async throws {
        let fixture = ClientFixture()
        let firstGate = ConversationFakeTransport.Gate()
        let followGate = ConversationFakeTransport.Gate()
        fixture.transport.mutate {
            $0.recentPages = [
                page([user("msg_u", "q"), assistant("msg_a", ["base"])]),
                page([user("msg_u", "q")])
            ]
            $0.messageResponses["msg_a"] = assistant("msg_a", ["first"])
            $0.messageGates["msg_a"] = firstGate
            $0.messageReadGates[2] = followGate
        }
        let (probe, attachment) = try await fixture.attachProbeAndStart()
        _ = await probe.state { $0.messages.count == 2 }
        fixture.emit(textDeltaEvent("evt_first"))
        #expect(await fixture.waitForMessageReads(1))
        let beforeSecond = probe.updateCount
        fixture.emit(textDeltaEvent("evt_second"))
        #expect(await probe.waitForUpdateCount(above: beforeSecond))
        fixture.transport.mutate { $0.messageResponses["msg_a"] = assistant("msg_a", ["second"]) }
        firstGate.openGate()
        #expect(await fixture.waitForMessageReads(2))
        let beforeThird = probe.updateCount
        fixture.emit(textDeltaEvent("evt_third"))
        #expect(await probe.waitForUpdateCount(above: beforeThird))
        followGate.openGate()
        let second = await probe.state { $0.replyText(through: nil) == "second" }
        #expect(second?.syncReasons.contains(.recovering) == true)
        #expect(fixture.transport.read { $0.messageReads } == 2)

        let generation = try #require(probe.latestState?.selectionGeneration)
        fixture.transport.mutate { $0.messageResponses["msg_a"] = assistant("msg_a", ["refreshed"]) }
        try await fixture.client.perform(
            .refresh(sessionID: root, selectionGeneration: generation),
            requestSequence: 10, attachmentID: attachment.id
        )
        let final = await probe.state { $0.replyText(through: nil) == "refreshed" }
        #expect(final != nil)
        #expect(fixture.transport.read { $0.messageReads } == 3)
    }

    @Test func failedReadThenExplicitRefreshRetriesAndPreservesEvidenceUntilSuccess() async throws {
        let fixture = ClientFixture()
        fixture.transport.mutate {
            $0.recentPages = [
                page([user("msg_u", "q"), assistant("msg_a", ["base"])]),
                page([user("msg_u", "q")])
            ]
            $0.errors["message:msg_a"] = OpenCodeV2TransportError.httpStatus(500)
        }
        let (probe, attachment) = try await fixture.attachProbeAndStart()
        _ = await probe.state { $0.messages.count == 2 }
        fixture.emit(textDeltaEvent("evt_fail"))
        _ = await probe.state { $0.syncReasons.contains(.readFailed) }
        #expect(probe.latestState?.replyText(through: nil) == "base")
        fixture.transport.mutate {
            $0.errors["message:msg_a"] = nil
            $0.messageResponses["msg_a"] = assistant("msg_a", ["refreshed"])
        }
        let generation = try #require(probe.latestState?.selectionGeneration)
        try await fixture.client.perform(
            .refresh(sessionID: root, selectionGeneration: generation),
            requestSequence: 2, attachmentID: attachment.id
        )
        let state = await probe.state { $0.replyText(through: nil) == "refreshed" }
        #expect(state?.syncReasons.contains(.readFailed) == false)
    }

    @Test func refreshClicksCoalesceAndNeverInterruptOrReachProviderPerform() async throws {
        let fixture = ClientFixture()
        let gate = ConversationFakeTransport.Gate()
        fixture.transport.mutate {
            $0.recentPages = [page([user("msg_u", "q"), assistant("msg_a", ["base"])])]
        }
        let (probe, attachment) = try await fixture.attachProbeAndStart()
        _ = await probe.state { $0.messages.count == 2 }
        fixture.transport.mutate { $0.contextGates[root.rawValue] = gate }
        let generation = try #require(probe.latestState?.selectionGeneration)
        let action = OpenCodeConversationAction.refresh(
            sessionID: root, selectionGeneration: generation
        )
        try await fixture.client.perform(action, requestSequence: 1, attachmentID: attachment.id)
        try await fixture.client.perform(action, requestSequence: 2, attachmentID: attachment.id)
        gate.openGate()
        try? await Task.sleep(for: .milliseconds(100))
        #expect(fixture.transport.read { state in
            !state.calls.contains { $0.hasPrefix("perform:interrupt") || $0.hasPrefix("perform:send") }
        })
        let reads = fixture.transport.read { $0.recentReads }
        #expect(reads <= 3)
    }

    @Test func refreshRejectsStaleSelectionAndFencesReconnectResponses() async throws {
        let fixture = ClientFixture()
        fixture.transport.mutate {
            $0.recentPages = [page([user("msg_u", "base")]),
                              page([user("msg_u", "after reconnect")])]
        }
        let (probe, attachment) = try await fixture.attachProbeAndStart()
        _ = await probe.state { $0.messages.count == 1 }
        do {
            try await fixture.client.perform(
                .refresh(sessionID: other, selectionGeneration: 1),
                requestSequence: 1, attachmentID: attachment.id
            )
            Issue.record("stale refresh unexpectedly succeeded")
        } catch {}
        fixture.endEventStream()
        #expect(await fixture.waitForEventStream(2))
        let state = await probe.state { state in
            state.entries.first.map {
                if case .user(let text, _) = $0.kind { return text == "after reconnect" }
                return false
            } == true
        }
        #expect(state != nil)
    }

    // MARK: - Discovery, revert and history

    @Test func actualDiscoveryEnvelopesLoadNewRowsAndSeparateIdleFooter() async throws {
        let fixture = ClientFixture()
        fixture.transport.mutate {
            $0.recentPages = [
                page([user("msg_u", "q")]),
                page([user("msg_u", "q"), assistant("msg_a", ["answer"]), idle("msg_idle")])
            ]
        }
        let probe = try await fixture.attachAndStart()
        _ = await probe.state { $0.messages.count == 1 }
        fixture.emit(executionEvent("evt_exec_start", .started))
        fixture.emit(executionEvent("evt_exec_done", .succeeded))
        let state = await probe.state { !$0.replyFooters.isEmpty }
        #expect(state?.messages.map(\.id) == ["msg_u", "msg_a", "msg_idle"])
        #expect(state?.replyFooters.count == 1)
        #expect(state?.bottom.running == false)
    }

    @Test func freshPostEvictionWindowCannotReadmitHistoryWithoutOrderProof() async throws {
        let messages = (1...305).map { user("msg_\($0)", "message \($0)", created: Double($0)) }
        let fixture = ClientFixture()
        fixture.transport.mutate {
            $0.recentPages = [page(messages, next: "older")]
        }
        let probe = try await fixture.attachAndStart()
        _ = await probe.state { $0.messages.count == 300 }
        fixture.transport.mutate {
            $0.recentPages.append(page(Array(messages.prefix(5)), next: nil))
        }
        fixture.emit(executionEvent("evt_evicted", .succeeded))
        let state = await probe.state { $0.syncReasons.contains(.recovering) }
        #expect(state?.messages.first?.id == "msg_6")
        #expect(state?.messages.contains { $0.id == "msg_1" } == false)
    }

    @Test func nonresidentRevertBoundaryFailsClosedUntilVerifiedOrCurrentContextClearsIt() async throws {
        let fixture = ClientFixture()
        fixture.transport.mutate {
            $0.contexts[root.rawValue] = .init(
                location: .init(owner: .session(root), directory: "/fixture/ses_root"),
                revertMessageID: "msg_boundary"
            )
            $0.recentPages = [
                page([user("msg_u", "recent")]),
                page([user("msg_u", "restored"), assistant("msg_a", ["answer"]), idle("msg_idle")])
            ]
        }
        let (probe, attachment) = try await fixture.attachProbeAndStart()
        let fenced = await probe.state { $0.syncReasons.contains(.recovering) }
        #expect(fenced?.messages.isEmpty == true)
        fixture.transport.mutate {
            $0.contexts[root.rawValue] = .init(
                location: .init(owner: .session(root), directory: "/fixture/ses_root"),
                revertMessageID: nil
            )
        }
        let generation = try #require(probe.latestState?.selectionGeneration)
        try await fixture.client.perform(
            .refresh(sessionID: root, selectionGeneration: generation),
            requestSequence: 1, attachmentID: attachment.id
        )
        let state = await probe.state { $0.messages.count == 3 }
        #expect(state?.messages.first?.id == "msg_u")
        #expect(state?.replyFooters.count == 1)
    }

    @Test func explicitHistoryUsesOneOpaqueCursorPageAndRejectsMissingAnchor() async throws {
        let fixture = ClientFixture()
        fixture.transport.mutate {
            $0.recentPages = [page([user("msg_recent", "recent")], next: "c1")]
            $0.olderPages["c1"] = page([user("msg_old", "older")], next: nil)
        }
        let probe = try await fixture.attachAndStart()
        let initial = await probe.state { $0.hasOlder }
        #expect(initial != nil)
        try await fixture.client.loadOlder(root)
        let older = await probe.state { $0.messages.count == 2 }
        #expect(older?.messages.map(\.id) == ["msg_old", "msg_recent"])
        do {
            try await fixture.client.loadOlder(root)
            Issue.record("second older read unexpectedly succeeded")
        } catch {}
        #expect(fixture.transport.read { $0.olderReads } == 1)
    }

    @Test func successfulTransportHydrationKeepsUnresolvedPresentationPending() async throws {
        let fixture = ClientFixture()
        fixture.transport.mutate {
            $0.recentPages = [page([user("msg_u", "base")])]
        }
        let probe = try await fixture.attachAndStart()
        _ = await probe.state { $0.messages.count == 1 }
        let firstFollowGate = ConversationFakeTransport.Gate()
        let followGate = ConversationFakeTransport.Gate()
        fixture.transport.mutate {
            $0.recentPages.append(page([user("msg_u", "base")]))
            $0.recentGates[2] = firstFollowGate
            $0.recentGates[3] = followGate
        }
        fixture.endEventStream()
        #expect(await fixture.waitForRecentReads(2))
        let beforeEvent = probe.updateCount
        fixture.emit(textDeltaEvent("evt_during_reconnect_window"))
        #expect(await probe.waitForUpdateCount(above: beforeEvent))
        firstFollowGate.openGate()
        let pending = await probe.state {
            $0.gap == false && $0.syncReasons.contains(.recovering)
        }
        #expect(pending != nil)
        followGate.openGate()
    }


    @Test func thousandsOfUpdatesHaveNoGlobalLatchOrFIFOReplayDuplication() async throws {
        let fixture = ClientFixture()
        let gate = ConversationFakeTransport.Gate()
        fixture.transport.mutate {
            $0.recentPages = [
                page([user("msg_u", "q"), assistant("msg_a", ["base"])]),
                page([
                    user("msg_u", "q"), assistant("msg_a", ["authoritative"]),
                    assistant("msg_b", ["healthy"])
                ])
            ]
            $0.messageResponses["msg_a"] = assistant("msg_a", ["authoritative"])
            $0.messageGates["msg_a"] = gate
        }
        let probe = try await fixture.attachAndStart()
        _ = await probe.state { $0.messages.count == 2 }
        for index in 0..<2_000 {
            fixture.emit(textDeltaEvent("evt_bulk_\(index)", delta: "x"))
        }
        #expect(await fixture.waitForMessageReads(1))
        gate.openGate()
        try? await Task.sleep(for: .milliseconds(100))
        let state = await probe.state { $0.replyText(through: nil) == "authoritative" }
        #expect(state?.entries.compactMap { entry -> String? in
            if case .text(let text) = entry.kind { return text }
            return nil
        } == ["authoritative"])
        #expect(fixture.transport.read { $0.maxInFlightReads } <= 1)
        #expect(await fixture.waitUntil {
            fixture.transport.read { $0.inFlightReads == 0 }
        })
        var lastReads = -1
        var stableSamples = 0
        while stableSamples < 10 {
            try? await Task.sleep(for: .milliseconds(10))
            let reads = fixture.transport.read { $0.messageReads }
            if reads == lastReads {
                stableSamples += 1
            } else {
                lastReads = reads
                stableSamples = 0
            }
        }

        fixture.emit(executionEvent("evt_new_row_start", .started))
        fixture.emit(executionEvent("evt_new_row_end", .succeeded))
        let healthy = await probe.state(timeout: .seconds(5)) {
            $0.messages.contains { $0.id == "msg_b" }
        }
        #expect(healthy?.entries.contains { $0.id == "msg_b:0" } == true)
    }


    @Test func initialHydrationPopulatesSelectedRequests() async throws {
        let fixture = ClientFixture()
        fixture.transport.mutate {
            $0.permissionsBySession[root.rawValue] = [
                .init(id: "per_hydrated", sessionID: root, title: "bash", body: "ls", allowAlways: true)
            ]
            $0.formsBySession[root.rawValue] = [supportedForm(id: "frm_hydrated")]
        }
        let probe = try await fixture.attachAndStart()
        let state = await probe.state {
            $0.bottom.permission?.id == "per_hydrated" && $0.bottom.form?.id == "frm_hydrated"
        }
        #expect(state != nil)
    }

    private func firstAttachmentID(_ fixture: ClientFixture) async -> UUID? {
        // The helper is only used where the fixture has one visible attachment; the
        // probe retained the stream, so attach a fresh controlling attachment for
        // action authorization.
        await fixture.client.attach().id
    }
}

// MARK: - Message helpers used by recovery tests

private func assistantTool(
    _ id: String,
    toolID: String,
    name: String,
    display: OpenCodeToolDisplay,
    state: OpenCodeToolSummary.State
) -> OpenCodeV2Message {
    assistant(
        id,
        tools: [.init(
            toolID: toolID, name: name, display: display,
            summary: name, state: state
        )]
    )
}

private func subagentTool(
    _ id: String,
    toolID: String,
    state: OpenCodeSubagentRow.State
) -> OpenCodeV2Message {
    OpenCodeV2Message(
        id: id,
        fact: .init(id: id, kind: .assistant, created: date(2)),
        parts: [.init(
            kind: .subagent(.init(
                toolID: toolID,
                sessionID: nil,
                agent: "build",
                description: "run",
                model: nil,
                continued: false,
                background: false,
                state: state
            )),
            created: date(2)
        )]
    )
}

private extension ConversationFakeTransport {
    var testState: State {
        read { $0 }
    }
}
