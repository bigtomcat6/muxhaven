import Foundation
import MuxHavenCore
import Testing
@testable import MuxHavenHost

struct TerminalConnectionTests {
    enum Call: Equatable {
        case attach
        case input([UInt8])
        case resize(columns: Int, rows: Int)
        case focus(UUID, Bool)
        case detach(UUID)
    }

    actor Gate {
        private var isOpen = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            if isOpen { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        func open() {
            isOpen = true
            for waiter in waiters { waiter.resume() }
            waiters = []
        }
    }

    /// Records calls in arrival order; `attach` and the first `sendInput` can be held open.
    actor RecordingHost: TerminalHost {
        let attachmentID = UUID()
        private(set) var calls: [Call] = []
        private(set) var requestedTabsRevision: Int?
        private let attachGate: Gate?
        private let inputGate: Gate?
        private let attachFails: Bool
        private let updates: AsyncStream<PresentationUpdate>
        nonisolated let feed: AsyncStream<PresentationUpdate>.Continuation

        init(attachGate: Gate? = nil, inputGate: Gate? = nil, attachFails: Bool = false) {
            self.attachGate = attachGate
            self.inputGate = inputGate
            self.attachFails = attachFails
            (updates, feed) = AsyncStream.makeStream(of: PresentationUpdate.self)
        }

        func attach(_ id: TerminalSessionID, openCodeNativeTabsRevision: Int?) async throws -> TerminalAttachment {
            requestedTabsRevision = openCodeNativeTabsRevision
            return try await attach(id)
        }
        func attach(_ id: TerminalSessionID) async throws -> TerminalAttachment {
            calls.append(.attach)
            await attachGate?.wait()
            if attachFails { throw TerminalHostError.unknownTerminal }
            return TerminalAttachment(id: attachmentID, terminalID: id, updates: updates)
        }

        func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) async throws {
            calls.append(.input(bytes))
            await inputGate?.wait()
        }

        func resize(_ id: TerminalSessionID, columns: Int, rows: Int) async throws {
            calls.append(.resize(columns: columns, rows: rows))
        }

        func setFocus(_ attachmentID: UUID, focused: Bool) async { calls.append(.focus(attachmentID, focused)) }
        func detach(_ attachmentID: UUID) async { calls.append(.detach(attachmentID)) }
        func setAppearance(_ appearance: TerminalAppearance) async {}

        func create(_ spec: TerminalLaunchSpec) async throws -> TerminalSession { throw TerminalHostError.launchFailed("unused") }
        func sessions() async -> [TerminalSession] { [] }
        func terminate(_ id: TerminalSessionID) async throws {}
        func forget(_ id: TerminalSessionID) async throws {}
        func preview(_ id: TerminalSessionID, lines: Int) async throws -> [String] { [] }
        func sessionUpdates() async -> AsyncStream<[TerminalSession]> { AsyncStream { $0.finish() } }
    }

    @MainActor
    final class UpdateLog {
        var updates: [PresentationUpdate] = []
        var attachments: [UUID?] = []
        var streamClosed = 0
    }

    final class InputByteCounts: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [Int] = []

        func append(_ count: Int) {
            lock.lock()
            storage.append(count)
            lock.unlock()
        }

        var values: [Int] {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
    }

    private let terminalID = TerminalSessionID()

