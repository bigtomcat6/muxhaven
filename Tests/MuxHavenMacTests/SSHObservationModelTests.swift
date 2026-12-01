#if os(macOS)
import Foundation
import Testing
import MuxHavenCore
@testable import MuxHavenMac

@MainActor struct SSHObservationModelTests {
    @Test func defaultHelperUsesProductHelpersDirectory() {
        #expect(SSHObservationModel().helper == "/Applications/MuxHaven.app/Contents/Helpers/muxhaven-observe")
    }

    private func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func serialPollRetainsStructuredStateButDisconnectMarksItStale() async throws {
        let client = ObservationTestTransport()
        let model = SSHObservationModel()
        model.connect(client, source: "test")
        defer { model.close() }
        try await wait { model.preview != nil }
        #expect(!model.isStale)
        #expect(model.sessions.count == 1)
        #expect(model.preview?.lines == ["synthetic Host viewport"])
        #expect(model.fetchedAt != nil && model.previewAt != nil)
        try await wait { model.problem != nil }
        #expect(model.isStale)
        #expect(model.sessions.first?.activity == nil)
        #expect(model.preview?.lines == ["synthetic Host viewport"])
        #expect(client.operations == ["hello", "list", "preview", "list"])
        #expect(client.closed)
    }

    @Test func closeRejectsLateRepliesAndReconnectionUsesNewGeneration() async throws {
        let old = ObservationTestTransport(holdHello: true)
        let next = ObservationTestTransport()
        let model = SSHObservationModel()
        model.connect(old, source: "old")
        try await wait { old.operations.count == 1 }
        model.connect(next, source: "new")
        defer { model.close() }
        try await wait { model.preview != nil }
        old.releaseHello()
        try await Task.sleep(for: .milliseconds(30))
        #expect(model.source == "new")
        #expect(model.hello?.hostID == next.hostID)
        #expect(old.closed)
        model.close()
        #expect(model.isStale && next.closed)
    }

    @Test func generationChangeDoesNotBecomeAResult() async throws {
        let client = ObservationTestTransport(wrongGeneration: true)
        let model = SSHObservationModel()
        model.connect(client, source: "test")
        defer { model.close() }
        try await wait { model.problem != nil }
        #expect(model.isStale && model.sessions.isEmpty)
        #expect(model.preview == nil)
    }

    @Test func incompatibleHandshakeDoesNotPollHost() async throws {
        let client = ObservationTestTransport(hostWireVersion: 2)
        let model = SSHObservationModel()
        model.connect(client, source: "test")
        defer { model.close() }
        try await wait { model.problem != nil }
        #expect(model.isStale && model.sessions.isEmpty)
        #expect(client.operations == ["hello"])
        #expect(client.closed)
    }

    @Test func historyOnlyCatalogueDoesNotAutomaticallyRequestAMissingScreen() async throws {
        let client = ObservationTestTransport(process: .exited(code: 0))
        let model = SSHObservationModel()
        model.connect(client, source: "test")
        defer { model.close() }
        try await wait { model.fetchedAt != nil }
        #expect(!model.isStale && model.problem == nil)
        #expect(model.selectedID == nil && model.preview == nil)
        #expect(client.operations == ["hello", "list"])
        #expect(model.sessions.first?.activity == nil)
    }

    @Test(arguments: [TerminalProcessState.exited(code: 0), .interrupted, .failedToStart(reason: "synthetic")])
    func manuallySelectedHistoryKeepsPollingWithoutPreview(process: TerminalProcessState) async throws {
        let client = ObservationTestTransport(process: process, listLimit: 4)
        let model = SSHObservationModel()
        model.connect(client, source: "test")
        defer { model.close() }
        try await wait { model.fetchedAt != nil }
        var previousFetch = try #require(model.fetchedAt)
        let id = try #require(model.sessions.first?.id)
        model.selectedID = id
        // Each subsequent poll sleeps for pollInterval; give each refresh its own bounded wait.
        for listCount in 2...3 {
            try await wait { client.operations.filter { $0 == "list" }.count >= listCount && model.fetchedAt != previousFetch }
            previousFetch = try #require(model.fetchedAt)
        }
        #expect(model.selectedID == id)
        #expect(!model.isStale && model.problem == nil && !client.closed)
        #expect(model.preview == nil && model.previewAt == nil)
        #expect(!client.operations.contains("preview"))
        #expect(model.sessions.first?.process == process)
    }
}

/// All mutable fake state is guarded by lock; continuations resume outside it.
private final class ObservationTestTransport: SSHObservationTransport, @unchecked Sendable {
    private let lock = NSLock()
    let hostID = UUID()
    private let generation = UUID()
    private let holdHello: Bool
    private let wrongGeneration: Bool
    private let hostWireVersion: Int
    private let process: TerminalProcessState
    private let listLimit: Int
    private let sessionID = TerminalSessionID()
    private var pending: (SSHObservationRequest, CheckedContinuation<SSHObservationResponse, any Error>)?
    private var recorded: [String] = []
    private var didClose = false
    var operations: [String] { lock.withLock { recorded } }
    var closed: Bool { lock.withLock { didClose } }

    init(holdHello: Bool = false, wrongGeneration: Bool = false, hostWireVersion: Int = 1, process: TerminalProcessState = .running, listLimit: Int = 1) {
        self.holdHello = holdHello; self.wrongGeneration = wrongGeneration
        self.hostWireVersion = hostWireVersion
        self.process = process
        self.listLimit = listLimit
    }
    func close() { lock.withLock { didClose = true } }
    func releaseHello() {
        let saved = lock.withLock { let saved = pending; pending = nil; return saved }
        if let (request, continuation) = saved { continuation.resume(returning: hello(request)) }
    }
    private func hello(_ request: SSHObservationRequest) -> SSHObservationResponse {
        .init(id: request.id, generation: generation, body: .hello(.init(hostWireVersion: hostWireVersion, hostID: hostID, statusRevision: 5)))
    }
    func exchange(_ request: SSHObservationRequest) async throws -> SSHObservationResponse {
        switch request.operation {
        case .hello:
            if holdHello {
                return try await withCheckedThrowingContinuation { continuation in
                    lock.withLock { pending = (request, continuation); recorded.append("hello") }
                }
            }
            lock.withLock { recorded.append("hello") }
            return hello(request)
        case .list:
            let count = lock.withLock { recorded.append("list"); return recorded.filter { $0 == "list" }.count }
            if count > listLimit { throw SSHObservationClientError.disconnected }
            let session = TerminalSession(id: sessionID, title: "Synthetic", workingDirectory: "/synthetic", harness: .shell, process: process)
            return .init(id: request.id, generation: wrongGeneration ? UUID() : generation, body: .sessions([SSHObservationSession(session)]))
        case .preview:
            lock.withLock { recorded.append("preview") }
            if !process.isLive {
                return .init(id: request.id, generation: generation, body: .failure(.init(code: .unknownSession)))
            }
            return .init(id: request.id, generation: generation, body: .preview(.init(lines: ["synthetic Host viewport"])))
        }
    }
}
#endif
