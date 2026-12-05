#if os(macOS)
import Foundation
import Observation
import MuxHavenCore
import MuxHavenHost

/// Narrow client boundary for one remote workspace. It deliberately omits every owner mutation
/// (create, terminate, metadata, repository, appearance and Host control); the Host client and
/// a future transport adapter implement this protocol without exposing privileged owner methods.
protocol RemoteWorkspaceClient: Sendable {
    var catalogue: AsyncStream<[RemoteSessionDescriptor]> { get }
    var state: AsyncStream<RemoteClientState> { get }
    func connect(deviceID: DeviceID) async throws
    func disconnect() async
    func attach(_ id: TerminalSessionID) async throws -> TerminalAttachment
    func detach(_ attachmentID: UUID) async
    /// Synchronous event admission. The epoch is the one the view observed when it produced the
    /// event, so an event queued before a revoke/reconnect/re-grant cannot be admitted afterwards.
    func enqueue(_ event: RemoteInputEvent, attachmentID: UUID, expectedEpoch: UUID) throws
    /// Synchronous local barrier. Closing, reconnecting or replacing an attachment discards its
    /// queued input immediately, without waiting for an actor hop.
    func invalidateInput(_ attachmentID: UUID)
    func requestControl(attachmentID: UUID) async throws -> ControlRequest
    func releaseControl(attachmentID: UUID) async throws
}
extension LANDeviceClient: RemoteWorkspaceClient {
    nonisolated func enqueue(_ event: RemoteInputEvent, attachmentID: UUID,
                             expectedEpoch: UUID) throws {
        try enqueue(event, attachmentID: attachmentID,
                    expectedEpoch: Optional(expectedEpoch))
    }
}

@MainActor @Observable
final class RemoteWorkspaceModel {
    nonisolated let deviceID: DeviceID
    nonisolated let client: any RemoteWorkspaceClient
    var label = ""
    private(set) var sessions: [RemoteSessionDescriptor] = []
    private(set) var selected: RemoteSessionReference?
    private(set) var selectionEpoch = UUID()
    private(set) var attachmentID: UUID?
    private(set) var state = RemoteClientState()
    var selectedSession: RemoteSessionDescriptor? { sessions.first { $0.reference == selected } }
    private(set) var failure: String?
    private var observingState: Task<Void, Never>?
    private var observingCatalogue: Task<Void, Never>?
    private var lifetime = UUID()
    private var started = false
    // One selected renderer. Hold its slot from the attach request through exact detach completion,
    // including when selection moves away and back before the old request returns.
    @ObservationIgnored private var attachmentOwner: UUID?
    @ObservationIgnored private var attachmentCleanup: Task<Void, Never>?
    @ObservationIgnored private var attachmentWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var reconnecting = false
    var control: RemoteClientState.Control {
        attachmentID.flatMap { state.control[$0] } ?? .readOnly
    }
    var inputEpoch: UUID? { selected.flatMap { inputAuthorization(for: $0.terminalID)?.epoch } }
    var inputEnabled: Bool { inputEpoch != nil }

    /// The exact attachment/grant pair to bind to an event produced by the view right now.
    /// An event that later reaches the client after a revoke/re-grant carries this old pair and
    /// is refused instead of inheriting the newer grant.
    func inputAuthorization(for terminalID: TerminalSessionID) -> TerminalInputAuthorization? {
        guard let selected, selected.terminalID == terminalID,
              state.connection == .connected, let attachmentID,
              state.synchronization[attachmentID] == .synchronized,
              let grant = control.grant, grant.attachmentID == attachmentID,
              grant.session == selected else { return nil }
        return TerminalInputAuthorization(attachmentID: attachmentID, epoch: grant.epoch)
    }

