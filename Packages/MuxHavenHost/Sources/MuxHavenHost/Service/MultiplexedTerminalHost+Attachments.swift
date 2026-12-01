#if canImport(Darwin)
import Foundation
import MuxHavenCore

/// Virtual attachments for `MultiplexedTerminalHost`.
///
/// Each client attachment is a facade-owned identity mapped to exactly one
/// owner's real child attachment. The child ID, native-tab bridge, layout
/// generation and controlling grant stay inside this actor: one owner's grant is
/// never exposed to, or reused for, another owner's terminal.
extension MultiplexedTerminalHost {
    // MARK: - Conversation grants

    public func attachConversation(_ id: TerminalSessionID) async throws -> OpenCodeConversationAttachment {
        let owner = try await conversationOwner(for: id)
        let real = try await owner.peer.attachConversation(id)
        do {
            let current = try await conversationOwner(for: id)
            guard current.key == owner.key, current.host == owner.host, real.terminalID == id else {
                throw TerminalHostError.launchFailed(HostLifecycleIssue.wrongOwner.rawValue)
            }
        } catch {
            // A late grant belongs to the original peer even if discovery has
            // moved. Detach it there, never on the current/default endpoint.
            await owner.peer.detach(real.id)
            throw error
        }
        let virtual = UUID()
        let pair = AsyncStream<OpenCodeConversationUpdate>.makeStream(bufferingPolicy: .bufferingOldest(128))
        conversationAttachmentRoutes[virtual] = MultiplexedConversationAttachmentRoute(
            key: owner.key, host: owner.host, peer: owner.peer, terminal: id, real: real.id,
            controlling: real.controlling, continuation: pair.continuation)
        let task = Task { [weak self] in
            for await update in real.updates {
                guard let self, !Task.isCancelled else { break }
                await self.forwardConversationUpdate(update, from: virtual)
            }
            await self?.detachConversation(virtual)
        }
        conversationAttachmentRoutes[virtual]?.task = task
        pair.continuation.onTermination = { [weak self] _ in
            Task { await self?.detachConversation(virtual) }
        }
        return OpenCodeConversationAttachment(id: virtual, terminalID: id,
                                               controlling: real.controlling, updates: pair.stream)
    }

    func forwardConversationUpdate(_ update: OpenCodeConversationUpdate, from virtual: UUID) async {
        guard let route = conversationAttachmentRoutes[virtual] else { return }
        switch route.continuation.yield(update) {
        case .dropped, .terminated:
            // No update hole is usable. Reattachment obtains a new full snapshot;
            // releasing this grant is not evidence that its lifetime ended.
            await detachConversation(virtual)
        case .enqueued: break
        @unknown default: await detachConversation(virtual)
        }
    }

    func detachConversation(_ virtual: UUID) async {
        guard let route = conversationAttachmentRoutes.removeValue(forKey: virtual) else { return }
        route.task?.cancel()
        route.continuation.finish()
        await route.peer.detach(route.real)
    }

    public func performConversationAction(_ id: TerminalSessionID, attachmentID: UUID,
                                          requestSequence: UInt64, action: OpenCodeConversationAction) async throws {
        guard let route = conversationAttachmentRoutes[attachmentID], route.terminal == id else {
            throw TerminalHostError.notRunning
        }
        guard route.controlling else {
            throw TerminalHostError.launchFailed("This conversation is read-only; take control before continuing")
        }
        let owner = try await conversationOwner(for: id)
        guard owner.key == route.key, owner.host == route.host,
              let current = conversationAttachmentRoutes[attachmentID],
              current.real == route.real, current.controlling else {
            throw TerminalHostError.notRunning
        }
        // The owner's admission reducer owns duplicate/reordered sequences.
        // Forward the exact sequence and action request ID without renumbering.
        try await owner.peer.performConversationAction(id, attachmentID: route.real,
                                                       requestSequence: requestSequence, action: action)
        try await validateConversationOwner(for: id, key: route.key, host: route.host)
    }

