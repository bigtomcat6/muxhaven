#if os(macOS)
import Foundation
import MuxHavenCore
import MuxHavenHost

/// Draft ownership retained while the catalogue confirms a replacement of the same
/// persisted record. A surface switch replaces the terminal lifetime; the source model
/// can still receive edits until its view disappears, so it is not discarded first.
struct ConversationDraftMigration {
    let recordID: SessionRecordID
    var destination: TerminalSessionID
    var sources: [(id: TerminalSessionID, model: ConversationModel)]
    /// The last value copied into the destination for a key. A missing entry means
    /// the destination owns that key; its value must never be overwritten.
    var copied: [String: String]
    /// The source model that supplied the copied value, so a later edit from that
    /// same source can replace the still-unchanged copy.
    var origin: [String: TerminalSessionID]
}

extension AppModel {
    /// The one projection model per live terminal lifetime. Caching it preserves drafts
    /// when the page disappears; Host ownership stays in the attachment.
    func conversationModel(for id: TerminalSessionID) -> ConversationModel {
        if let existing = conversationModels[id] { return existing }
        let model = ConversationModel(host: host, terminalID: id)
        model.onAttachmentEvent = { [weak self] terminalID, event in
            self?.reportOpenCodeTabsAttachmentEvent(terminalID, event: event)
        }
        conversationModels[id] = model
        return model
    }

    /// The other surface this session can switch to, or nil when the control stays hidden.
    /// The current owner's capability is advisory; switching refreshes it before effects.
    func openCodeSurfaceToggle(_ id: TerminalSessionID) -> OpenCodeSurface? {
        guard terminalRuntimeInfo[id]?.supportsSurfaceLifecycle == true,
              route == .session(id), let session = session(id), session.process.isLive,
              session.currentHarness == .opencode else { return nil }
        if session.surface == .conversation {
            guard session.openCodeConversationSelected != nil || session.openCodeResume?.sessionID != nil else { return nil }
            return .tui
        }
        // Only an exact native-attributed TUI admitted by its owning Host is offered the
        // GUI surface. General TUI compatibility (2.1.4/2.2.0) is separate and keeps the
        // control hidden.
        guard terminalRuntimeInfo[id]?.admitsNativeConversation(session.openCodeResume?.launch.reportedVersion) == true,
              let tabs = session.openCodeNativeTabs, tabs.snapshot.complete,
              tabs.controlsAvailable, tabs.snapshot.enabled, tabs.snapshot.route != .other else { return nil }
        return .conversation
    }

