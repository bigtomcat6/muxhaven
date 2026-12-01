#if os(macOS)
import AppKit
import Foundation
import MuxHavenCore
import MuxHavenHost
import Testing
@testable import MuxHavenMac

@MainActor
struct EndAndForgetTests {
    init() { _ = NSApplication.shared }

    private func record(_ title: String = "End me") -> TerminalSession {
        TerminalSession(title: title, workingDirectory: "/tmp", harness: .shell,
                        process: .running, recordID: SessionRecordID())
    }

    @Test func ordinaryEndStopsTheProcessAndKeepsTheRecord() async throws {
        let session = record()
        let host = EndLifecycleHost(records: [session])
        let model = AppModel(host: host, isDemo: false)
        model.apply([session])

        await model.endSession(session.id)

        #expect(model.launchError == nil)
        #expect(await host.terminationCount == 1)
        #expect(await host.endAndForgetCount == 0)
        #expect(await host.forgetCount == 0)
        #expect(await host.sessions().map(\.id) == [session.id])
    }

    @Test func reviewedEndAndForgetSurvivesHistoryPaginationAndUsesItsExactRoute() async throws {
        let session = record("Pinned name")
        let host = EndLifecycleHost(records: [session])
        let model = AppModel(host: host, isDemo: false)
        model.applyCatalogue(SessionCatalogue(sessions: [session], endAndForgetCandidates: [session.id]))

        await model.reviewEndAndForget(session.id)
        let request = try #require(model.endTarget)
        guard case .endAndForget(let captured) = request.disposition else {
            Issue.record("Expected an owner-reviewed End and Forget request")
            return
        }
        #expect(request.displayName == "Pinned name")
        #expect(captured.route.revision == 1)

        // The history page may drop the row while the confirmation is open.
        model.apply([])
        #expect(model.endTarget != nil)

        await model.endSessionAndForget(captured)
        #expect(await host.endAndForgetCount == 1)
        #expect(await host.lastReview == captured)
        #expect(await host.terminationCount == 0)
        #expect(await host.forgetCount == 0)
    }

    @Test func oldOrUnknownOwnerNeverOffersOrDispatchesEndAndForget() async throws {
        let session = record()
        let host = EndLifecycleHost(records: [session], advertisesEndAndForget: false)
        let model = AppModel(host: host, isDemo: false)
        model.apply([session])
        _ = await model.refreshTerminalRuntimeInfo(for: session.id)

        #expect(!model.canOfferEndAndForget(session))
        await model.reviewEndAndForget(session.id)

        #expect(model.endTarget == nil)
        #expect(await host.reviewCount == 0)
        #expect(await host.terminationCount == 0)
        #expect(await host.endAndForgetCount == 0)
        #expect(await host.forgetCount == 0)
    }

    @Test func endAndForgetIsOfferedOnUnselectedRowsFromTheExactOwnerSnapshot() async throws {
        let session = record()
        let unknown = record("Unknown owner")
        let host = EndLifecycleHost(records: [session, unknown])
        let model = AppModel(host: host, isDemo: false)
        model.applyCatalogue(SessionCatalogue(sessions: [session, unknown], revision: 1,
                                              endAndForgetCandidates: [session.id]))

        #expect(model.route == .home)
        #expect(model.canOfferEndAndForget(session))
        #expect(!model.canOfferEndAndForget(unknown))
        await model.reviewEndAndForget(session.id)
        #expect(model.endTarget?.session == session.id)

        model.applyCatalogue(SessionCatalogue(sessions: [session, unknown], revision: 2))
        #expect(!model.canOfferEndAndForget(session))
    }

    @Test func ineligibleReviewDoesNotOpenTheDestructivePrompt() async throws {
        let session = record()
        let host = EndLifecycleHost(records: [session], reviewEligible: false)
        let model = AppModel(host: host, isDemo: false)
        model.applyCatalogue(SessionCatalogue(sessions: [session], endAndForgetCandidates: [session.id]))

        await model.reviewEndAndForget(session.id)

        #expect(model.endTarget == nil)
        #expect(await host.reviewCount == 1)
        #expect(await host.endAndForgetCount == 0)
        #expect(await host.forgetCount == 0)
    }