    var synchronized: Bool { attachmentID.flatMap { state.synchronization[$0] } == .synchronized }
    init(deviceID: DeviceID, client: any RemoteWorkspaceClient) { self.deviceID = deviceID; self.client = client }
    static func windowKey(for deviceID: DeviceID) -> DeviceID { deviceID }
    func connect() async {
        guard !started, !Task.isCancelled else { return }
        started = true; failure = nil
        let token = UUID(); lifetime = token
        state.connection = .connecting
        observingState = Task { [weak self, client] in
            for await value in client.state {
                guard let self, self.lifetime == token, !Task.isCancelled else { break }
                self.receive(value)
            }
        }
        observingCatalogue = Task { [weak self, client] in
            for await value in client.catalogue {
                guard let self, self.lifetime == token, !Task.isCancelled else { break }
                self.receiveCatalogue(value)
            }
        }
        do { try await client.connect(deviceID: deviceID) }
        catch {
            guard lifetime == token else { return }
            state.connection = .failed(error as? RemoteConnectionFailure ?? .localUnavailable)
        }
    }
    /// Synchronous barrier for window teardown, before any task hop can deliver an older event.
    func invalidateInput() {
        if let attachmentID { client.invalidateInput(attachmentID) }
    }
    func close() async {
        guard started else { return }
        closeCurrentAttachment()
        started = false; lifetime = UUID(); selectionEpoch = UUID()
        observingState?.cancel(); observingState = nil
        observingCatalogue?.cancel(); observingCatalogue = nil
        attachmentID = nil; selected = nil; sessions = []; failure = nil; state = RemoteClientState()
        await client.disconnect()
    }
    func reconnect() async {
        guard started else { await connect(); return }
        guard !reconnecting else { return }
        reconnecting = true; defer { reconnecting = false }
        let token = lifetime
        closeCurrentAttachment()
        attachmentID = nil; selected = nil; selectionEpoch = UUID(); sessions = []; failure = nil
        state = RemoteClientState(); state.connection = .connecting
        // Keep the single consumer of each client stream across reconnect; cancellation is
        // reserved for final close. A fresh connect is read-only and restores no authority.
        await client.disconnect()
        guard started, lifetime == token, !Task.isCancelled else { return }
        do { try await client.connect(deviceID: deviceID) }
        catch {
            guard lifetime == token else { return }
            state.connection = .failed(error as? RemoteConnectionFailure ?? .localUnavailable)
        }
    }
    func select(_ reference: RemoteSessionReference?) {
        guard reference != selected else { return }
        guard reference == nil || sessions.contains(where: { $0.reference == reference }) else { return }
        closeCurrentAttachment()
        attachmentID = nil; failure = nil; selected = reference; selectionEpoch = UUID()
    }
    func receiveCatalogue(_ records: [RemoteSessionDescriptor]) {
        sessions = records
        if let selected, !records.contains(where: { $0.reference == selected }) { select(nil) }
    }
    func receive(_ value: RemoteClientState) {
        let previousEpoch = inputEpoch
        let previousAttachment = attachmentID
        state = value
        if previousEpoch != nil && inputEpoch == nil {
            // The grant disappeared before this state snapshot. Drop the reservoir immediately;
            // the client's own grant transition also invalidates it, and this barrier closes the
            // interval while that asynchronous teardown is still arriving.
            if let previousAttachment { client.invalidateInput(previousAttachment) }
            failure = Strings.remoteControlLost
        }
        if inputEpoch != nil && inputEpoch != previousEpoch { failure = nil }
    }
    func attach(terminalHost: RemoteWorkspaceTerminalHost) async throws -> TerminalAttachment {
        func isCurrent() -> Bool {
            started && selected == terminalHost.reference && selectionEpoch == terminalHost.selectionEpoch
                && !terminalHost.closed && !Task.isCancelled
        }
        while attachmentOwner != nil {
            guard isCurrent(), attachmentOwner != terminalHost.owner else { throw CancellationError() }
            await withCheckedContinuation { attachmentWaiters.append($0) }
        }
        guard isCurrent() else { throw CancellationError() }
        let terminalID = terminalHost.reference.terminalID
        attachmentOwner = terminalHost.owner
        let value: TerminalAttachment
        do { value = try await client.attach(terminalID) }
        catch { finishAttachment(); throw error }

        guard isCurrent(), value.terminalID == terminalID else {
            client.invalidateInput(value.id)
            await client.detach(value.id)
            finishAttachment()
            if value.terminalID != terminalID { throw TerminalHostError.unknownTerminal }
            throw CancellationError()
        }
        attachmentID = value.id
        return value
    }

