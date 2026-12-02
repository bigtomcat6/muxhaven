#if os(macOS)
import AppKit
import Synchronization
import SwiftUI
import SwiftTerm
import Testing
import MuxHavenCore
import MuxHavenHost
@testable import MuxHavenMac

@MainActor @Suite(.serialized)
struct RemoteWorkspaceTests {
    @Test(arguments: [RemoteConnectionFailure.identityChanged, .accessDenied, .unreachable, .timeout])
    func typedConnectionFailuresReachWorkspaceAndLocalizedRecovery(_ failure: RemoteConnectionFailure) async throws {
        let client = WorkspaceClientFixture()
        await client.setConnectionFailure(failure)
        let model = RemoteWorkspaceModel(deviceID: try DeviceID(spkiSHA256: Data(repeating: 8, count: 32)), client: client)
        await model.connect()
        #expect(model.state.connection == .failed(failure))
        #expect(Strings.remoteFailure(failure) != Strings.remoteUnavailable)
        await model.reconnect()
        #expect(model.state.connection == .failed(failure))
        await model.close()
    }

    @Test(arguments: [false, true]) func staleControlFailureCannotOverwriteNewSelection(release: Bool) async throws {
        let client = WorkspaceClientFixture()
        await client.holdControl()
        let model = RemoteWorkspaceModel(deviceID: try DeviceID(spkiSHA256: Data(repeating: 8, count: 32)), client: client)
        await model.connect()
        let session = try RemoteSessionDescriptor(hostID: UUID(), session: TerminalSession(title: "First", workingDirectory: "/remote", harness: .shell, process: .running))
        model.receiveCatalogue([session]); model.select(session.reference)
        let id = try await attach(session, to: model).id
        var state = RemoteClientState(); state.connection = .connected; state.synchronization[id] = .synchronized
        model.receive(state)
        let task = Task { if release { await model.releaseControl() } else { await model.requestControl() } }
        for _ in 0..<100 where await !client.controlEntered { try await Task.sleep(for: .milliseconds(5)) }
        try #require(await client.controlEntered)
        model.select(nil); model.select(session.reference)
        await client.failControl(); await task.value
        #expect(model.failure == nil)
        await model.close()
    }

    @Test func remoteOpenCloseNeverCallsOwnerMutations() async throws {
        let peer = try DeviceID(spkiSHA256: Data(repeating: 1, count: 32))
        let client = WorkspaceClientFixture()
        let model = RemoteWorkspaceModel(deviceID: peer, client: client)
        await model.connect()
        #expect(await client.connected == [peer])
        await model.close()
        #expect(await client.disconnections == 1)
        #expect(await client.ownerMutationCalls.isEmpty)
        #expect(!model.inputEnabled)
    }

    @Test func reconnectKeepsTheSingleStateAndCatalogueConsumersAlive() async throws {
        let client = WorkspaceClientFixture()
        let model = RemoteWorkspaceModel(deviceID: try DeviceID(spkiSHA256: Data(repeating: 4, count: 32)), client: client)
        await model.connect()
        try await Task.sleep(for: .milliseconds(10))
        await model.reconnect()
        let session = try RemoteSessionDescriptor(hostID: UUID(), session: TerminalSession(title: "After reconnect", workingDirectory: "/remote", harness: .shell, process: .running))
        var connected = RemoteClientState(); connected.connection = .connected
        client.stateSink.yield(connected); client.catalogueSink.yield([session])
        for _ in 0..<100 where model.state.connection != .connected || model.sessions.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(model.state.connection == .connected)
        #expect(model.sessions == [session])
        #expect(await client.connected.count == 2)
        await model.close()
    }

    @Test func disconnectClearsPendingUIInput() async throws {
        let client = WorkspaceClientFixture()
        let peer = try DeviceID(spkiSHA256: Data(repeating: 1, count: 32))
        let model = RemoteWorkspaceModel(deviceID: peer, client: client)
        await model.connect()
        let session = try RemoteSessionDescriptor(hostID: UUID(), session: TerminalSession(title: "Synthetic", workingDirectory: "/remote", harness: .shell, process: .running))
        model.receiveCatalogue([session]); model.select(session.reference)
        let attachment = try await attach(session, to: model).id
        let grant = ControlGrant(deviceID: peer, connectionID: UUID(), generation: UUID(), session: session.reference, attachmentID: attachment, epoch: UUID(), nextInputSequence: 1)
        var state = RemoteClientState(); state.connection = .connected
        state.control[attachment] = .controlling(grant)
        model.receive(state)
        #expect(!model.inputEnabled)
        state.synchronization[attachment] = .synchronized
        model.receive(state)
        #expect(model.inputEnabled && model.inputEpoch == grant.epoch)
        await model.close()
        #expect(!model.inputEnabled && model.inputEpoch == nil && model.attachmentID == nil)
        #expect(client.invalidated.contains(attachment))
    }