    // MARK: - Attach

    public func attach(_ id: TerminalSessionID) async throws -> TerminalAttachment {
        try await attach(id, openCodeNativeTabsRevision: nil)
    }

    public func attach(_ id: TerminalSessionID,
                       openCodeNativeTabsRevision: Int?) async throws -> TerminalAttachment {
        guard !stopped, !Task.isCancelled else { throw TerminalHostError.notRunning }
        let (peer, key) = try await routedTerminal(id)
        guard !stopped, !Task.isCancelled else { throw TerminalHostError.notRunning }
        let real = try await peer.attach(id, openCodeNativeTabsRevision: openCodeNativeTabsRevision)
        // Teardown or caller cancellation may have advanced while the owner was
        // creating the real grant. Release that grant and refuse the virtual
        // identity; never install a late attachment into a stopped facade.
        guard !stopped, !Task.isCancelled else {
            await peer.detach(real.id)
            throw TerminalHostError.notRunning
        }
        guard real.terminalID == id else {
            await peer.detach(real.id)
            throw TerminalHostError.launchFailed(HostLifecycleIssue.wrongOwner.rawValue)
        }
        let virtual = UUID()
        let pair = AsyncStream<PresentationUpdate>.makeStream(bufferingPolicy: .bufferingOldest(128))
        storeAttachment(virtual, key: key, terminal: id, real: real.id,
                        controlling: real.controlling, continuation: pair.continuation)
        let task = Task { [weak self] in
            for await update in real.updates {
                guard let self, !Task.isCancelled else { break }
                await self.forwardAttachmentUpdate(update, from: virtual)
            }
            await self?.closeAttachment(virtual)
        }
        storeAttachmentTask(task, for: virtual)
        pair.continuation.onTermination = { [weak self] _ in
            Task { await self?.detach(virtual) }
        }
        return TerminalAttachment(id: virtual, terminalID: id, updates: pair.stream,
                                  controlling: real.controlling)
    }

    // MARK: - Forwarding

    func forwardAttachmentUpdate(_ update: PresentationUpdate, from virtual: UUID) {
        guard var route = attachmentRoutes[virtual] else { return }
        if case .control(let enabled) = update { route.controlling = enabled }
        attachmentRoutes[virtual] = route
        switch route.continuation.yield(update) {
        case .dropped:
            // The bounded stream is lossy by contract. Drop the grant so the
            // client reattaches instead of consuming a hole.
            attachmentRoutes.removeValue(forKey: virtual)
            route.task?.cancel()
            route.continuation.finish()
            Task { [weak self] in await self?.detachRemoteAttachment(route) }
        default:
            break
        }
    }

    func closeAttachment(_ virtual: UUID) {
        guard let route = attachmentRoutes.removeValue(forKey: virtual) else { return }
        route.task?.cancel()
        route.continuation.finish()
    }

    // MARK: - Detach and focus

    public func detach(_ attachmentID: UUID) async {
        if conversationAttachmentRoutes[attachmentID] != nil {
            await detachConversation(attachmentID)
            return
        }
        guard let route = attachmentRoutes.removeValue(forKey: attachmentID) else { return }
        route.task?.cancel()
        route.continuation.finish()
        await detachRemoteAttachment(route)
    }

    func detachRemoteAttachment(_ route: MultiplexedAttachmentRoute) async {
        guard let peer = connectedOwner(route.key)?.peer else { return }
        await peer.detach(route.real)
    }

    public func setFocus(_ attachmentID: UUID, focused: Bool) async {
        if let route = conversationAttachmentRoutes[attachmentID] {
            await route.peer.setFocus(route.real, focused: focused)
            return
        }
        guard let route = attachmentRoutes[attachmentID],
              let peer = connectedOwner(route.key)?.peer else { return }
        await peer.setFocus(route.real, focused: focused)
    }

