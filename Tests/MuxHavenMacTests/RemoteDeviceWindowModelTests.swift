#if os(macOS)
import AppKit
import Foundation
import SwiftUI
import Testing
import MuxHavenCore
@testable import MuxHavenMac

/// Synthetic, disposable saved devices only. These tests never open Network,
/// Keychain, the local Host or a real remote peer.
@MainActor @Suite(.serialized)
struct RemoteDeviceWindowModelTests {
    @Test func unavailableProductionCompositionNeverFabricatesADevice() async throws {
        let windows = RemoteDeviceWindowModel()
        let device = try savedDevice(seed: 4, label: "Synthetic unavailable")
        var shownWindows: [DeviceID] = []
        windows.showWindow = { shownWindows.append($0) }

        #expect(windows.models.isEmpty)
        #expect(windows.displayReason == Strings.remoteWindowCompositionUnavailable)
        #expect(windows.displayReason(for: device.deviceID) == Strings.remoteWindowCompositionUnavailable)

        await windows.present(device)
        #expect(windows.models.isEmpty)
        #expect(windows.failure(for: device.deviceID) == Strings.remoteWindowCompositionUnavailable)
        #expect(windows.displayReason(for: device.deviceID) == Strings.remoteWindowCompositionUnavailable)
        #expect(shownWindows.isEmpty)
    }

    @Test func presentRequestsOnlyTheExactDeviceKeyedWindow() async throws {
        let factory = RecordingWindowFactory()
        let windows = RemoteDeviceWindowModel(factory: factory)
        var shownWindows: [DeviceID] = []
        windows.showWindow = { shownWindows.append($0) }
        let desk = try savedDevice(seed: 14, label: "Desk")
        let studio = try savedDevice(seed: 15, label: "Studio")

        await windows.present(desk)
        await windows.present(studio)
        await windows.present(desk)

        #expect(shownWindows == [desk.deviceID, studio.deviceID, desk.deviceID])
        #expect(factory.requested.map(\.deviceID) == [desk.deviceID, studio.deviceID])
        #expect(windows.models.count == 2)
    }

    @Test func failedCompositionRequestsNoWindow() async throws {
        let factory = RecordingWindowFactory()
        factory.failure = .identityChanged
        let windows = RemoteDeviceWindowModel(factory: factory)
        var shownWindows: [DeviceID] = []
        windows.showWindow = { shownWindows.append($0) }

        let device = try savedDevice(seed: 16, label: "Changed identity")
        await windows.present(device)

        #expect(shownWindows.isEmpty)
        #expect(windows.models.isEmpty)
        #expect(windows.failure(for: device.deviceID) == Strings.remoteIdentityChanged)
    }

    @Test func oneDeviceKeyedWorkspacePerSavedDevice() async throws {
        let factory = RecordingWindowFactory()
        let windows = RemoteDeviceWindowModel(factory: factory)
        let desk = try savedDevice(seed: 4, label: "Desk")
        let studio = try savedDevice(seed: 5, label: "Studio")

        await windows.open(desk)
        await windows.open(studio)

        let deskModel = try #require(windows.models[desk.deviceID])
        let studioModel = try #require(windows.models[studio.deviceID])
        #expect(deskModel.deviceID == desk.deviceID)
        #expect(studioModel.deviceID == studio.deviceID)
        #expect(deskModel === windows.models[desk.deviceID])
        #expect(studioModel === windows.models[studio.deviceID])
        #expect(deskModel !== studioModel)
        #expect(deskModel.label == "Desk")
        #expect(studioModel.label == "Studio")
        #expect(RemoteWorkspaceModel.windowKey(for: desk.deviceID)
                != RemoteWorkspaceModel.windowKey(for: studio.deviceID))