    /// Switches one record's surface. The operation ID is fresh per attempt; the returned
    /// replacement is applied by `apply`, so the stable record identity, attention history
    /// and read baselines follow instead of a terminal ID being migrated.
    func switchSurface(_ id: TerminalSessionID, to target: OpenCodeSurface, draft: String?) async {
        guard !openCodeSurfaceSwitching.contains(id), !updatingBackgroundHost else { return }
        let reviewedOwner = terminalRuntimeInfo[id]
        let reviewedSource = session(id)
        let currentOwner = await refreshTerminalRuntimeInfo(for: id)
        guard !Task.isCancelled else { return }
        guard let reviewedOwner, currentOwner == reviewedOwner, session(id) == reviewedSource,
              !openCodeSurfaceSwitching.contains(id), !updatingBackgroundHost else {
            openCodeTabActionError = Strings.openCodeTabsUnavailable
            return
        }
        guard openCodeSurfaceToggle(id) == target else {
            openCodeTabActionError = Strings.openCodeTabsUnavailable
            return
        }
        let sourceModel = conversationModels[id]
        let sourceKey = sourceModel?.draftKey
        let sourceRecordID = session(id)?.recordID
        let inFlightNotice = target == .tui ? Strings.switchingToTUI : Strings.switchingToGUI
        openCodeSurfaceSwitching.insert(id)
        openCodeSurfaceNotice = inFlightNotice
        defer {
            openCodeSurfaceSwitching.remove(id)
            if openCodeSurfaceNotice == inFlightNotice { openCodeSurfaceNotice = nil }
        }
        do {
            let replacement = try await host.switchSurface(
                id, to: target, operationID: UUID(), draft: draft
            )
            guard !Task.isCancelled else { return }
            // Cleanup can suspend while the catalogue advances again. Resolve both
            // adoption and draft ownership afterwards, with no await during the handoff.
            if let sourceModel, replacement.id != id { await sourceModel.detach() }
            let replyIsCurrent = surfaceSwitchReplyIsCurrent(
                replacement, sourceID: id, recordID: sourceRecordID, sourceModel: sourceModel
            )
            if replyIsCurrent {
                var next = sessions.filter { $0.id != id }
                if let index = next.firstIndex(where: { $0.id == replacement.id }) { next[index] = replacement }
                else { next.append(replacement) }
                apply(next)
            }
            // A reply for an unrelated record is never allowed to move drafts. A stale
            // reply for the same record may still acknowledge the transferred draft.
            if let sourceRecordID, replacement.recordID == sourceRecordID {
                settleConversationDrafts(
                    recordID: sourceRecordID, sourceID: id, sourceModel: sourceModel,
                    replyDestinationID: replacement.id,
                    capturedKey: sourceKey, captured: draft, acknowledged: true
                )
            } else if sourceRecordID == nil, replyIsCurrent {
                settleUnrecordedConversationDrafts(
                    sourceID: id, destinationID: replacement.id, sourceModel: sourceModel,
                    capturedKey: sourceKey, captured: draft, acknowledged: true
                )
            }
            guard replyIsCurrent else { return }
            openCodeTabActionError = nil
        } catch let error as TerminalHostError where error == .surfaceSwitchOutcomeUnknown {
            // The Host may still commit after the client stops waiting. Re-read the
            // catalogue instead of replaying the switch; drafts stay until the current
            // record's surface is confirmed, and the transferred draft is not cleared.
            await refreshSessionCatalogue()
            if let sourceRecordID {
                settleConversationDrafts(
                    recordID: sourceRecordID, sourceID: id, sourceModel: sourceModel,
                    capturedKey: sourceKey, captured: draft, acknowledged: false
                )
            }
            openCodeSurfaceNotice = Strings.openCodeSwitchOutcomeUnconfirmed
        } catch {
            guard !(error is CancellationError) else { return }
            // An unconfirmed or failed reply is never replayed. If the catalogue already
            // published the same record's replacement, settle its drafts without
            // acknowledging the captured transfer; otherwise the source keeps them.
            if let sourceRecordID {
                settleConversationDrafts(
                    recordID: sourceRecordID, sourceID: id, sourceModel: sourceModel,
                    capturedKey: sourceKey, captured: draft, acknowledged: false
                )
            }
            openCodeTabActionError = Self.surfaceSwitchMessage(error)
        }
    }

    // MARK: Surface-switch drafts

    /// Moves every draft for a catalogue-confirmed replacement of the same persisted
    /// record. The destination's existing values win; only keys it does not own are
    /// copied. Source models stay available until the switch settles so late edits in
    /// the disappearing view are not lost.
    func migrateConversationDrafts(
        from sourceID: TerminalSessionID, to destinationID: TerminalSessionID,
        recordID: SessionRecordID
    ) {
        guard sourceID != destinationID,
              let source = conversationModel(id: sourceID, recordID: recordID) else { return }
        let destination = conversationModel(for: destinationID)
        var migration = conversationDraftMigrations[recordID] ?? ConversationDraftMigration(
            recordID: recordID, destination: destinationID, sources: [], copied: [:], origin: [:]
        )
        let sourceOwns = Set(source.drafts.keys.filter { migration.copied[$0] != source.drafts[$0] })
        mergeConversationDrafts(
            from: source, into: destination, sourceOwns: sourceOwns, migration: &migration
        )
        if let index = migration.sources.firstIndex(where: { $0.id == sourceID }) {
            migration.sources[index] = (id: sourceID, model: source)
        } else {
            migration.sources.append((id: sourceID, model: source))
        }
        migration.destination = destinationID
        conversationDraftMigrations[recordID] = migration
        if conversationModels[sourceID] === source { conversationModels[sourceID] = nil }
        Task { await source.detach() }
    }

