import AppKit
import MuxHavenCore
import MuxHavenHost
import Testing
@testable import MuxHavenMac

@MainActor
struct LaunchCancellationTests {
    private func model(host: DelayedLaunchHost) -> AppModel {
        _ = NSApplication.shared
        let model = AppModel(host: host, isDemo: true)
        model.showLaunchPanel()
        return model
    }

    private let request = LaunchRequest(harness: .shell, directory: "/tmp")

    @Test func dismissedPanelCannotStartATerminal() async {
        let host = DelayedLaunchHost(delayed: false)
        let model = model(host: host)
        model.launchPanel = nil
        _ = await model.launch(request, available: [.shell])
        #expect(model.route == .home)
        #expect(model.preferences.lastLaunch == nil)
        #expect(await host.sessions().isEmpty)
    }

    // The Host deliberately ignores task cancellation until creation returns, exercising the
    // ownership handoff where cancelling the Swift task alone cannot stop a spawned terminal.
    @Test(arguments: [false, true])
    func lateCreateAfterDismissalDoesNotAdoptOrDismissReplacement(reopen: Bool) async {
        let host = DelayedLaunchHost()
        let model = model(host: host)
        let previous = TerminalSessionID()
        model.route = .session(previous)
        let launch = Task { await model.launch(request, available: [.shell]) }
        await host.waitForCreation()
        model.launchPanel = nil
        if reopen { model.showLaunchPanel() }
        let replacement = model.launchPanel
        launch.cancel()
        await host.finishCreation()
        _ = await launch.value
        #expect(model.route == .session(previous))
        #expect(model.launchPanel == replacement)
        #expect(model.preferences.lastLaunch == nil)
        #expect(model.preferences.recentDirectories.isEmpty)
        #expect(await host.sessions().allSatisfy { !$0.process.isLive })
    }

    @Test func dismissalWithoutTaskCancellationStillEndsLateTerminal() async {
        let host = DelayedLaunchHost()
        let model = model(host: host)
        let launch = Task { await model.launch(request, available: [.shell]) }
        await host.waitForCreation()
        model.launchPanel = nil
        await host.finishCreation()
        _ = await launch.value
        #expect(model.route == .home)
        #expect(model.preferences.lastLaunch == nil)
        #expect(await host.sessions().allSatisfy { !$0.process.isLive })
    }

    @Test func successfulLaunchSelectsSessionAndRemembersChoice() async throws {
        let host = DelayedLaunchHost(delayed: false)
        let model = model(host: host)
        let problem = await model.launch(request, available: [.shell])
        let created = try #require(await host.sessions().first)
        #expect(problem == nil)
        #expect(model.route == .session(created.id))
        #expect(model.launchPanel == nil)
        #expect(model.preferences.lastLaunch?.harness == .shell)
        #expect(model.preferences.recentDirectories == ["/tmp"])
        #expect(created.process.isLive)
    }
}

private actor DelayedLaunchHost: TerminalHost {
    private let delayed: Bool
    private var records: [TerminalSession] = []
    private var started = false
    private var onStarted: CheckedContinuation<Void, Never>?
    private var resumeCreate: CheckedContinuation<Void, Never>?

    init(delayed: Bool = true) { self.delayed = delayed }
    func create(_ spec: TerminalLaunchSpec) async throws -> TerminalSession {
        started = true
        if delayed {
            await withCheckedContinuation { continuation in
                resumeCreate = continuation
                onStarted?.resume()
                onStarted = nil
            }
        }
        let session = TerminalSession(title: "Synthetic shell", workingDirectory: spec.workingDirectory,
                                      harness: .shell, process: .running)
        records.append(session)
        return session
    }
    func waitForCreation() async {
        if started { return }
        await withCheckedContinuation { onStarted = $0 }
    }
    func finishCreation() { resumeCreate?.resume(); resumeCreate = nil }
    func sessions() -> [TerminalSession] { records }
    func terminate(_ id: TerminalSessionID) {
        if let index = records.firstIndex(where: { $0.id == id }) { records[index].process = .exited(code: nil) }
    }
    func attach(_ id: TerminalSessionID) throws -> TerminalAttachment { throw TerminalHostError.unknownTerminal }
    func detach(_ attachmentID: UUID) {}
    func setFocus(_ attachmentID: UUID, focused: Bool) {}
    func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) {}
    func resize(_ id: TerminalSessionID, columns: Int, rows: Int) {}
    func forget(_ id: TerminalSessionID) { records.removeAll { $0.id == id } }
    func preview(_ id: TerminalSessionID, lines: Int) -> [String] { [] }
    func sessionUpdates() -> AsyncStream<[TerminalSession]> { AsyncStream { $0.finish() } }
    func setAppearance(_ appearance: TerminalAppearance) {}
}