    /// Only the existing local PTY attachment binding routes a permission
    /// watch. Conversation, remote and aliased peers without revision 1 finish
    /// without ever seeing prompt detail.
    public func watchClaudePermission(_ terminalID: TerminalSessionID,
                                      attachmentID: UUID) async -> AsyncStream<ClaudePermissionRequest?> {
        guard !stopped,
              let route = attachmentRoutes[attachmentID], route.terminal == terminalID,
              route.controlling,
              let peer = connectedOwner(route.key)?.peer else {
            return AsyncStream { $0.finish() }
        }
        return await peer.watchClaudePermission(terminalID, attachmentID: route.real)
    }

    public func answerClaudePermission(_ requestID: UUID, decision: ClaudePermissionDecision,
                                       terminal: TerminalSessionID,
                                       attachmentID: UUID) async throws {
        guard !stopped,
              let route = attachmentRoutes[attachmentID], route.terminal == terminal,
              route.controlling,
              let peer = connectedOwner(route.key)?.peer else { throw TerminalHostError.notRunning }
        try await peer.answerClaudePermission(
            requestID, decision: decision, terminal: terminal, attachmentID: route.real)
    }

    public func revokeClaudePermission(_ requestID: UUID, terminal: TerminalSessionID) async {
        guard let route = attachmentRoutes.values.first(where: { $0.terminal == terminal }),
              let peer = connectedOwner(route.key)?.peer else { return }
        await peer.revokeClaudePermission(requestID, terminal: terminal)
    }

    // MARK: - Native-tab controls

    public func performOpenCodeTabOperation(_ terminalID: TerminalSessionID,
                                     attachmentID: UUID,
                                     bridgeID: UUID,
                                     layoutGeneration: UInt64,
                                     operation: OpenCodeTabOperation) async throws {
        guard !Task.isCancelled else { throw TerminalHostError.openCodeTabs(.cancelled) }
        let route = try attachmentRoute(attachmentID, for: terminalID)
        guard route.controlling else { throw TerminalHostError.openCodeTabs(.readOnly) }
        guard let peer = connectedOwner(route.key)?.peer else {
            throw TerminalHostError.openCodeTabs(.unavailable)
        }
        try await peer.performOpenCodeTabOperation(terminalID, attachmentID: route.real,
                                                   bridgeID: bridgeID,
                                                   layoutGeneration: layoutGeneration,
                                                   operation: operation)
    }

    public func setOpenCodeTabsPresentation(_ terminalID: TerminalSessionID,
                                     attachmentID: UUID,
                                     bridgeID: UUID,
                                     layoutGeneration: UInt64,
                                     reportSequence: UInt64,
                                     ready: Bool) async throws {
        let route = try attachmentRoute(attachmentID, for: terminalID)
        guard let peer = connectedOwner(route.key)?.peer else {
            throw TerminalHostError.openCodeTabs(.unavailable)
        }
        try await peer.setOpenCodeTabsPresentation(terminalID, attachmentID: route.real,
                                                   bridgeID: bridgeID,
                                                   layoutGeneration: layoutGeneration,
                                                   reportSequence: reportSequence,
                                                   ready: ready)
    }

    func attachmentRoute(_ attachmentID: UUID,
                         for terminalID: TerminalSessionID) throws -> MultiplexedAttachmentRoute {
        guard let route = attachmentRoutes[attachmentID] else {
            throw TerminalHostError.openCodeTabs(.cancelled)
        }
        // An attachment is one owner's grant for one terminal; it is never usable
        // against another owner's terminal.
        guard route.terminal == terminalID else {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.wrongOwner.rawValue)
        }
        return route
    }
}

/// A conversation grant is scoped to its original executing generation as well
/// as its owner and terminal. The retained peer owns late-result cleanup.
struct MultiplexedConversationAttachmentRoute: Sendable {
    let key: HostBuildKey
    let host: HostReference
    let peer: any HostLifecyclePeer
    let terminal: TerminalSessionID
    let real: UUID
    var controlling: Bool
    let continuation: AsyncStream<OpenCodeConversationUpdate>.Continuation
    var task: Task<Void, Never>?
}
#endif