    /// Settles drafts after a switch reply or its typed unconfirmed outcome. A catalogue
    /// replacement is resolved by durable record identity; drafts never move to another
    /// record. Only an acknowledged, exact, unchanged captured value is cleared.
    func settleConversationDrafts(
        recordID: SessionRecordID, sourceID: TerminalSessionID, sourceModel: ConversationModel?,
        replyDestinationID: TerminalSessionID? = nil,
        capturedKey: String?, captured: String?, acknowledged: Bool
    ) {
        guard let destinationSession = sessions.first(where: { $0.recordID == recordID }) else {
            discardConversationDraftMigration(recordID: recordID)
            return
        }
        // A catalogue revision may fence the reply's apply. The same reply still tells
        // us where a successfully transferred draft belongs; never invent a destination
        // for a different record.
        let destinationID = destinationSession.id == sourceID
            ? (replyDestinationID ?? destinationSession.id) : destinationSession.id
        var migration = conversationDraftMigrations[recordID]
        if let current = migration, current.destination != destinationID,
           current.destination != sourceID {
            // The catalogue advanced again without a second apply; move the ledger to
            // the current lifetime before settling it.
            migrateConversationDrafts(
                from: current.destination, to: destinationID, recordID: recordID
            )
            migration = conversationDraftMigrations[recordID]
        }
        let destination = conversationModel(for: destinationID)
        if var migration {
            // Newest lifetime first: older sources keep their late edits eligible to
            // replace a still-unchanged copy, but never clobber a newer source's value.
            for source in migration.sources.reversed() {
                let sourceOwns = Set(source.model.drafts.keys.filter {
                    migration.copied[$0] != source.model.drafts[$0]
                })
                mergeConversationDrafts(
                    from: source.model, into: destination,
                    sourceOwns: sourceOwns, migration: &migration
                )
            }
            if acknowledged, let capturedKey, let captured,
               destination.drafts[capturedKey] == captured {
                destination.drafts.removeValue(forKey: capturedKey)
            }
            for source in migration.sources {
                if acknowledged, let capturedKey, let captured,
                   source.model.drafts[capturedKey] == captured {
                    source.model.drafts.removeValue(forKey: capturedKey)
                }
                if !sessions.contains(where: { $0.id == source.id }) {
                    source.model.drafts.removeAll()
                    if conversationModels[source.id] === source.model { conversationModels[source.id] = nil }
                    Task { await source.model.detach() }
                }
            }
            conversationDraftMigrations[recordID] = nil
        } else if let sourceModel, sourceID != destinationID,
                  conversationModel(id: sourceID, recordID: recordID) === sourceModel {
            // An ignored apply (for example a fenced catalogue revision) still has the
            // source model and its drafts. Merge them once into the current lifetime.
            var fallback = ConversationDraftMigration(
                recordID: recordID, destination: destinationID,
                sources: [(id: sourceID, model: sourceModel)], copied: [:], origin: [:]
            )
            mergeConversationDrafts(
                from: sourceModel, into: destination,
                sourceOwns: Set(sourceModel.drafts.keys), migration: &fallback
            )
            if acknowledged, let capturedKey, let captured {
                if destination.drafts[capturedKey] == captured {
                    destination.drafts.removeValue(forKey: capturedKey)
                }
                if sourceModel.drafts[capturedKey] == captured {
                    sourceModel.drafts.removeValue(forKey: capturedKey)
                }
            }
            if !sessions.contains(where: { $0.id == sourceID }) {
                sourceModel.drafts.removeAll()
                if conversationModels[sourceID] === sourceModel { conversationModels[sourceID] = nil }
                Task { await sourceModel.detach() }
            }
        } else if acknowledged, let capturedKey, let captured,
                  destination.drafts[capturedKey] == captured {
            // The host may have acknowledged a switch that never replaced this record's
            // terminal lifetime. Clear only the exact unchanged handoff.
            destination.drafts.removeValue(forKey: capturedKey)
        }
    }