    func ownsAttachment(_ id: UUID, owner: UUID) -> Bool {
        attachmentOwner == owner && attachmentID == id
    }

    func closeAttachment(owner: UUID) {
        guard attachmentOwner == owner else { return }
        closeCurrentAttachment()
    }

    private func closeCurrentAttachment() {
        guard let attachmentID else { return } // A pending result checks the selection and view lifetime before publication.
        client.invalidateInput(attachmentID)
        self.attachmentID = nil
        attachmentCleanup = Task { [client] in
            await client.detach(attachmentID)
            finishAttachment()
        }
    }

    func detach(_ id: UUID, owner: UUID) async {
        guard attachmentOwner == owner else { return }
        if attachmentID == id { closeCurrentAttachment() }
        await attachmentCleanup?.value
    }

    private func finishAttachment() {
        attachmentOwner = nil
        attachmentCleanup = nil
        let waiters = attachmentWaiters
        attachmentWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
    func inputFailed() { failure = Strings.remoteInputRejected }
    func unavailable() {
        closeCurrentAttachment()
        failure = Strings.remoteUnavailable
    }
    func requestControl() async {
        guard let attachmentID, synchronized, !inputEnabled else { return }
        let token = lifetime, selection = selectionEpoch
        do { _ = try await client.requestControl(attachmentID: attachmentID) }
        catch {
            guard started, lifetime == token, selectionEpoch == selection, self.attachmentID == attachmentID else { return }
            failure = Strings.remoteFailure(error as? RemoteConnectionFailure ?? .localUnavailable)
        }
    }
    func releaseControl() async {
        guard let attachmentID else { return }
        let token = lifetime, selection = selectionEpoch
        // Disable UI and the synchronous reservoir before awaiting the client.
        client.invalidateInput(attachmentID)
        state.control[attachmentID] = .readOnly
        do { try await client.releaseControl(attachmentID: attachmentID) }
        catch {
            guard started, lifetime == token, selectionEpoch == selection, self.attachmentID == attachmentID else { return }
            failure = Strings.remoteFailure(error as? RemoteConnectionFailure ?? .localUnavailable)
        }
    }
}

/// Adapts one narrow remote client to the existing `TerminalHost` attachment contract used by
/// `TerminalAttachmentView`. Every owner mutation fails visibly; only the read-only
/// attach/input/detach path is forwarded, and input remains gated on the correlated grant.
@MainActor
final class RemoteWorkspaceTerminalHost: TerminalHost {
    let model: RemoteWorkspaceModel
    let reference: RemoteSessionReference
    let selectionEpoch: UUID
    let owner = UUID()
    private(set) var closed = false

    init(model: RemoteWorkspaceModel, reference: RemoteSessionReference, selectionEpoch: UUID) {
        self.model = model
        self.reference = reference
        self.selectionEpoch = selectionEpoch
    }

    func close() {
        closed = true
        model.closeAttachment(owner: owner)
    }