        // Opening the same exact saved device focuses the one device-keyed window
        // rather than creating another model or another client.
        await windows.open(desk)
        #expect(windows.models[desk.deviceID] === deskModel)
        #expect(factory.requested.map(\.deviceID) == [desk.deviceID, studio.deviceID])
    }

    @Test func openingAWindowDoesNotConnectOrGrantAuthority() async throws {
        let factory = RecordingWindowFactory()
        let windows = RemoteDeviceWindowModel(factory: factory)
        let device = try savedDevice(seed: 6, label: "Synthetic observer")

        await windows.open(device)
        let model = try #require(windows.models[device.deviceID])
        let client = try #require(factory.client(for: device.deviceID))

        // Window creation is presentation only. The view's own .task performs the
        // fresh read-only connection; no connection or grant exists beforehand.
        #expect(await client.connected.isEmpty)
        #expect(!model.inputEnabled)
        await model.connect()
        #expect(await client.connected == [device.deviceID])
        #expect(!model.inputEnabled)

        await windows.close(device.deviceID)
        #expect(await client.disconnections == 1)
    }

    @Test func closingOneRemoteWindowDisconnectsOnlyThatClient() async throws {
        let factory = RecordingWindowFactory()
        let windows = RemoteDeviceWindowModel(factory: factory)
        let desk = try savedDevice(seed: 7, label: "Desk")
        let studio = try savedDevice(seed: 8, label: "Studio")
        await windows.open(desk)
        await windows.open(studio)
        let deskClient = try #require(factory.client(for: desk.deviceID))
        let studioClient = try #require(factory.client(for: studio.deviceID))
        await windows.models[desk.deviceID]?.connect()
        await windows.models[studio.deviceID]?.connect()

        await windows.close(desk.deviceID)

        #expect(windows.models[desk.deviceID] == nil)
        #expect(windows.models[studio.deviceID] != nil)
        #expect(await deskClient.disconnections == 1)
        #expect(await studioClient.disconnections == 0)
        #expect(await deskClient.ownerMutationCalls.isEmpty)
        #expect(await studioClient.ownerMutationCalls.isEmpty)
    }

    @Test func closingTheDeviceKeyedWindowReleasesOnlyItsClient() async throws {
        _ = NSApplication.shared
        let factory = RecordingWindowFactory()
        let windows = RemoteDeviceWindowModel(factory: factory)
        let desk = try savedDevice(seed: 17, label: "Desk")
        let studio = try savedDevice(seed: 18, label: "Studio")
        await windows.open(desk)
        await windows.open(studio)
        let deskModel = try #require(windows.models[desk.deviceID])
        let deskClient = try #require(factory.client(for: desk.deviceID))
        let studioClient = try #require(factory.client(for: studio.deviceID))
        await deskModel.connect()
        await windows.models[studio.deviceID]?.connect()

        let view = RemoteWorkspaceView(
            model: deskModel, profile: syntheticProfile,
            onClose: { Task { await windows.close(desk.deviceID) } })
        let hosting = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 480),
                              styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.orderFront(nil)
        hosting.layoutSubtreeIfNeeded()
        try await settle { await deskClient.connected.count == 1 }

        window.close()

        try await settle { await deskClient.disconnections == 1 }
        try await settle { windows.models[desk.deviceID] == nil }
        #expect(windows.models[studio.deviceID] != nil)
        #expect(await studioClient.disconnections == 0)
        #expect(windows.models.values.allSatisfy { $0.deviceID != desk.deviceID })
    }

    @Test func quittingDisconnectsAllRemoteClientsWithoutOwnerMutations() async throws {
        let factory = RecordingWindowFactory()
        let windows = RemoteDeviceWindowModel(factory: factory)
        let desk = try savedDevice(seed: 9, label: "Desk")
        let studio = try savedDevice(seed: 10, label: "Studio")
        await windows.open(desk)
        await windows.open(studio)
        let deskClient = try #require(factory.client(for: desk.deviceID))
        let studioClient = try #require(factory.client(for: studio.deviceID))
        await windows.models[desk.deviceID]?.connect()
        await windows.models[studio.deviceID]?.connect()

        let quit = try #require(windows.beginQuit())
        #expect(await windows.finishQuit(quit))

        #expect(windows.models.isEmpty)
        #expect(await deskClient.disconnections == 1)
        #expect(await studioClient.disconnections == 1)
        #expect(await deskClient.ownerMutationCalls.isEmpty)
        #expect(await studioClient.ownerMutationCalls.isEmpty)
    }

    @Test func factoryCannotSubstituteAnotherDeviceIdentity() async throws {
        let factory = RecordingWindowFactory()
        factory.returnedDeviceID = try DeviceID(spkiSHA256: Data(repeating: 20, count: 32))
        let windows = RemoteDeviceWindowModel(factory: factory)
        var shownWindows: [DeviceID] = []
        windows.showWindow = { shownWindows.append($0) }
        let saved = try savedDevice(seed: 21, label: "Exact saved device")

        await windows.present(saved)

        #expect(windows.models.isEmpty)
        #expect(shownWindows.isEmpty)
        #expect(windows.failure(for: saved.deviceID) == Strings.remoteIdentityChanged)
    }

    @Test func factoryFailureLeavesNoFallbackWorkspace() async throws {
        let factory = RecordingWindowFactory()
        factory.failure = .identityChanged
        let windows = RemoteDeviceWindowModel(factory: factory)
        let device = try savedDevice(seed: 11, label: "Changed identity")

        await windows.open(device)

        #expect(windows.models.isEmpty)
        #expect(windows.failure(for: device.deviceID) == Strings.remoteIdentityChanged)
        #expect(factory.requested.map(\.deviceID) == [device.deviceID])
    }

    @Test func unknownDeviceIDHasNoWorkspaceAndNoInventedIdentity() async throws {
        let factory = RecordingWindowFactory()
        let windows = RemoteDeviceWindowModel(factory: factory)
        let unknown = try DeviceID(spkiSHA256: Data(repeating: 13, count: 32))

        #expect(windows.models[unknown] == nil)
        #expect(windows.models.values.allSatisfy { $0.deviceID != unknown })
        #expect(factory.requested.isEmpty)
    }

    @Test func closeInvalidatesAPendingFactoryOpenBeforeItCanPublishOrPresent() async throws {
        let factory = SuspendedWindowFactory()
        let windows = RemoteDeviceWindowModel(factory: factory)
        var shownWindows: [DeviceID] = []
        windows.showWindow = { shownWindows.append($0) }
        let desk = try savedDevice(seed: 22, label: "Desk")

        let firstPresentation = Task { await windows.present(desk) }
        try await settle { factory.requested.count == 1 }
        // A coalesced presentation must stay safe too: it joins the same factory
        // request and cannot show a window after the first request is closed.
        let coalescedPresentation = Task { await windows.present(desk) }
        await coalescedPresentation.value
        #expect(factory.requested.count == 1)

        await windows.close(desk.deviceID)
        factory.resolve(0)
        await firstPresentation.value

        #expect(windows.models.isEmpty)
        #expect(shownWindows.isEmpty)
        #expect(windows.failure(for: desk.deviceID) == nil)
        let lateClient = try #require(factory.client(at: 0))
        #expect(await lateClient.disconnections == 1)
    }

    @Test func finishingQuitLeavesAllPendingFactoryOpensInvalidated() async throws {
        let factory = SuspendedWindowFactory(suspendFirst: 2)
        let windows = RemoteDeviceWindowModel(factory: factory)
        var shownWindows: [DeviceID] = []
        windows.showWindow = { shownWindows.append($0) }
        let desk = try savedDevice(seed: 24, label: "Desk")
        let studio = try savedDevice(seed: 25, label: "Studio")

        let deskPresentation = Task { await windows.present(desk) }
        let studioPresentation = Task { await windows.present(studio) }
        try await settle { factory.requested.count == 2 }

        let quit = try #require(windows.beginQuit())
        #expect(await windows.finishQuit(quit))
        factory.resolve(0)
        factory.resolve(1)
        await deskPresentation.value
        await studioPresentation.value

        #expect(windows.models.isEmpty)
        #expect(windows.failures.isEmpty)
        #expect(shownWindows.isEmpty)
        // The admission fence stays up after successful preparation.
        await windows.present(desk)
        #expect(factory.requested.count == 2)
        #expect(windows.models.isEmpty)
        #expect(shownWindows.isEmpty)
        let firstClient = try #require(factory.client(at: 0))
        let secondClient = try #require(factory.client(at: 1))
        #expect(await firstClient.disconnections == 1)
        #expect(await secondClient.disconnections == 1)
    }

    @Test(arguments: [false, true])
    func acceptedQuitFencesWindowsWhileLocalPreparationWaits(localPreparationFails: Bool) async throws {
        let factory = SuspendedWindowFactory(suspendFirst: 1)
        let windows = RemoteDeviceWindowModel(factory: factory)
        var shownWindows: [DeviceID] = []
        windows.showWindow = { shownWindows.append($0) }
        let desk = try savedDevice(seed: 28, label: "Pending")
        let studio = try savedDevice(seed: 29, label: "Active")
        let other = try savedDevice(seed: 30, label: "Not opened")
        let pending = Task { await windows.present(desk) }
        var started = factory.suspendedRequests.stream.makeAsyncIterator()
        _ = await started.next()
        await windows.open(studio)
        let active = try #require(windows.models[studio.deviceID])
        let activeClient = try #require(factory.client(at: 1))
        await active.connect()

        let preparing = AsyncStream<Void>.makeStream()
        let finishPreparation = AsyncStream<Void>.makeStream()
        let replies = AsyncStream<Bool>.makeStream()
        let response = AppDelegate.acceptQuit(remoteWindows: windows, prepareLocal: {
            preparing.continuation.yield()
            var finish = finishPreparation.stream.makeAsyncIterator()
            _ = await finish.next()
            if localPreparationFails { throw CancellationError() }
        }, reply: { replies.continuation.yield($0) })
        #expect(response == .terminateLater)
        var preparationStarted = preparing.stream.makeAsyncIterator()
        _ = await preparationStarted.next()

        await windows.present(studio)
        await windows.present(other)
        #expect(shownWindows.isEmpty)
        #expect(factory.requested.map(\.deviceID) == [desk.deviceID, studio.deviceID])
        #expect(windows.models[studio.deviceID] === active)
        #expect(await activeClient.disconnections == 0)

        if !localPreparationFails {
            factory.resolve(0)
            await pending.value
            #expect(windows.models[desk.deviceID] == nil)
            #expect(shownWindows.isEmpty)
        }
        finishPreparation.continuation.finish()
        var reply = replies.stream.makeAsyncIterator()
        let accepted = await reply.next()
        #expect(accepted == !localPreparationFails)

        if localPreparationFails {
            await windows.present(desk)
            let fresh = windows.models[desk.deviceID]
            #expect(fresh != nil)
            factory.resolve(0)
            await pending.value
            #expect(windows.models[desk.deviceID] === fresh)
            #expect(windows.models[studio.deviceID] === active)
            #expect(shownWindows == [desk.deviceID])
            #expect(await activeClient.disconnections == 0)
        } else {
            #expect(windows.models.isEmpty)
            #expect(await activeClient.disconnections == 1)
        }
        let lateClient = try #require(factory.client(at: 0))
        #expect(await lateClient.disconnections == 1)
    }

    @Test func anOldQuitTokenCannotReopenOrCloseWindowsDuringANewerQuit() async throws {
        let windows = RemoteDeviceWindowModel(factory: RecordingWindowFactory())
        let desk = try savedDevice(seed: 31, label: "Current")
        var shownWindows: [DeviceID] = []
        windows.showWindow = { shownWindows.append($0) }

        let first = try #require(windows.beginQuit())
        #expect(windows.cancelQuit(first))
        let active = try #require(await windows.open(desk))
        let second = try #require(windows.beginQuit())

        #expect(windows.beginQuit() == nil)
        #expect(!windows.cancelQuit(first))
        #expect(!(await windows.finishQuit(first)))
        await windows.present(desk)
        #expect(shownWindows.isEmpty)
        #expect(windows.models[desk.deviceID] === active)
        #expect(await windows.finishQuit(second))
        #expect(windows.models.isEmpty)
    }

    @Test func aLateClosedFactoryOpenCannotAffectANewerGeneration() async throws {
        let factory = SuspendedWindowFactory()
        let windows = RemoteDeviceWindowModel(factory: factory)
        var shownWindows: [DeviceID] = []
        windows.showWindow = { shownWindows.append($0) }
        let desk = try savedDevice(seed: 26, label: "Desk")

        let firstPresentation = Task { await windows.present(desk) }
        try await settle { factory.requested.count == 1 }
        await windows.close(desk.deviceID)

        let secondPresentation = Task { await windows.present(desk) }
        try await settle { factory.requested.count == 2 }
        #expect(factory.requested.count == 2)
        guard factory.requested.count == 2 else { return }

        // Publish the newer generation first, then let the closed generation
        // finish late. The late model may only close itself.
        factory.resolve(1)
        try await settle { windows.models[desk.deviceID] != nil }
        let current = try #require(windows.models[desk.deviceID])
        factory.resolve(0)
        await firstPresentation.value
        await secondPresentation.value

        #expect(windows.models[desk.deviceID] === current)
        #expect(shownWindows == [desk.deviceID])
        let lateClient = try #require(factory.client(at: 0))
        let currentClient = try #require(factory.client(at: 1))
        #expect(await lateClient.disconnections == 1)
        #expect(await currentClient.disconnections == 0)
    }

    @Test func aClosedPendingFactoryFailureIsNotPublished() async throws {
        let factory = SuspendedWindowFactory()
        let windows = RemoteDeviceWindowModel(factory: factory)
        let desk = try savedDevice(seed: 27, label: "Desk")

        let presentation = Task { await windows.open(desk) }
        try await settle { factory.requested.count == 1 }
        await windows.close(desk.deviceID)
        factory.fail(0, with: .identityChanged)
        #expect(await presentation.value == nil)

        #expect(windows.failure(for: desk.deviceID) == nil)
        #expect(windows.models.isEmpty)
    }

    private func savedDevice(seed: UInt8, label: String,
                             state: SavedDeviceState = .paired) throws -> SavedDevice {
        try SavedDevice(
            deviceID: try DeviceID(spkiSHA256: Data(repeating: seed, count: 32)),
            confirmedHostID: state == .paired ? UUID() : nil,
            label: label,
            endpoint: try LANEndpoint(address: "192.0.2.\(seed)", port: 4242, scope: nil),
            state: state)
    }

    private var syntheticProfile: TerminalProfile {
        TerminalProfile(font: .monospacedSystemFont(ofSize: 12, weight: .regular),
                        foreground: .white, background: .black, backgroundOpacity: 1,
                        cursor: nil, selection: nil, ansi: Array(repeating: .black, count: 16))
    }

    private func settle(_ condition: () async -> Bool) async throws {
        for _ in 0..<200 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Condition not met before the settle deadline")
    }
}