    @Test func reconnectClearsGrantAttachmentAndSelection() async throws {
        let client = WorkspaceClientFixture()
        let peer = try DeviceID(spkiSHA256: Data(repeating: 2, count: 32))
        let model = RemoteWorkspaceModel(deviceID: peer, client: client)
        await model.connect()
        let reference = RemoteSessionReference(hostID: UUID(), terminalID: TerminalSessionID())
        let session = try RemoteSessionDescriptor(hostID: reference.hostID,
            session: TerminalSession(title: "Synthetic", workingDirectory: "/remote", harness: .shell, process: .running))
        model.receiveCatalogue([session]); model.select(session.reference)
        let attachment = try await attach(session, to: model).id
        let grant = ControlGrant(deviceID: peer, connectionID: UUID(), generation: UUID(),
            session: session.reference, attachmentID: attachment, epoch: UUID(), nextInputSequence: 1)
        var state = RemoteClientState(); state.connection = .connected
        state.synchronization[attachment] = .synchronized
        state.control[attachment] = .controlling(grant)
        model.receive(state)
        #expect(model.inputEnabled)
        await model.reconnect()
        #expect(model.state.connection == .connecting)
        #expect(model.attachmentID == nil && model.selected == nil && !model.inputEnabled && model.inputEpoch == nil)
        #expect(client.invalidated.contains(attachment))
        #expect(await client.connected.count == 2)
        await model.close()
    }

    @Test func terminalHostRejectsUnqualifiedEventsEvenWithACurrentGrant() async throws {
        let client = WorkspaceClientFixture()
        let peer = try DeviceID(spkiSHA256: Data(repeating: 3, count: 32))
        let model = RemoteWorkspaceModel(deviceID: peer, client: client)
        await model.connect()
        let session = try RemoteSessionDescriptor(hostID: UUID(), session: TerminalSession(title: "Synthetic", workingDirectory: "/remote", harness: .shell, process: .running))
        model.receiveCatalogue([session]); model.select(session.reference)
        let epoch = model.selectionEpoch
        let host = RemoteWorkspaceTerminalHost(model: model, reference: session.reference, selectionEpoch: epoch)
        let attachment = try await host.attach(session.reference.terminalID)
        #expect(model.attachmentID == attachment.id)
        await #expect(throws: TerminalHostError.self) { try await host.sendInput([65], to: session.reference.terminalID) }
        #expect(client.enqueued.isEmpty)
        var state = RemoteClientState(); state.connection = .connected
        state.synchronization[attachment.id] = .synchronized
        model.receive(state)
        let grant = ControlGrant(deviceID: peer, connectionID: UUID(), generation: UUID(),
            session: session.reference, attachmentID: attachment.id, epoch: UUID(), nextInputSequence: 1)
        state.control[attachment.id] = .controlling(grant); model.receive(state)
        await client.setActiveEpoch(grant.epoch)
        let terminal = session.reference.terminalID
        await #expect(throws: TerminalHostError.self) { try await host.sendInput([65], to: terminal) }
        await #expect(throws: TerminalHostError.self) { try await host.resize(terminal, columns: 80, rows: 24) }
        await host.setFocus(attachment.id, focused: true)
        #expect(client.enqueued.isEmpty)
        let authorization = try #require(model.inputAuthorization(for: terminal))
        try await host.sendInput([66], to: terminal, authorization: authorization)
        await host.setFocus(UUID(), focused: false, authorization: authorization)
        await host.setFocus(attachment.id, focused: true, authorization: authorization)
        #expect(client.enqueued.map(\.event) == [.input(Data([66])), .focus(true)])
        await model.close()
    }

