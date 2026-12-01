#if os(macOS)
import Testing
import AppKit
import MuxHavenCore
import MuxHavenHost
@testable import MuxHavenMac

@MainActor @Suite(.serialized)
struct BackgroundHostUpdateTests {
    enum Failure: Error { case expected }

    @Test func runtimeDetailsDistinguishAnUnknownHostFromTheCurrentImplementation() async {
        _ = NSApplication.shared
        let unavailable = AppModel(host: DemoTerminalHost(seedDirectory: URL(fileURLWithPath: "/tmp")), isDemo: true)
        await unavailable.refreshRuntimeInfo()
        #expect(unavailable.hostRuntimeInfo == nil)
        #expect(unavailable.hostStatusCompatibility == .unknown)
        let local = LocalTerminalHost()
        let current = AppModel(host: local, isDemo: false)
        await current.refreshRuntimeInfo()
        #expect(current.hostRuntimeInfo?.buildIdentity?.statusRevision == RuntimeBuildIdentity.currentStatusRevision)
        #expect(current.hostStatusCompatibility == .current)
        await local.shutdown()
    }

    @Test func applicationIdentityIsCapturedBeforeSettingsAndSurvivesBundleReplacement() async {
        _ = NSApplication.shared
        let original = RuntimeBuildIdentity(version: "A", build: "1", sourceRevision: String(repeating: "a", count: 40))
        var diskIdentity = original, reads = 0
        let model = AppModel(host: DemoTerminalHost(seedDirectory: URL(fileURLWithPath: "/tmp")), isDemo: true,
            captureBuildIdentity: { reads += 1; return diskIdentity })
        #expect(reads == 1)
        diskIdentity = RuntimeBuildIdentity(version: "B", build: "2", sourceRevision: String(repeating: "b", count: 40))
        await model.refreshRuntimeInfo()
        #expect(model.applicationBuildIdentity == original)
        #expect(reads == 1)
    }

    /// Calls no-argument production `ensureRunning()`, whose guard must hold to
    /// avoid constructing real service/signature defaults, so it is opt-in.
    @Test(.enabled(if: NativeSigningTests.enabled, NativeSigningTests.reason))
    func refreshWaitsForUnregistrationAndBlocksCompetingRegistration() async throws {
        let entered = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        var events: [String] = []
        let updating = Task {
            try await BackgroundHostService.refresh(unregister: {
                events.append("unregister")
                entered.continuation.yield(())
                for await _ in release.stream { break }
                events.append("unregistered")
            }, register: { events.append("register") })
        }
        defer { release.continuation.yield(()); release.continuation.finish() }
        for await _ in entered.stream { break }
        #expect(BackgroundHostService.isRefreshing)
        await #expect(throws: (any Error).self) { try await BackgroundHostService.ensureRunning() }
        await #expect(throws: (any Error).self) {
            try await BackgroundHostService.refresh(unregister: { events.append("unexpected unregister") },
                                                    register: { events.append("unexpected register") })
        }
        #expect(events == ["unregister"])
        release.continuation.yield(())
        try await updating.value
        #expect(events == ["unregister", "unregistered", "register"])
        #expect(!BackgroundHostService.isRefreshing)
    }

    @Test func unregisterFailureDoesNotRegisterOrRetry() async {
        var events: [String] = []
        await #expect(throws: Failure.self) {
            try await BackgroundHostService.refresh(unregister: {
                events.append("unregister"); throw Failure.expected
            }, register: { events.append("register") })
        }
        #expect(events == ["unregister"])
        #expect(!BackgroundHostService.isRefreshing)
    }

    @Test func registerFailureDoesNotRepeatDestructiveUnregistration() async {
        var events: [String] = []
        await #expect(throws: Failure.self) {
            try await BackgroundHostService.refresh(unregister: { events.append("unregister") }, register: {
                events.append("register"); throw Failure.expected
            })
        }
        #expect(events == ["unregister", "register"])
        #expect(!BackgroundHostService.isRefreshing)
    }
}
#endif