    private func settleUnrecordedConversationDrafts(
        sourceID: TerminalSessionID, destinationID: TerminalSessionID, sourceModel: ConversationModel?,
        capturedKey: String?, captured: String?, acknowledged: Bool
    ) {
        guard sourceID != destinationID, let sourceModel else { return }
        let destination = conversationModel(for: destinationID)
        var migration = ConversationDraftMigration(
            recordID: SessionRecordID(), destination: destinationID,
            sources: [(id: sourceID, model: sourceModel)], copied: [:], origin: [:]
        )
        mergeConversationDrafts(
            from: sourceModel, into: destination,
            sourceOwns: Set(sourceModel.drafts.keys), migration: &migration
        )
        if acknowledged, let capturedKey, let captured {
            if destination.drafts[capturedKey] == captured {
                destination.drafts.removeValue(forKey: capturedKey)
            }
            if sourceModel.drafts[capturedKey] == captured {
                sourceModel.drafts.removeValue(forKey: capturedKey)
            }
        }
        if !sessions.contains(where: { $0.id == sourceID }) {
            sourceModel.drafts.removeAll()
            if conversationModels[sourceID] === sourceModel { conversationModels[sourceID] = nil }
            Task { await sourceModel.detach() }
        }
    }

    private func conversationModel(
        id: TerminalSessionID, recordID: SessionRecordID
    ) -> ConversationModel? {
        if let model = conversationModels[id] { return model }
        return conversationDraftMigrations[recordID]?.sources.first { $0.id == id }?.model
    }

    private func mergeConversationDrafts(
        from source: ConversationModel, into destination: ConversationModel,
        sourceOwns: Set<String>, migration: inout ConversationDraftMigration
    ) {
        for (key, value) in source.drafts {
            if destination.drafts[key] == nil {
                destination.drafts[key] = value
                migration.copied[key] = value
                if sourceOwns.contains(key) || migration.origin[key] == nil {
                    migration.origin[key] = source.terminalID
                }
            } else if let copied = migration.copied[key], destination.drafts[key] == copied,
                      value != copied,
                      sourceOwns.contains(key) || migration.origin[key] == source.terminalID {
                destination.drafts[key] = value
                migration.copied[key] = value
                if sourceOwns.contains(key) { migration.origin[key] = source.terminalID }
            }
        }
    }

    private func discardConversationDraftMigration(recordID: SessionRecordID) {
        guard let migration = conversationDraftMigrations.removeValue(forKey: recordID) else { return }
        for source in migration.sources {
            if conversationModels[source.id] === source.model { conversationModels[source.id] = nil }
            Task { await source.model.detach() }
        }
    }

    /// A reply is current only for the captured durable record. A newer terminal lifetime
    /// for that record, or a newer model at the source ID, makes the reply stale.
    private func surfaceSwitchReplyIsCurrent(
        _ replacement: TerminalSession, sourceID: TerminalSessionID,
        recordID: SessionRecordID?, sourceModel: ConversationModel?
    ) -> Bool {
        if let current = conversationModels[sourceID], current !== sourceModel {
            return false
        }
        if let recordID {
            guard replacement.recordID == recordID,
                  sessions.contains(where: { $0.recordID == recordID }) else { return false }
            if sessions.contains(where: {
                $0.recordID == recordID && $0.id != sourceID && $0.id != replacement.id
            }) { return false }
        } else {
            let sourceKnown = sessions.contains { $0.id == sourceID }
            let replacementKnown = sessions.contains { $0.id == replacement.id }
            guard sourceKnown || replacementKnown else { return false }
        }
        return true
    }

    /// Drops models for lifetimes the Host no longer exposes. Detach is view-scoped and
    /// never terminates the conversation surface.
    func reconcileConversationModels() {
        let liveRecords = Set(sessions.compactMap(\.recordID))
        for recordID in Array(conversationDraftMigrations.keys) where !liveRecords.contains(recordID) {
            discardConversationDraftMigration(recordID: recordID)
        }
        let live = Set(sessions.map(\.id))
        for id in Array(conversationModels.keys) where !live.contains(id) {
            guard let model = conversationModels.removeValue(forKey: id) else { continue }
            Task { await model.detach() }
        }
    }

    private static func surfaceSwitchMessage(_ error: Error) -> String {
        guard let error = error as? TerminalHostError else { return Strings.operationFailed }
        switch error {
        case .openCodeTabs(.staleTarget), .openCodeTabs(.unconfirmed):
            return Strings.openCodeTabTargetChanged
        case .openCodeTabs(.readOnly):
            return Strings.readOnlyTerminal
        case .openCodeTabs(.cancelled):
            return Strings.cancelled
        case .launchFailed(let reason):
            return reason
        case .stillRunning:
            return Strings.operationFailed
        default:
            return Strings.openCodeTabsUnavailable
        }
    }
}
#endif