    @Test(arguments: [false, true], [false, true])
    func replacementWaitsForExactObsoleteAttachmentCleanup(pending: Bool, closesView: Bool) async throws {
        let client = WorkspaceClientFixture()
        let model = RemoteWorkspaceModel(deviceID: try DeviceID(spkiSHA256: Data(repeating: 9, count: 32)), client: client)
        await model.connect()
        let session = try RemoteSessionDescriptor(hostID: UUID(), session: TerminalSession(title: "Synthetic", workingDirectory: "/remote", harness: .shell, process: .running))
        let terminal = session.reference.terminalID
        model.receiveCatalogue([session]); model.select(session.reference)
        let old = RemoteWorkspaceTerminalHost(model: model, reference: session.reference, selectionEpoch: model.selectionEpoch)
        let (calls, supply) = AsyncStream<WorkspaceClientFixture.AttachmentCall>.makeStream()
        await client.recordAttachments(to: supply, holdAttach: pending)
        var events = calls.makeAsyncIterator()
        let first = Task { try await old.attach(terminal) }
        guard case .attach(let firstID) = await events.next() else { Issue.record("Expected first attach"); return }
        if !pending { #expect(try await first.value.id == firstID) }

        if closesView { old.close() }
        else { model.select(nil); model.select(session.reference) }
        let replacement = RemoteWorkspaceTerminalHost(model: model, reference: session.reference, selectionEpoch: model.selectionEpoch)
        let second = Task { try await replacement.attach(terminal) }
        if pending { await client.resolveAttach(firstID) }
        let next = await events.next()
        #expect(next == .detach(firstID))
        if next == .detach(firstID) {
            #expect(model.attachmentID == nil)
            #expect(client.invalidated.contains(firstID))
            await client.resolveDetach(firstID)
        } else if case .attach(let secondID) = next {
            // Let the fixture finish even if a regression sent the replacement first.
            await client.resolveAttach(secondID)
        }
        if pending {
            await #expect(throws: CancellationError.self) { _ = try await first.value }
        }
        if next == .detach(firstID) {
            guard case .attach(let secondID) = await events.next() else { Issue.record("Expected replacement attach"); return }
            await client.resolveAttach(secondID)
            #expect(try await second.value.id == secondID)
            #expect(model.attachmentID == secondID)
        }
        await client.finishAttachmentRecording()
        await model.close()
    }

    @Test func remoteCoordinatorLeavesMouseHandlingLocal() {
        let terminalID = TerminalSessionID()
        let host = EpochRecordingHost()
        let terminal = RemoteFocusTrackingTerminalView(frame: NSRect(x: 0, y: 0, width: 500, height: 180),
            font: .monospacedSystemFont(ofSize: 12, weight: .regular))
        let container = TerminalContainerView(terminal: terminal)
        let coordinator = TerminalAttachmentView.Coordinator(host: host, terminalID: terminalID,
            allowsInput: false, requiresInputAuthorization: true, onUnavailable: {}) { _ in }
        coordinator.attach(to: container)
        defer { coordinator.detach() }
        let content = "\u{1b}[?1000h\u{1b}[?1006h" + (0..<60).map { "Synthetic row \($0)\r\n" }.joined()
        terminal.feed(text: content)
        #expect(!terminal.allowMouseReporting)
        terminal.selectAll(nil)
        #expect(terminal.getSelection()?.contains("Synthetic row") == true)
        let before = terminal.scrollPosition
        terminal.scrollUp(lines: 10)
        #expect(terminal.scrollPosition < before)
        coordinator.setAllowsInput(true)
        #expect(!terminal.allowMouseReporting)
        let local = FocusTrackingTerminalView(frame: .zero, font: .monospacedSystemFont(ofSize: 12, weight: .regular))
        #expect(local.allowMouseReporting)
    }

    @Test func staleEventAuthorizationCannotInheritANewerGrant() async throws {
        let client = WorkspaceClientFixture()
        let peer = try DeviceID(spkiSHA256: Data(repeating: 5, count: 32))
        let model = RemoteWorkspaceModel(deviceID: peer, client: client)
        await model.connect()
        let session = try RemoteSessionDescriptor(hostID: UUID(), session: TerminalSession(title: "Synthetic", workingDirectory: "/remote", harness: .shell, process: .running))
        model.receiveCatalogue([session]); model.select(session.reference)
        let host = RemoteWorkspaceTerminalHost(model: model, reference: session.reference,
                                               selectionEpoch: model.selectionEpoch)
        let attachment = try await host.attach(session.reference.terminalID)
        var state = RemoteClientState(); state.connection = .connected
        state.synchronization[attachment.id] = .synchronized
        let first = ControlGrant(deviceID: peer, connectionID: UUID(), generation: UUID(),
            session: session.reference, attachmentID: attachment.id, epoch: UUID(), nextInputSequence: 1)
        state.control[attachment.id] = .controlling(first); model.receive(state)
        let stale = try #require(model.inputAuthorization(for: session.reference.terminalID))
        await client.setActiveEpoch(first.epoch)

        state.control[attachment.id] = .readOnly; model.receive(state)
        #expect(client.invalidated.contains(attachment.id))
        await client.setActiveEpoch(nil)
        let second = ControlGrant(deviceID: peer, connectionID: UUID(), generation: UUID(),
            session: session.reference, attachmentID: attachment.id, epoch: UUID(), nextInputSequence: 1)
        state.control[attachment.id] = .controlling(second); model.receive(state)
        await client.setActiveEpoch(second.epoch)
        await #expect(throws: RemoteInputPipeline.Failure.self) {
            try await host.sendInput([66], to: session.reference.terminalID,
                                     authorization: stale)
        }
        let current = try #require(model.inputAuthorization(for: session.reference.terminalID))
        try await host.sendInput([67], to: session.reference.terminalID,
                                 authorization: current)
        #expect(client.enqueued.map(\.event) == [.input(Data([67]))])
        #expect(client.enqueued.map(\.expectedEpoch) == [second.epoch])
        await model.close()
    }