    @Test func endedButNotClearedUsesTheExistingErrorSurfaceAndKeepsTheRecord() async throws {
        let session = record()
        let host = EndLifecycleHost(records: [session])
        let model = AppModel(host: host, isDemo: false)
        model.applyCatalogue(SessionCatalogue(sessions: [session], endAndForgetCandidates: [session.id]))
        await model.reviewEndAndForget(session.id)
        let request = try #require(model.endTarget)
        guard case .endAndForget(let captured) = request.disposition else { return }
        await host.setEndAndForgetError(.endAndForget(.endedNotCleared))

        await model.endSessionAndForget(captured)

        #expect(model.launchError == Strings.endAndForgetEndedNotCleared)
        #expect(await host.endAndForgetCount == 1)
        #expect(await host.sessions().map(\.id) == [session.id])
    }
}

/// Models the client boundary: only an owner that advertises the exact capability
/// is asked to review or execute, and the app never polls or calls ordinary End.
private actor EndLifecycleHost: TerminalHost {
    private var records: [TerminalSession]
    private let advertisesEndAndForget: Bool
    private var reviewResult: HostEndAndForgetReview?
    private var endAndForgetError: TerminalHostError?
    private(set) var reviewCount = 0
    private(set) var endAndForgetCount = 0
    private(set) var terminationCount = 0
    private(set) var forgetCount = 0
    private(set) var lastReview: HostEndAndForgetReview?
    let reference: HostReference

    init(records: [TerminalSession], advertisesEndAndForget: Bool = true,
         reviewEligible: Bool = true,
         reviewResult: HostEndAndForgetReview? = nil) {
        self.records = records
        self.advertisesEndAndForget = advertisesEndAndForget
        reference = HostReference(hostID: UUID(), generation: UUID())
        self.reviewResult = reviewResult
        if reviewEligible, self.reviewResult == nil, let first = records.first, let recordID = first.recordID {
            self.reviewResult = HostEndAndForgetReview(route: HostRecordRoute(
                recordID: recordID,
                current: HostedTerminalReference(host: reference, terminalID: first.id),
                revision: 1))
        }
    }

    func runtimeInfo() async -> HostRuntimeInfo? {
        HostRuntimeInfo(buildIdentity: nil, hostID: reference.hostID,
                        generation: reference.generation,
                        hostLifecycleRevision: 1,
                        endAndForgetRevision: advertisesEndAndForget
                            ? HostRuntimeInfo.currentEndAndForgetRevision : nil)
    }

    func sessions() async -> [TerminalSession] { records }

    func reviewEndAndForget(_ id: TerminalSessionID) async throws -> HostEndAndForgetReview? {
        reviewCount += 1
        return reviewResult
    }

    func endAndForget(_ review: HostEndAndForgetReview) async throws {
        endAndForgetCount += 1
        lastReview = review
        if let endAndForgetError { throw endAndForgetError }
        records.removeAll { $0.id == review.route.current.terminalID }
    }

    func setEndAndForgetError(_ error: TerminalHostError) { endAndForgetError = error }

    func terminate(_ id: TerminalSessionID) async throws {
        terminationCount += 1
        guard let index = records.firstIndex(where: { $0.id == id }) else {
            throw TerminalHostError.unknownTerminal
        }
        records[index].process = .exited(code: 0)
    }

    func forget(_ id: TerminalSessionID) async throws {
        forgetCount += 1
        records.removeAll { $0.id == id }
    }

    func create(_ spec: TerminalLaunchSpec) async throws -> TerminalSession {
        throw TerminalHostError.notRunning
    }

    func attach(_ id: TerminalSessionID) async throws -> TerminalAttachment {
        throw TerminalHostError.notRunning
    }

    func detach(_ attachmentID: UUID) async {}
    func setFocus(_ attachmentID: UUID, focused: Bool) async {}
    func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) async throws {
        throw TerminalHostError.notRunning
    }
    func resize(_ id: TerminalSessionID, columns: Int, rows: Int) async throws {}
    func preview(_ id: TerminalSessionID, lines: Int) async throws -> [String] { [] }

    func sessionUpdates() async -> AsyncStream<[TerminalSession]> {
        AsyncStream { continuation in
            continuation.yield(records)
            continuation.finish()
        }
    }

    func setAppearance(_ appearance: TerminalAppearance) async {}
}
#endif