    private func eventually(
        isolation: isolated (any Actor)? = #isolation,
        _ condition: () async -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + TestDeadline.progress
        while !(await condition()) {
            guard ContinuousClock.now < deadline else {
                Issue.record("Condition not met before the progress deadline")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test @MainActor func unavailableScreenIsReportedSeparatelyFromReadOnlyControl() async throws {
        let host = RecordingHost(attachFails: true), log = UpdateLog()
        let connection = TerminalConnection(host: host, terminalID: terminalID,
            onUnavailable: { log.updates.append(.attention("unavailable")) }) { log.updates.append($0) }
        try await eventually { log.updates.contains(.attention("unavailable")) }
        connection.close()
    }

    @Test @MainActor func actualIdentityFollowsAppliedSnapshotAndWithdrawsOnSynchronizationLoss() async throws {
        let host = RecordingHost(), log = UpdateLog()
        let connection = TerminalConnection(host: host, terminalID: terminalID, openCodeNativeTabsRevision: 1,
            onAttachment: { log.attachments.append($0) }) { log.updates.append($0) }
        try await eventually { await host.calls == [.attach] }
        #expect(await host.requestedTabsRevision == 1); #expect(log.attachments.isEmpty)
        host.feed.yield(.bytes([1])); try await eventually { log.attachments.last == host.attachmentID }
        host.feed.yield(.control(false)); try await eventually { log.updates.contains(.control(false)) }
        #expect(log.attachments.last == host.attachmentID, "Read-only is still synchronized")
        host.feed.yield(.synchronization(false)); try await eventually { log.attachments.last == .some(nil) }
        host.feed.yield(.bytes([2])); try await eventually { log.attachments.last == host.attachmentID }
        connection.close(); try await eventually { await host.calls.last == .detach(host.attachmentID) }
        #expect(log.attachments.last == .some(nil))
        #expect(!log.updates.contains(.synchronization(false)), "Client lifecycle never reaches the terminal renderer")
    }

    @Test @MainActor func unexpectedStreamEndIsReportedSeparatelyFromSynchronizationLossOrClose() async throws {
        let host = RecordingHost(), log = UpdateLog()
        let connection = TerminalConnection(host: host, terminalID: terminalID,
            onAttachment: { log.attachments.append($0) },
            onStreamClosed: { log.streamClosed += 1 }) { update in
            log.updates.append(update)
        }
        host.feed.yield(.bytes([1]))
        try await eventually { log.updates == [.bytes([1])] }

        host.feed.yield(.synchronization(false))
        try await eventually { log.attachments == [host.attachmentID, nil] }
        #expect(log.streamClosed == 0, "A synchronization loss keeps the stream open")

        host.feed.finish()
        try await eventually { log.streamClosed == 1 }

        connection.close()
        try await Task.sleep(for: .milliseconds(100))
        #expect(log.streamClosed == 1, "A client close must not report a transport loss")
    }

    @Test func messagesSentBeforeAttachWaitForIt() async throws {
        let gate = Gate()
        let host = RecordingHost(attachGate: gate)
        let connection = TerminalConnection(host: host, terminalID: terminalID) { _ in }
        connection.send(.focus(true))
        connection.send(.input([0x61]))
        connection.send(.resize(columns: 100, rows: 30))
        try await eventually { await host.calls == [.attach] }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await host.calls == [.attach])

        await gate.open()
        let id = host.attachmentID
        try await eventually { await host.calls.count == 4 }
        #expect(await host.calls == [.attach, .focus(id, true), .input([0x61]), .resize(columns: 100, rows: 30)])
        connection.close()
    }

    @Test func closeDetachesOnlyAfterEarlierMessages() async throws {
        let gate = Gate()
        let host = RecordingHost(inputGate: gate)
        let connection = TerminalConnection(host: host, terminalID: terminalID) { _ in }
        connection.send(.input([0x61]))
        connection.send(.input([0x62]))
        connection.send(.focus(false))
        connection.close()
        connection.send(.input([0x63]))
        try await eventually { await host.calls == [.attach, .input([0x61])] }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await host.calls == [.attach, .input([0x61])])

        await gate.open()
        let id = host.attachmentID
        try await eventually { await host.calls.count == 5 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await host.calls == [.attach, .input([0x61]), .input([0x62]), .focus(id, false), .detach(id)])
    }

    @Test func droppedConnectionDetachesAfterPendingMessages() async throws {
        let host = RecordingHost()
        do {
            let connection = TerminalConnection(host: host, terminalID: terminalID) { _ in }
            connection.send(.input([0x61]))
        }
        let id = host.attachmentID
        try await eventually { await host.calls.last == .detach(id) }
        #expect(await host.calls == [.attach, .input([0x61]), .detach(id)])
    }

    @Test func failedAttachSendsNoFocusAndNoDetach() async throws {
        let host = RecordingHost(attachFails: true)
        let connection = TerminalConnection(host: host, terminalID: terminalID) { _ in }
        connection.send(.focus(true))
        connection.send(.input([0x61]))
        connection.close()
        try await eventually { await host.calls.count == 2 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await host.calls == [.attach, .input([0x61])])
    }

    @Test func acceptedInputReportsOnlyItsByteCount() async throws {
        let host = RecordingHost()
        let counts = InputByteCounts()
        let connection = TerminalConnection(
            host: host,
            terminalID: terminalID,
            onInputSent: { counts.append($0) }
        ) { _ in }
        connection.send(.input([0x61, 0x62]))
        connection.send(.input([0x63]))
        try await eventually { counts.values == [2, 1] }
        connection.close()
    }

    @MainActor
    @Test func updatesReachTheViewInOrder() async throws {
        let host = RecordingHost()
        let log = UpdateLog()
        let connection = TerminalConnection(host: host, terminalID: terminalID) { update in
            log.updates.append(update)
        }
        host.feed.yield(.bytes([1]))
        host.feed.yield(.title("t"))
        host.feed.yield(.bytes([2]))
        try await eventually { log.updates.count == 3 }
        #expect(log.updates == [.bytes([1]), .title("t"), .bytes([2])])
        connection.close()
    }
}