    @Test func viewDropsUnscopedBytesAndCapturesSynchronousPasteAndFocus() async throws {
        let terminalID = TerminalSessionID()
        let host = EpochRecordingHost()
        let terminal = RemoteFocusTrackingTerminalView(
            frame: NSRect(x: 0, y: 0, width: 500, height: 300),
            font: .monospacedSystemFont(ofSize: 12, weight: .regular))
        let container = TerminalContainerView(terminal: terminal)
        let attachmentID = host.attachmentID
        let firstEpoch = UUID()
        var epoch = firstEpoch
        let (ready, signal) = AsyncStream<Void>.makeStream()
        let coordinator = TerminalAttachmentView.Coordinator(
            host: host, terminalID: terminalID, allowsInput: true,
            allowsLinkActivation: false, openLink: nil,
            inputAuthorization: { TerminalInputAuthorization(
                attachmentID: attachmentID, epoch: epoch) },
            requiresInputAuthorization: true,
            onUnavailable: {}) { event in
                if case .synchronized = event { signal.yield(()); signal.finish() }
            }
        coordinator.attach(to: container)
        await host.present()
        var iterator = ready.makeAsyncIterator()
        await iterator.next()
        coordinator.setAllowsInput(false)
        coordinator.sizeChanged(source: terminal, newCols: 120, newRows: 40)
        coordinator.setAllowsInput(true)
        // A raw delegate delivery has no native event scope, even when the grant is active.
        coordinator.send(source: container.terminal, data: [65])
        terminal.withAuthorizedPaste { terminal.pasteText("fixture") }
        coordinator.focusChanged(true)
        let secondEpoch = UUID(); epoch = secondEpoch
        coordinator.send(source: container.terminal, data: [66])
        coordinator.focusChanged(false)
        try await settle { await host.focusChanges.count == 2 }
        let recorded = await host.focusChanges
        #expect(recorded.map(\.authorization.epoch) == [firstEpoch, secondEpoch])
        #expect(recorded.map(\.focused) == [true, false])
        #expect(recorded.allSatisfy { $0.authorization.attachmentID == attachmentID })
        let inputs = await host.inputs
        #expect(inputs.map(\.bytes) == [Array("fixture".utf8)])
        #expect(inputs.map(\.authorization.epoch) == [firstEpoch])
        #expect(await host.unqualifiedInputs == 0)
        #expect(await host.unqualifiedFocuses == 0)
        #expect(await host.resizes.isEmpty)
        #expect(await host.unqualifiedResizes == 0)

        var opened: [String] = []
        let refusing = TerminalAttachmentView.Coordinator(
            host: host, terminalID: terminalID, allowsInput: false,
            allowsLinkActivation: false, openLink: { opened.append($0) },
            inputAuthorization: { nil }, requiresInputAuthorization: true,
            onUnavailable: {}) { _ in }
        refusing.requestOpenLink(source: container.terminal, link: "file:///tmp/remote-secret", params: [:])
        #expect(opened.isEmpty)
        let local = TerminalAttachmentView.Coordinator(
            host: host, terminalID: terminalID, allowsInput: true,
            allowsLinkActivation: true, openLink: { opened.append($0) },
            inputAuthorization: { nil }, requiresInputAuthorization: false,
            onUnavailable: {}) { _ in }
        local.requestOpenLink(source: container.terminal, link: "https://example.invalid/local", params: [:])
        #expect(opened == ["https://example.invalid/local"])

        coordinator.detach()
    }

