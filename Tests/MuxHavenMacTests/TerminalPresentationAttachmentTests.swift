#if os(macOS)
import AppKit
import Foundation
import SwiftUI
import Testing
import MuxHavenCore
import MuxHavenHost
@testable import MuxHavenMac

@MainActor @Suite(.serialized)
struct TerminalPresentationAttachmentTests {
    @Test func delayedAttachmentAndSilentScreenStayVisibleUntilFirstBytes() async throws {
        _ = NSApplication.shared
        let session = TerminalSession(title: "Shell", workingDirectory: "/tmp", harness: .shell, process: .running)
        let host = PresentationHost(session: session)
        let recorder = PresentationStatusRecorder()
        let attempt = UUID()
        let page = makePage(session: session, host: host, attempt: attempt, recorder: recorder)
        defer { end(page) }

        try await eventually { recorder.statuses == [.attaching] }
        await host.grantAttachment()
        try await eventually { recorder.statuses == [.attaching, .awaitingFirstOutput] }
        await host.send(.bytes([1, 2, 3]))
        try await eventually { recorder.statuses == [.attaching, .awaitingFirstOutput, .synchronized] }
        #expect(recorder.attempts == Array(repeating: attempt, count: 3))
    }

    @Test func endedSessionStaysWaitingUntilTheHostReplaysOrFails() async throws {
        _ = NSApplication.shared
        let session = TerminalSession(title: "Ended", workingDirectory: "/tmp", harness: .shell,
                                      process: .exited(code: 0))
        let host = PresentationHost(session: session)
        let recorder = PresentationStatusRecorder()
        let attempt = UUID()
        let page = makePage(session: session, host: host, attempt: attempt, recorder: recorder)
        defer { end(page) }

        try await eventually { recorder.statuses == [.attaching] }
        await host.grantAttachment()
        // Attach success only proves acceptance; a retained screen can still arrive,
        // so the status must stay in the waiting state rather than claim no screen.
        try await eventually { recorder.statuses == [.attaching, .awaitingFirstOutput] }
        try await Task.sleep(for: .milliseconds(50))
        #expect(recorder.statuses == [.attaching, .awaitingFirstOutput],
                "Silence before any output must not publish a no-replay claim")
    }

    @Test func endedStreamIsDisconnectedRatherThanAConnectedWait() async throws {
        _ = NSApplication.shared
        let session = TerminalSession(title: "Shell", workingDirectory: "/tmp", harness: .shell, process: .running)
        let host = PresentationHost(session: session)
        let recorder = PresentationStatusRecorder()
        let page = makePage(session: session, host: host, attempt: UUID(), recorder: recorder)
        defer { end(page) }

        try await eventually { recorder.statuses == [.attaching] }
        await host.grantAttachment()
        try await eventually { recorder.statuses == [.attaching, .awaitingFirstOutput] }

        await host.endStream()
        try await eventually { recorder.statuses.last == .disconnected }
    }

    @Test func detachedAttachmentDropsItsLatePresentationStatus() async throws {
        _ = NSApplication.shared
        let session = TerminalSession(title: "Shell", workingDirectory: "/tmp", harness: .shell, process: .running)
        let host = PresentationHost(session: session)
        let recorder = PresentationStatusRecorder()
        let page = makePage(session: session, host: host, attempt: UUID(), recorder: recorder)

        try await eventually { recorder.statuses == [.attaching] }
        end(page)
        await host.grantAttachment()
        try await Task.sleep(for: .milliseconds(100))
        #expect(recorder.statuses == [.attaching],
                "A replaced attachment must not publish into the current mounted view")
    }

    @Test func attachFailureReplacesThePendingState() async throws {
        _ = NSApplication.shared
        let session = TerminalSession(title: "Shell", workingDirectory: "/tmp", harness: .shell, process: .running)
        let host = PresentationHost(session: session, attachFails: true)
        let recorder = PresentationStatusRecorder()
        let page = makePage(session: session, host: host, attempt: UUID(), recorder: recorder)
        defer { end(page) }

        try await eventually { recorder.statuses == [.attaching, .connectionFailure] }
    }

    @Test func exitWithoutPriorBytesStaysWaitingForAHostReplay() async throws {
        _ = NSApplication.shared
        let session = TerminalSession(title: "Shell", workingDirectory: "/tmp", harness: .shell, process: .running)
        let host = PresentationHost(session: session)
        let recorder = PresentationStatusRecorder()
        let page = makePage(session: session, host: host, attempt: UUID(), recorder: recorder)
        defer { end(page) }

        try await eventually { recorder.statuses == [.attaching] }
        await host.grantAttachment()
        try await eventually { recorder.statuses.last == .awaitingFirstOutput }
        // A catalogue exit cannot prove that the Host retained no screen; the status
        // must stay in the waiting state rather than claim a negative.
        await host.send(.process(.exited(code: 7)))
        try await Task.sleep(for: .milliseconds(50))
        #expect(recorder.statuses.last == .awaitingFirstOutput)
    }

    private func makePage(session: TerminalSession, host: PresentationHost, attempt: UUID,
                          recorder: PresentationStatusRecorder) -> NSHostingView<AnyView> {
        let profile = TerminalProfile(
            font: .monospacedSystemFont(ofSize: 11, weight: .regular),
            foreground: .white, background: .black, backgroundOpacity: 1, cursor: nil,
            selection: nil, ansi: Array(repeating: .black, count: 16)
        )
        let view = TerminalAttachmentView(
            host: host, terminalID: session.id, profile: profile, process: session.process,
            attempt: attempt,
            onPresentationStatusChange: { attempt, status in
                recorder.record(attempt: attempt, status: status)
            }
        )
        let page = NSHostingView(rootView: AnyView(view))
        page.frame = NSRect(x: 0, y: 0, width: 400, height: 200)
        page.layoutSubtreeIfNeeded()
        return page
    }

    private func end(_ page: NSHostingView<AnyView>) {
        page.rootView = AnyView(EmptyView())
        page.layoutSubtreeIfNeeded()
    }

    private func eventually(_ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("Terminal presentation state did not settle before the deadline")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

@MainActor
private final class PresentationStatusRecorder {
    private(set) var attempts: [UUID] = []
    private(set) var statuses: [TerminalPresentationStatus] = []

    func record(attempt: UUID, status: TerminalPresentationStatus) {
        attempts.append(attempt)
        statuses.append(status)
    }
}

private actor PresentationHost: TerminalHost {
    let session: TerminalSession
    private let attachmentID = UUID()
    private let stream: AsyncStream<PresentationUpdate>
    private let updates: AsyncStream<PresentationUpdate>.Continuation
    private var pending: CheckedContinuation<TerminalAttachment, any Error>?
    private let attachFails: Bool

    init(session: TerminalSession, attachFails: Bool = false) {
        self.session = session
        self.attachFails = attachFails
        (stream, updates) = AsyncStream.makeStream(of: PresentationUpdate.self)
    }

    func grantAttachment() {
        let pending = self.pending
        self.pending = nil
        pending?.resume(returning: TerminalAttachment(id: attachmentID, terminalID: session.id, updates: stream))
    }

    func send(_ update: PresentationUpdate) {
        updates.yield(update)
    }

    func endStream() {
        updates.finish()
    }

    func attach(_ id: TerminalSessionID) async throws -> TerminalAttachment {
        if attachFails { throw TerminalHostError.unknownTerminal }
        return try await withCheckedThrowingContinuation { pending = $0 }
    }

    func create(_ spec: TerminalLaunchSpec) async throws -> TerminalSession { throw TerminalHostError.notRunning }
    func sessions() async -> [TerminalSession] { [session] }
    func terminate(_ id: TerminalSessionID) async throws {}
    func forget(_ id: TerminalSessionID) async throws {}
    func preview(_ id: TerminalSessionID, lines: Int) async throws -> [String] { [] }
    func sessionUpdates() async -> AsyncStream<[TerminalSession]> { AsyncStream { $0.yield([session]) } }
    func detach(_ attachmentID: UUID) async { updates.finish() }
    func setFocus(_ attachmentID: UUID, focused: Bool) async {}
    func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) async throws {}
    func resize(_ id: TerminalSessionID, columns: Int, rows: Int) async throws {}
    func setAppearance(_ appearance: TerminalAppearance) async {}
}
#endif