    func attach(_ id: TerminalSessionID) async throws -> TerminalAttachment {
        guard id == reference.terminalID else { throw TerminalHostError.unknownTerminal }
        return try await model.attach(terminalHost: self)
    }
    func detach(_ attachmentID: UUID) async { await model.detach(attachmentID, owner: owner) }
    func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) async throws {
        throw TerminalHostError.notRunning
    }
    func sendInput(_ bytes: [UInt8], to id: TerminalSessionID,
                   authorization: TerminalInputAuthorization) async throws {
        try admit(.input(Data(bytes)), to: id, authorization: authorization)
    }
    func resize(_ id: TerminalSessionID, columns: Int, rows: Int) async throws {
        throw TerminalHostError.notRunning
    }
    func resize(_ id: TerminalSessionID, columns: Int, rows: Int,
                authorization: TerminalInputAuthorization) async throws {
        try admit(.resize(try TerminalGrid(columns: columns, rows: rows)),
                  to: id, authorization: authorization)
    }
    func setFocus(_ attachmentID: UUID, focused: Bool) async { /* No event-time authorization. */ }
    func setFocus(_ attachmentID: UUID, focused: Bool,
                  authorization: TerminalInputAuthorization) async {
        guard attachmentID == authorization.attachmentID else { return }
        // Focus is advisory; an expired grant is expected during revoke or teardown.
        try? admit(.focus(focused), to: reference.terminalID, authorization: authorization)
    }
    /// The client's synchronous ingress resolves this exact attachment/epoch under one lock.
    /// A queued event from before a revoke, reconnect or re-grant is refused there, not applied
    /// against whatever grant happens to be current when it arrives.
    private func admit(_ event: RemoteInputEvent, to id: TerminalSessionID,
                       authorization: TerminalInputAuthorization) throws {
        guard reference.terminalID == id else { throw TerminalHostError.unknownTerminal }
        guard !closed, model.ownsAttachment(authorization.attachmentID, owner: owner) else {
            throw TerminalHostError.notRunning
        }
        try model.client.enqueue(event, attachmentID: authorization.attachmentID,
                                 expectedEpoch: authorization.epoch)
    }
    func runtimeInfo() async -> HostRuntimeInfo? { nil }
    func createWorktree(_ request: WorktreeCreation, operationID: UUID) async throws -> GitWorktree { throw RepositoryProblem.unsupported }
    func worktrees(at directory: String) async throws -> [GitWorktree] { throw RepositoryProblem.unsupported }
    func repositorySnapshot(at directory: String) async throws -> RepositorySnapshot { throw RepositoryProblem.unsupported }
    func repositoryDiff(at directory: String, path: String, side: GitDiffSide) async throws -> GitDiffPreview { throw RepositoryProblem.unsupported }
    func create(_ spec: TerminalLaunchSpec) async throws -> TerminalSession { throw TerminalHostError.notRunning }
    func sessions() async -> [TerminalSession] { [] }
    func mutateMetadata(_ id: TerminalSessionID, mutation: SessionMetadataMutation) async throws { throw TerminalHostError.notRunning }
    func availabilityProblem() async -> String? { nil }
    func updateMetadata(_ id: TerminalSessionID, metadata: SessionMetadata) async throws { throw TerminalHostError.notRunning }
    func recover(_ id: TerminalSessionID, configuration: OpenCodeConfigurationReference?, operationID: UUID, target: OpenCodeResumeContext?, newConversation: Bool) async throws -> TerminalSession { throw TerminalHostError.notRunning }
    func terminateForQuit(_ ids: [TerminalSessionID]) async throws { throw TerminalHostError.notRunning }
    func takeControl(_ id: TerminalSessionID) async throws { throw TerminalHostError.notRunning }
    func loadMoreHistory() async {}
    func moreHistoryAvailable() async -> Bool { false }
    func terminate(_ id: TerminalSessionID) async throws { throw TerminalHostError.notRunning }
    func forget(_ id: TerminalSessionID) async throws { throw TerminalHostError.notRunning }
    func preview(_ id: TerminalSessionID, lines: Int) async throws -> [String] { throw TerminalHostError.notRunning }
    func sessionUpdates() async -> AsyncStream<[TerminalSession]> { AsyncStream { $0.finish() } }
    func setAppearance(_ appearance: TerminalAppearance) { /* Not forwarded: remote appearance is not a granted operation. */ }
}
extension RemoteWorkspaceTerminalHost: AuthorizedInputTerminalHost {}
#endif