    @Test func synchronousKeyEncodingsUseOnlyTheirDispatchGrant() async throws {
        let terminalID = TerminalSessionID()
        let host = EpochRecordingHost()
        let terminal = RemoteFocusTrackingTerminalView(
            frame: NSRect(x: 0, y: 0, width: 500, height: 300),
            font: .monospacedSystemFont(ofSize: 12, weight: .regular))
        let container = TerminalContainerView(terminal: terminal)
        let attachmentID = host.attachmentID
        var epoch = UUID()
        let (ready, signal) = AsyncStream<Void>.makeStream()
        let coordinator = TerminalAttachmentView.Coordinator(
            host: host, terminalID: terminalID, allowsInput: true,
            allowsLinkActivation: false, openLink: nil,
            inputAuthorization: { TerminalInputAuthorization(
                attachmentID: attachmentID, epoch: epoch) },
            requiresInputAuthorization: true,
            onUnavailable: {}) { event in
                if case .synchronized = event { signal.yield(()); signal.finish() }
            }
        coordinator.attach(to: container)
        terminal.terminalDelegate = coordinator
        await host.present()
        var iterator = ready.makeAsyncIterator()
        await iterator.next()
        defer { coordinator.detach() }

        let first = epoch
        let controlC = keyEvent("c", modifiers: .control, keyCode: 8)
        // The grant observed at native key dispatch is the one the encoded bytes carry,
        // even when the model's current grant changes before delivery.
        terminal.captureNativeKeyDispatch()
        let second = UUID(); epoch = second
        terminal.keyDown(with: controlC)
        terminal.nativeKeyDispatchDidFinish()

        let upArrow = String(UnicodeScalar(UInt32(NSUpArrowFunctionKey))!)
        terminal.captureNativeKeyDispatch()
        terminal.keyDown(with: keyEvent(upArrow, keyCode: 126))
        terminal.nativeKeyDispatchDidFinish()

        // A callback outside a native key dispatch has no authority, even with an active grant.
        terminal.insertText("z", replacementRange: NSRange(location: 0, length: 0))
        terminal.keyDown(with: controlC)

        try await settle { await host.inputs.count == 2 }
        try await Task.sleep(for: .milliseconds(50))
        let inputs = await host.inputs
        #expect(inputs.map(\.bytes) == [[3], [27, 91, 65]])
        #expect(inputs.map(\.authorization.epoch) == [first, second])
        #expect(inputs.allSatisfy { $0.authorization.attachmentID == attachmentID })
        #expect(await host.unqualifiedInputs == 0)
    }