/// Test-only factory. It records the exact saved device resource used for each
/// device-keyed window and supplies the existing synthetic workspace client.
@MainActor
private final class RecordingWindowFactory: RemoteDeviceWindowFactory {
    let unavailableReason: String? = nil
    private(set) var requested: [SavedDevice] = []
    private(set) var clients: [DeviceID: WorkspaceClientFixture] = [:]
    var failure: RemoteConnectionFailure?
    var returnedDeviceID: DeviceID?

    func makeModel(for device: SavedDevice) async throws -> RemoteWorkspaceModel {
        requested.append(device)
        if let failure { throw failure }
        let client = WorkspaceClientFixture()
        clients[device.deviceID] = client
        return RemoteWorkspaceModel(deviceID: returnedDeviceID ?? device.deviceID, client: client)
    }

    func client(for id: DeviceID) -> WorkspaceClientFixture? { clients[id] }
}

/// Test-only factory whose device-specific creates stay suspended until the
/// test resolves them. A late model is connected so its exact release is
/// observable through the synthetic client.
@MainActor
private final class SuspendedWindowFactory: RemoteDeviceWindowFactory {
    let unavailableReason: String? = nil
    let suspendedRequests = AsyncStream<Void>.makeStream()
    private let suspendFirst: Int
    private(set) var requested: [SavedDevice] = []
    private(set) var clients: [WorkspaceClientFixture] = []
    private(set) var models: [RemoteWorkspaceModel] = []
    private var continuations: [CheckedContinuation<RemoteWorkspaceModel, Error>] = []

    init(suspendFirst: Int = .max) { self.suspendFirst = suspendFirst }

    func makeModel(for device: SavedDevice) async throws -> RemoteWorkspaceModel {
        requested.append(device)
        let client = WorkspaceClientFixture()
        let model = RemoteWorkspaceModel(deviceID: device.deviceID, client: client)
        clients.append(client)
        models.append(model)
        guard requested.count <= suspendFirst else { return model }
        let resolved = try await withCheckedThrowingContinuation { continuation in
            continuations.append(continuation)
            suspendedRequests.continuation.yield()
        }
        await model.connect()
        return resolved
    }

    func resolve(_ index: Int) {
        continuations[index].resume(returning: models[index])
    }

    func fail(_ index: Int, with failure: RemoteConnectionFailure) {
        continuations[index].resume(throwing: failure)
    }

    func client(at index: Int) -> WorkspaceClientFixture? { clients[index] }
}
#endif