    @Test func readOnlyCompositionCannotSurviveAGrantAndCannotCommit() async throws {
        let terminalID = TerminalSessionID()
        let host = EpochRecordingHost()
        let terminal = RemoteFocusTrackingTerminalView(
            frame: NSRect(x: 0, y: 0, width: 500, height: 300),
            font: .monospacedSystemFont(ofSize: 12, weight: .regular))
        // Composition cleanup must not wake a real input context in this isolated fixture.
        terminal.inputContexts.context = { _ in nil }
        let container = TerminalContainerView(terminal: terminal)
        let attachmentID = host.attachmentID
        let epoch = UUID()
        let (ready, signal) = AsyncStream<Void>.makeStream()
        let coordinator = TerminalAttachmentView.Coordinator(
            host: host, terminalID: terminalID, allowsInput: true,
            allowsLinkActivation: false, openLink: nil,
            inputAuthorization: { TerminalInputAuthorization(
                attachmentID: attachmentID, epoch: epoch) },
            requiresInputAuthorization: true,
            onUnavailable: {}) { event in
                if case .synchronized = event { signal.yield(()); signal.finish() }
            }
        coordinator.attach(to: container)
        terminal.terminalDelegate = coordinator
        await host.present()
        var iterator = ready.makeAsyncIterator()
        await iterator.next()

        coordinator.setAllowsInput(false)
        let markedRange = NSRange(location: 1, length: 0)
        terminal.setMarkedText("あ", selectedRange: markedRange,
                               replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(terminal.hasMarkedText())
        // The grant arrives while the composition is still buffered: it belongs to no grant.
        coordinator.setAllowsInput(true)
        #expect(!terminal.hasMarkedText())
        terminal.insertText("あ", replacementRange: markedRange)

        // Detach releases a composition started without authority as well.
        coordinator.setAllowsInput(false)
        terminal.setMarkedText("い", selectedRange: markedRange,
                               replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(terminal.hasMarkedText())
        coordinator.detach()
        #expect(!terminal.hasMarkedText())

        try await Task.sleep(for: .milliseconds(50))
        #expect(await host.inputs.isEmpty)
        #expect(await host.unqualifiedInputs == 0)
    }

    @Test func compositionCommitRequiresTheGrantItBeganUnder() async throws {
        let terminalID = TerminalSessionID()
        let host = EpochRecordingHost()
        let terminal = RemoteFocusTrackingTerminalView(
            frame: NSRect(x: 0, y: 0, width: 500, height: 300),
            font: .monospacedSystemFont(ofSize: 12, weight: .regular))
        terminal.inputContexts.context = { _ in nil }
        let container = TerminalContainerView(terminal: terminal)
        let attachmentID = host.attachmentID
        var epoch = UUID()
        let (ready, signal) = AsyncStream<Void>.makeStream()
        let coordinator = TerminalAttachmentView.Coordinator(
            host: host, terminalID: terminalID, allowsInput: true,
            allowsLinkActivation: false, openLink: nil,
            inputAuthorization: { TerminalInputAuthorization(
                attachmentID: attachmentID, epoch: epoch) },
            requiresInputAuthorization: true,
            onUnavailable: {}) { event in
                if case .synchronized = event { signal.yield(()); signal.finish() }
            }
        coordinator.attach(to: container)
        terminal.terminalDelegate = coordinator
        await host.present()
        var iterator = ready.makeAsyncIterator()
        await iterator.next()
        defer { coordinator.detach() }

        let markedRange = NSRange(location: 1, length: 0)
        terminal.setMarkedText("あ", selectedRange: markedRange,
                               replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(terminal.hasMarkedText())
        let second = UUID(); epoch = second
        // A later key dispatch must not lend its (new) grant to the buffered composition.
        terminal.captureNativeKeyDispatch()
        terminal.insertText("あ", replacementRange: markedRange)
        terminal.nativeKeyDispatchDidFinish()
        #expect(!terminal.hasMarkedText())

        // The same composition lifetime under one unchanged grant still commits normally.
        terminal.setMarkedText("い", selectedRange: markedRange,
                               replacementRange: NSRange(location: NSNotFound, length: 0))
        terminal.insertText("い", replacementRange: markedRange)
        try await settle { await host.inputs.count == 1 }
        try await Task.sleep(for: .milliseconds(50))
        let inputs = await host.inputs
        #expect(inputs.map(\.bytes) == [Array("い".utf8)])
        #expect(inputs.map(\.authorization.epoch) == [second])
        #expect(await host.unqualifiedInputs == 0)
    }

    @Test func closingTheRemoteWindowClosesTheWorkspace() async throws {
        _ = NSApplication.shared
        let client = WorkspaceClientFixture()
        let model = RemoteWorkspaceModel(deviceID: try DeviceID(spkiSHA256: Data(repeating: 7, count: 32)),
                                         client: client)
        let view = RemoteWorkspaceView(model: model, profile: TerminalProfile(
            font: .monospacedSystemFont(ofSize: 12, weight: .regular),
            foreground: .white, background: .black, backgroundOpacity: 1,
            cursor: nil, selection: nil, ansi: Array(repeating: .black, count: 16)))
        let hosting = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 480),
                              styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.orderFront(nil)
        hosting.layoutSubtreeIfNeeded()
        try await settle { await client.connected.count == 1 }
        window.close()
        try await settle { await client.disconnections == 1 }
        #expect(!model.inputEnabled)
    }

    @Test func terminalHostOwnerMutationsRemainUnavailable() async throws {
        let model = RemoteWorkspaceModel(deviceID: try DeviceID(spkiSHA256: Data(repeating: 6, count: 32)), client: WorkspaceClientFixture())
        let reference = RemoteSessionReference(hostID: UUID(), terminalID: TerminalSessionID())
        let host = RemoteWorkspaceTerminalHost(model: model, reference: reference, selectionEpoch: UUID())
        #expect(await host.sessions().isEmpty)
        await #expect(throws: TerminalHostError.self) {
            _ = try await host.create(TerminalLaunchSpec(executable: "/bin/cat", workingDirectory: "/tmp", title: "Synthetic", harness: .shell))
        }
        await #expect(throws: TerminalHostError.self) { try await host.preview(reference.terminalID, lines: 10) }
        await #expect(throws: RepositoryProblem.self) { _ = try await host.repositorySnapshot(at: "/remote") }
        await #expect(throws: RepositoryProblem.self) { _ = try await host.repositoryDiff(at: "/remote", path: "a", side: .unstaged) }
    }

    @Test func readOnlyMouseSelectionCopyAndScrollStayLocal() async throws {
        _ = NSApplication.shared
        let terminal = FocusTrackingTerminalView(frame: .zero, font: .monospacedSystemFont(ofSize: 12, weight: .regular))
        let container = TerminalContainerView(terminal: terminal)
        let window = nativeWindow(container, title: "Synthetic read-only terminal fixture")
        defer { window.close() }
        let content = "\u{1b}[?1000h\u{1b}[?1006h" + (0..<60).map { "Synthetic row \($0)\r\n" }.joined()
        terminal.feed(byteArray: Array(content.utf8)[...])
        await nativeSettle(container)
        terminal.selectAll(nil)
        #expect(terminal.getSelection()?.contains("Synthetic row") == true)
        let before = terminal.scrollPosition
        terminal.scrollUp(lines: 10)
        #expect(terminal.scrollPosition < before)
        window.makeFirstResponder(terminal)
        #expect(window.firstResponder === terminal)
        let field = NSTextField(string: "Native field fixture")
        container.addSubview(field)
        #expect(window.makeFirstResponder(field))
        #expect(window.firstResponder !== terminal)
        field.removeFromSuperview()
    }

    private func nativeWindow(_ content: NSView, title: String) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 760), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.title = title; window.contentView = content
        window.orderFront(nil)
        return window
    }
    private func nativeSettle(_ view: NSView) async {
        for _ in 0..<8 { view.layoutSubtreeIfNeeded(); try? await Task.sleep(for: .milliseconds(15)) }
    }
    private func attach(_ session: RemoteSessionDescriptor, to model: RemoteWorkspaceModel) async throws -> TerminalAttachment {
        try await RemoteWorkspaceTerminalHost(model: model, reference: session.reference,
                                              selectionEpoch: model.selectionEpoch).attach(session.reference.terminalID)
    }
    private func settle(_ condition: () async -> Bool) async throws {
        for _ in 0..<200 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Condition not met before the settle deadline")
    }
    private func keyEvent(_ characters: String,
                          modifiers: NSEvent.ModifierFlags = [],
                          keyCode: UInt16 = 0) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0,
                         context: nil, characters: characters,
                         charactersIgnoringModifiers: characters,
                         isARepeat: false, keyCode: keyCode)!
    }
}

/// External network boundary only. Owner methods deliberately fail visibly if workspace code
/// ever broadens its dependency to TerminalHost. No transport/authentication is simulated here.
actor WorkspaceClientFixture: RemoteWorkspaceClient {
    nonisolated let catalogue: AsyncStream<[RemoteSessionDescriptor]>
    nonisolated let catalogueSink: AsyncStream<[RemoteSessionDescriptor]>.Continuation
    nonisolated let state: AsyncStream<RemoteClientState>
    nonisolated let stateSink: AsyncStream<RemoteClientState>.Continuation
    struct Enqueued: Equatable, Sendable {
        let event: RemoteInputEvent
        let attachmentID: UUID
        let expectedEpoch: UUID
    }
    private struct InputState: Sendable {
        var activeEpoch: UUID?
        var enqueued: [Enqueued] = []
        var invalidated: [UUID] = []
    }
    var connected: [DeviceID] = []
    var disconnections = 0
    var ownerMutationCalls: [String] = []
    private nonisolated let inputState = Mutex(InputState())
    nonisolated var enqueued: [Enqueued] { inputState.withLock { $0.enqueued } }
    nonisolated var invalidated: [UUID] { inputState.withLock { $0.invalidated } }
    init() { (catalogue, catalogueSink) = AsyncStream.makeStream(); (state, stateSink) = AsyncStream.makeStream() }
    private var connectionFailure: RemoteConnectionFailure?
    func setConnectionFailure(_ failure: RemoteConnectionFailure) { connectionFailure = failure }
    func setActiveEpoch(_ epoch: UUID?) { inputState.withLock { $0.activeEpoch = epoch } }
    func connect(deviceID: DeviceID) async throws {
        connected.append(deviceID)
        if let connectionFailure {
            var value = RemoteClientState(); value.connection = .failed(connectionFailure); stateSink.yield(value)
            throw connectionFailure
        }
    }
    func disconnect() async {
        disconnections += 1
        inputState.withLock { state in
            state.activeEpoch = nil
            state.enqueued.removeAll()
        }
    }
    private var held = false
    var controlEntered = false
    private var controlWaiter: CheckedContinuation<Void, Error>?
    func holdControl() async { held = true }
    func failControl() async { controlWaiter?.resume(throwing: RemoteConnectionFailure.accessDenied); controlWaiter = nil }
    private func controlBoundary() async throws {
        if held { controlEntered = true; try await withCheckedThrowingContinuation { controlWaiter = $0 } }
    }
    func requestControl(attachmentID: UUID) async throws -> ControlRequest { try await controlBoundary(); throw RemoteConnectionFailure.accessDenied }
    func releaseControl(attachmentID: UUID) async throws { try await controlBoundary() }
    enum AttachmentCall: Equatable, Sendable { case attach(UUID), detach(UUID) }
    private var attachmentCalls: AsyncStream<AttachmentCall>.Continuation?
    private var holdAttach = false
    private var pendingAttachments: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var pendingDetaches: [UUID: CheckedContinuation<Void, Never>] = [:]
    func recordAttachments(to calls: AsyncStream<AttachmentCall>.Continuation, holdAttach: Bool) {
        attachmentCalls = calls; self.holdAttach = holdAttach
    }
    func resolveAttach(_ id: UUID) { pendingAttachments.removeValue(forKey: id)?.resume() }
    func resolveDetach(_ id: UUID) { pendingDetaches.removeValue(forKey: id)?.resume() }
    func finishAttachmentRecording() {
        attachmentCalls?.finish(); attachmentCalls = nil; holdAttach = false
        for id in Array(pendingAttachments.keys) { resolveAttach(id) }
        for id in Array(pendingDetaches.keys) { resolveDetach(id) }
    }
    func attach(_ id: TerminalSessionID) async throws -> TerminalAttachment {
        let value = TerminalAttachment(terminalID: id, updates: AsyncStream { $0.finish() }, controlling: false)
        if holdAttach {
            await withCheckedContinuation {
                pendingAttachments[value.id] = $0
                attachmentCalls?.yield(.attach(value.id))
            }
        } else { attachmentCalls?.yield(.attach(value.id)) }
        return value
    }
    func detach(_ attachmentID: UUID) async {
        guard let attachmentCalls else { return }
        await withCheckedContinuation {
            pendingDetaches[attachmentID] = $0
            attachmentCalls.yield(.detach(attachmentID))
        }
    }
    nonisolated func enqueue(_ event: RemoteInputEvent, attachmentID: UUID,
                             expectedEpoch: UUID) throws {
        try inputState.withLock { state in
            guard expectedEpoch == state.activeEpoch else {
                throw RemoteInputPipeline.Failure.invalidated
            }
            state.enqueued.append(Enqueued(event: event, attachmentID: attachmentID,
                                           expectedEpoch: expectedEpoch))
        }
    }
    nonisolated func invalidateInput(_ attachmentID: UUID) {
        inputState.withLock { $0.invalidated.append(attachmentID) }
    }
}

/// Records only the fenced path. Unqualified input must never be accepted from a view that
/// requires event-time authorization.
private actor EpochRecordingHost: AuthorizedInputTerminalHost {
    struct Input: Equatable, Sendable {
        let bytes: [UInt8]
        let authorization: TerminalInputAuthorization
    }
    struct Resize: Equatable, Sendable {
        let columns: Int
        let rows: Int
        let authorization: TerminalInputAuthorization
    }
    struct Focus: Equatable, Sendable {
        let attachmentID: UUID
        let focused: Bool
        let authorization: TerminalInputAuthorization
    }
    let attachmentID = UUID()
    private(set) var inputs: [Input] = []
    private(set) var resizes: [Resize] = []
    private(set) var focusChanges: [Focus] = []
    private(set) var unqualifiedInputs = 0
    private(set) var unqualifiedResizes = 0
    private(set) var unqualifiedFocuses = 0
    nonisolated let updates: AsyncStream<PresentationUpdate>
    private let feed: AsyncStream<PresentationUpdate>.Continuation

    init() {
        (updates, feed) = AsyncStream<PresentationUpdate>.makeStream()
    }
    func present() { feed.yield(.bytes([])) }
    func attach(_ id: TerminalSessionID) async throws -> TerminalAttachment {
        return TerminalAttachment(id: attachmentID, terminalID: id, updates: updates)
    }
    func detach(_ attachmentID: UUID) { feed.finish() }
    func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) async throws {
        unqualifiedInputs += 1
        throw TerminalHostError.notRunning
    }
    func sendInput(_ bytes: [UInt8], to id: TerminalSessionID,
                   authorization: TerminalInputAuthorization) async throws {
        inputs.append(Input(bytes: bytes, authorization: authorization))
    }
    func resize(_ id: TerminalSessionID, columns: Int, rows: Int) async throws {
        unqualifiedResizes += 1
        throw TerminalHostError.notRunning
    }
    func resize(_ id: TerminalSessionID, columns: Int, rows: Int,
                authorization: TerminalInputAuthorization) async throws {
        resizes.append(Resize(columns: columns, rows: rows, authorization: authorization))
    }
    func setFocus(_ attachmentID: UUID, focused: Bool) async {
        unqualifiedFocuses += 1
    }
    func setFocus(_ attachmentID: UUID, focused: Bool,
                  authorization: TerminalInputAuthorization) async {
        focusChanges.append(Focus(attachmentID: attachmentID, focused: focused,
                                  authorization: authorization))
    }
    func create(_ spec: TerminalLaunchSpec) throws -> TerminalSession {
        throw TerminalHostError.notRunning
    }
    func sessions() -> [TerminalSession] { [] }
    func terminate(_ id: TerminalSessionID) {}
    func forget(_ id: TerminalSessionID) {}
    func preview(_ id: TerminalSessionID, lines: Int) -> [String] { [] }
    func sessionUpdates() -> AsyncStream<[TerminalSession]> { AsyncStream { $0.finish() } }
    func setAppearance(_ appearance: TerminalAppearance) {}
}
#endif
