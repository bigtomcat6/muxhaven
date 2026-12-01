#if os(macOS)
import AppKit
import Foundation
import MuxHavenCore
import MuxHavenHost
import Observation

/// One exact viewport block's bounded detail read. Row identity is included so a late
/// result cannot populate a replaced or different session row.
struct ConversationToolDetailRequest: Hashable, Sendable {
    let rowID: String
    let messageID: String
    let toolID: String
}

/// One conversation attachment and its presentation projection. The model owns attachment
/// and read lifetimes; a view disappearing detaches them without ending the Host surface.
@MainActor @Observable
final class ConversationModel {
    enum CopyOutcome: Equatable { case copied, noReply, noText }

    let host: any TerminalHost
    let terminalID: TerminalSessionID
    private(set) var state: OpenCodeConversationState?
    private(set) var controlling = false
    private(set) var attachmentID: UUID?
    private(set) var actionError: String?
    /// Memory-only drafts keyed by the selected conversation tab (empty string is Home).
    var drafts: [String: String] = [:]
    /// Group/tool disclosure is App state, retained per conversation session.
    private(set) var expansions = ConversationExpansionStore()
    private(set) var refreshInFlight = false
    private(set) var toolDetailCacheBytes = 0

    @ObservationIgnored private let pasteboard: NSPasteboard
    @ObservationIgnored private var attachmentOwner: UUID?
    @ObservationIgnored private var expectedSequence: UInt64?
    @ObservationIgnored private var actionSequence: UInt64 = 0
    /// One in-flight composer send per draft key. A repeated Return cannot hand the same
    /// text to the Host twice before the first confirmed handoff clears it.
    @ObservationIgnored private var composerSendInFlight: Set<String> = []
    @ObservationIgnored private var readTask: Task<Void, Never>?
    /// Owns sequence-gap recovery across its detach/attach awaits. A view detach or a
    /// newer recovery cancels/tokens this task so late cleanup cannot attach invisibly.
    @ObservationIgnored private var recoveryTask: Task<Void, Never>?
    @ObservationIgnored private var recoveryToken: UUID?
    @ObservationIgnored private var requestedDetails: Set<ConversationToolDetailRequest> = []
    @ObservationIgnored private var requestedDetailOrder: [ConversationToolDetailRequest] = []
    @ObservationIgnored private var failedDetails: Set<ConversationToolDetailRequest> = []
    /// Requests evicted by the aggregate budget stay deferred until the viewport changes
    /// or the user explicitly reopens them; an automatic retry would just evict the peer.
    @ObservationIgnored private var deferredDetails: Set<ConversationToolDetailRequest> = []
    @ObservationIgnored private var detailTasks: [ConversationToolDetailRequest: Task<Void, Never>] = [:]
    /// Per-attempt identity fences completions from a cancelled read that shares a key
    /// with its restarted replacement.
    @ObservationIgnored private var detailAttempts: [ConversationToolDetailRequest: UUID] = [:]
    @ObservationIgnored private var detailCache: [ConversationToolDetailRequest: OpenCodeToolDetail] = [:]
    @ObservationIgnored private var detailCacheOrder: [ConversationToolDetailRequest] = []
    @ObservationIgnored private static let toolDetailCacheLimit = 16 << 20
    /// Reports the same attachment lifecycle the PTY renderer reports, so the existing
    /// native tab strip is authorized by the real conversation owner.
    @ObservationIgnored var onAttachmentEvent: ((TerminalSessionID, OpenCodeTabsAttachmentEvent) -> Void)?

    init(host: any TerminalHost, terminalID: TerminalSessionID,
         pasteboard: NSPasteboard = .general) {
        self.host = host
        self.terminalID = terminalID
        self.pasteboard = pasteboard
    }

    var draftKey: String { state?.sessionID?.rawValue ?? "" }

    /// The exact owner every composer send/allocation must echo. A late result from another
    /// attachment, tab or selection generation is rejected before it can clear or replace a draft.
    var composerOwner: ConversationComposerOwner? {
        guard let attachmentID else { return nil }
        return ConversationComposerOwner(
            terminalID: terminalID, attachmentID: attachmentID,
            sessionID: state?.sessionID,
            selectionGeneration: state?.selectionGeneration ?? 0,
            draftKey: draftKey
        )
    }

    /// Refresh is a selected-conversation control. It is not disabled merely because a
    /// read is in flight; clicks coalesce on the model's attachment request sequence.
    var canRefresh: Bool {
        controlling && attachmentID != nil && state?.sessionID != nil
    }

    var canGoBack: Bool { state?.parent != nil }

    var expansionSessionKey: String? { state?.sessionID?.rawValue }

    func isGroupExpanded(_ id: String) -> Bool {
        expansions.isExpanded(id, session: expansionSessionKey)
    }

    func toggleGroup(_ id: String) {
        expansions.toggle(id, session: expansionSessionKey)
    }

    func isToolExpanded(_ id: String) -> Bool {
        expansions.isExpanded(id, session: expansionSessionKey)
    }

    func toggleTool(_ id: String) {
        let expanding = !isToolExpanded(id)
        expansions.toggle(id, session: expansionSessionKey)
        guard expanding, let request = toolDetailRequest(forEntryID: id) else { return }
        // Re-expansion is an explicit read of current detail, even while the collapsed
        // block summary keeps its last bounded result.
        invalidateDetail(request)
        startNextDetailIfNeeded(session: state?.sessionID)
    }

    /// The text draft only; pasted files and images are never part of a surface switch.
    var draft: String {
        get { drafts[draftKey] ?? "" }
        set {
            if newValue.isEmpty { drafts.removeValue(forKey: draftKey) }
            else { drafts[draftKey] = newValue }
        }
    }

    func clearCurrentDraft() { drafts.removeValue(forKey: draftKey) }

    /// Removes only the exact draft confirmed as handed off, then returns the rest for a
    /// replacement lifetime. An edited captured value stays with the remaining drafts.
    func takeDrafts(clearing key: String?, if value: String?) -> [String: String] {
        if let key, let value, drafts[key] == value { drafts.removeValue(forKey: key) }
        let remaining = drafts
        drafts.removeAll()
        return remaining
    }

    /// A destination created during the switch may already hold newer edits; only fill gaps.
    func mergeDrafts(_ values: [String: String]) {
        for (key, value) in values where drafts[key] == nil { drafts[key] = value }
    }

    // MARK: - Attachment lifecycle

    func attach() async {
        recoveryTask?.cancel()
        recoveryTask = nil
        recoveryToken = nil
        await openAttachment()
    }

    private func openAttachment() async {
        guard attachmentID == nil else { return }
        let owner = UUID()
        attachmentOwner = owner
        expectedSequence = nil
        actionError = nil
        onAttachmentEvent?(terminalID, .began(owner))
        do {
            let attachment = try await host.attachConversation(terminalID)
            guard !Task.isCancelled, attachmentOwner == owner else {
                await host.detach(attachment.id)
                return
            }
            attachmentID = attachment.id
            controlling = attachment.controlling
            actionSequence = 0
            onAttachmentEvent?(terminalID, .synchronized(
                owner: owner, attachment: attachment.id, controlling: attachment.controlling
            ))
            readAttachment(attachment, owner: owner)
        } catch {
            guard attachmentOwner == owner else { return }
            attachmentOwner = nil
            if !(error is CancellationError) { actionError = Self.message(for: error) }
            onAttachmentEvent?(terminalID, .lost(owner))
        }
    }

    /// Cancels model/read/recovery work and detaches only this attachment. The Host keeps the
    /// conversation surface, its core lease and its status subscription alive.
    func detach() async {
        recoveryTask?.cancel()
        recoveryTask = nil
        recoveryToken = nil
        await detachCurrentAttachment()
    }

    private func detachCurrentAttachment() async {
        let owner = attachmentOwner
        let attachment = attachmentID
        attachmentID = nil
        attachmentOwner = nil
        controlling = false
        expectedSequence = nil
        readTask?.cancel()
        readTask = nil
        composerSendInFlight.removeAll()
        clearToolDetails()
        if let owner { onAttachmentEvent?(terminalID, .lost(owner)) }
        if let attachment { await host.detach(attachment) }
    }

    private func readAttachment(_ attachment: OpenCodeConversationAttachment, owner: UUID) {
        readTask = Task { @MainActor [weak self] in
            var reattach = false
            for await update in attachment.updates {
                guard let self, !Task.isCancelled, attachmentOwner == owner else { return }
                if receive(update, attachment: attachment.id) {
                    reattach = true
                    break
                }
            }
            guard reattach, !Task.isCancelled, self?.attachmentOwner == owner else { return }
            self?.beginRecovery(after: attachment, owner: owner)
        }
    }

    private func beginRecovery(after attachment: OpenCodeConversationAttachment, owner: UUID) {
        recoveryTask?.cancel()
        let token = UUID()
        recoveryToken = token
        recoveryTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled,
                  self.attachmentOwner == owner, self.attachmentID == attachment.id else { return }
            await self.detachCurrentAttachment()
            // A view detach or a newer attachment cancels this task/generation. Only the
            // still-owned recovery may reopen the surface, and only while no explicit
            // attach has replaced it during the await.
            guard !Task.isCancelled, self.recoveryToken == token,
                  self.attachmentID == nil, self.attachmentOwner == nil else { return }
            await self.openAttachment()
            if self.recoveryToken == token {
                self.recoveryTask = nil
                self.recoveryToken = nil
            }
        }
    }

    /// Returns true when a sequence gap requires a fresh full attachment.
    private func receive(_ update: OpenCodeConversationUpdate, attachment: UUID) -> Bool {
        guard attachmentID == attachment else { return false }
        if let expectedSequence {
            guard update.sequence == expectedSequence &+ 1 else { return true }
        } else if case .snapshot = update {} else {
            return true
        }
        expectedSequence = update.sequence
        switch update {
        case .snapshot(_, let next):
            if state?.sessionID != next.sessionID {
                clearToolDetails()
            } else if let current = state {
                let previous = Dictionary(uniqueKeysWithValues: current.entries.map { ($0.id, $0) })
                for entry in next.entries {
                    if let old = previous[entry.id] {
                        invalidateChangedToolDetail(from: old, to: entry)
                    }
                }
            }
            state = next
            pruneToolDetailViewport()
        case .entries(_, let upserts, let removed, let messages, let replyFooters):
            guard var current = state else { return false }
            let removed = Set(removed)
            var entries = current.entries.filter { !removed.contains($0.id) }
            var positions = Dictionary(uniqueKeysWithValues: entries.enumerated().map { ($0.element.id, $0.offset) })
            for entry in upserts {
                if let position = positions[entry.id] {
                    let previous = entries[position]
                    entries[position] = entry
                    invalidateChangedToolDetail(from: previous, to: entry)
                } else {
                    positions[entry.id] = entries.count
                    entries.append(entry)
                }
            }
            current.entries = entries
            current.messages = messages
            current.replyFooters = replyFooters
            state = current
            pruneToolDetailViewport()
        case .textDelta(_, let entryID, let delta):
            guard var current = state,
                  let index = current.entries.firstIndex(where: { $0.id == entryID }) else { return false }
            switch current.entries[index].kind {
            case .text(let text): current.entries[index].kind = .text(text + delta)
            case .reasoning(let text): current.entries[index].kind = .reasoning(text + delta)
            default: return false
            }
            state = current
        case .bottom(_, let bottom):
            state?.bottom = bottom
        }
        return false
    }

    // MARK: - Actions

    func perform(_ action: OpenCodeConversationAction) async {
        guard let attachmentID else {
            actionError = Strings.openCodeTabsUnavailable
            return
        }
        actionSequence &+= 1
        do {
            try await host.performConversationAction(
                terminalID, attachmentID: attachmentID,
                requestSequence: actionSequence, action: action
            )
        } catch { actionError = Self.message(for: error) }
    }

    // MARK: - Composer handoff

    /// Performs one composer action only while the captured owner is still current. The
    /// returned Bool means the Host accepted the handoff, not that a provider turn completed.
    @discardableResult
    func performComposer(
        _ action: OpenCodeConversationAction, owner: ConversationComposerOwner
    ) async -> Bool {
        guard composerOwner == owner, attachmentID == owner.attachmentID else { return false }
        guard let attachmentID else {
            actionError = Strings.openCodeTabsUnavailable
            return false
        }
        actionSequence &+= 1
        do {
            try await host.performConversationAction(
                terminalID, attachmentID: attachmentID,
                requestSequence: actionSequence, action: action
            )
            return true
        } catch {
            if composerOwner == owner { actionError = Self.message(for: error) }
            return false
        }
    }

    /// Sends the exact captured draft and files. The draft is cleared only after a confirmed
    /// handoff and only when no newer edit replaced that exact key/value while awaiting.
    @discardableResult
    func sendComposer(
        text: String, files: [OpenCodePromptFile], draftKey: String,
        expectedDraft: String, owner: ConversationComposerOwner
    ) async -> Bool {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              composerOwner == owner, owner.draftKey == draftKey,
              drafts[draftKey] == expectedDraft else { return false }
        guard files.allSatisfy({ $0.mention == nil }) else {
            actionError = Strings.openCodeLegacyMentionUnsupported
            return false
        }
        guard !composerSendInFlight.contains(draftKey) else { return false }
        composerSendInFlight.insert(draftKey)
        defer { composerSendInFlight.remove(draftKey) }

        let sent = await performComposer(
            .send(text: text, files: files, requestID: UUID()), owner: owner
        )
        if sent, drafts[draftKey] == expectedDraft {
            drafts.removeValue(forKey: draftKey)
        }
        return sent
    }

    @discardableResult
    func replyPermission(
        _ permission: OpenCodePendingPermission,
        decision: OpenCodePermissionDecision, message: String?,
        owner: ConversationComposerOwner
    ) async -> Bool {
        guard composerOwner == owner,
              owner.sessionID != nil,
              permission.sessionID == owner.sessionID,
              state?.bottom.permission?.id == permission.id,
              decision != .always || permission.allowAlways else { return false }
        return await performComposer(
            .replyPermission(id: permission.id, decision: decision, message: message),
            owner: owner
        )
    }

    @discardableResult
    func replyForm(
        _ form: OpenCodePendingForm, values: [String: OpenCodeFormValue],
        owner: ConversationComposerOwner
    ) async -> Bool {
        guard composerOwner == owner,
              state?.bottom.form == form,
              case .supported = form.presentation,
              case .session(let formSession) = form.owner,
              formSession == owner.sessionID else { return false }
        return await performComposer(.replyForm(id: form.id, values: values), owner: owner)
    }

    /// A location-scoped file search fenced by the composer owner. Results arriving after a
    /// selection/detach change are discarded rather than shown for the new prompt.
    struct ComposerFileSearchContext: Equatable, Sendable {
        let owner: ConversationComposerOwner
        let attachmentID: UUID
        let location: OpenCodeLocationContext?

        /// File results are authoritative only for the location they were requested in.
        func accepts(
            currentOwner: ConversationComposerOwner?,
            currentAttachmentID: UUID?,
            currentLocation: OpenCodeLocationContext?
        ) -> Bool {
            currentOwner == owner && currentAttachmentID == attachmentID
                && currentLocation == location
        }
    }

    func composerFileSearchContext(owner: ConversationComposerOwner) -> ComposerFileSearchContext {
        ComposerFileSearchContext(
            owner: owner, attachmentID: owner.attachmentID, location: state?.location
        )
    }

    func composerFiles(query: String, owner: ConversationComposerOwner) async -> [String] {
        guard composerOwner == owner, state?.location != nil else { return [] }
        let search = composerFileSearchContext(owner: owner)
        do {
            let values = try await host.conversationFiles(terminalID, query: query)
            guard search.accepts(
                currentOwner: composerOwner,
                currentAttachmentID: attachmentID,
                currentLocation: state?.location
            ) else { return [] }
            return values
        } catch {
            guard search.accepts(
                currentOwner: composerOwner,
                currentAttachmentID: attachmentID,
                currentLocation: state?.location
            ) else { return [] }
            actionError = Self.message(for: error)
            return []
        }
    }

    @discardableResult
    func loadOlder() async -> Bool {
        guard attachmentID != nil, let session = state?.sessionID else { return false }
        do {
            try await host.loadOlderConversation(terminalID, session: session)
            return true
        } catch {
            // A selection/view teardown cancels this owned read; that is not an action error.
            guard !Task.isCancelled else { return false }
            actionError = Self.message(for: error)
            return false
        }
    }

    /// Sends the local refresh through the existing attachment request sequence. The
    /// Host validates the session and selection token; a click while one refresh is in
    /// flight coalesces instead of starting a second read.
    func refresh() async {
        guard canRefresh, !refreshInFlight,
              let current = state, let session = current.sessionID else { return }
        refreshInFlight = true
        defer { refreshInFlight = false }
        await perform(.refresh(
            sessionID: session, selectionGeneration: current.selectionGeneration
        ))
    }

    func showSession(_ id: HarnessSessionID?) async {
        await perform(.showSession(id))
    }

    func goBack() async {
        await perform(.showSession(nil))
    }

    func fork(before messageID: String?) async {
        await perform(.fork(before: messageID))
    }

    func copyReply(using footer: OpenCodeReplyFooter) -> CopyOutcome {
        copyReply(through: footer.boundaryMessageID)
    }

    func toolDetail(for request: ConversationToolDetailRequest) -> OpenCodeToolDetail? {
        detailCache[request]
    }

    /// Replaces the viewport's bounded detail set. Departing rows cancel in-flight work
    /// and drop cached bytes; entering rows fetch current detail. A stale completion is
    /// rejected by attachment/session/request checks in `finishDetail`.
    func updateToolDetailViewport(_ requests: [ConversationToolDetailRequest]) {
        guard attachmentID != nil, let session = state?.sessionID else {
            clearToolDetails()
            return
        }
        let available = currentToolEntries()
        let validOrder = requests.filter { available[$0.rowID] == $0 }
        let valid = Set(validOrder)
        if valid != requestedDetails || validOrder != requestedDetailOrder {
            // A new viewport or explicit order change is the only automatic re-arm for
            // a request evicted by the aggregate budget.
            deferredDetails.removeAll()
        }
        for request in requestedDetails.subtracting(valid) {
            cancelDetail(request)
        }
        requestedDetailOrder = validOrder
        requestedDetails = valid
        failedDetails.formIntersection(valid)
        startNextDetailIfNeeded(session: session)
    }

    func files(query: String) async -> [String] {
        guard attachmentID != nil else { return [] }
        do { return try await host.conversationFiles(terminalID, query: query) }
        catch {
            actionError = Self.message(for: error)
            return []
        }
    }

    func toolDetail(messageID: String, toolID: String) async -> OpenCodeToolDetail? {
        guard attachmentID != nil, let session = state?.sessionID else { return nil }
        do {
            return try await host.conversationToolDetail(
                terminalID, session: session, messageID: messageID, toolID: toolID
            )
        } catch { return nil }
    }

    // MARK: - Bounded viewport detail

    private func currentToolEntries() -> [String: ConversationToolDetailRequest] {
        guard let state else { return [:] }
        var values: [String: ConversationToolDetailRequest] = [:]
        for entry in state.entries {
            guard let request = Self.toolDetailRequest(for: entry) else { continue }
            values[request.rowID] = request
        }
        return values
    }

    private static func toolDetailRequest(
        for entry: OpenCodeConversationEntry
    ) -> ConversationToolDetailRequest? {
        guard case .tool(let tool) = entry.kind else { return nil }
        return ConversationToolDetailRequest(
            rowID: entry.id, messageID: entry.messageID, toolID: tool.toolID
        )
    }

    private func toolDetailRequest(forEntryID id: String) -> ConversationToolDetailRequest? {
        guard let entry = state?.entries.first(where: { $0.id == id }) else { return nil }
        return Self.toolDetailRequest(for: entry)
    }

    private func pruneToolDetailViewport() {
        guard !requestedDetails.isEmpty else { return }
        let available = currentToolEntries()
        let stillValid = Set(requestedDetails.filter { available[$0.rowID] == $0 })
        for request in requestedDetails.subtracting(stillValid) {
            cancelDetail(request)
        }
        requestedDetails = stillValid
        requestedDetailOrder.removeAll { !stillValid.contains($0) }
        failedDetails.formIntersection(stillValid)
        deferredDetails.formIntersection(stillValid)
        startNextDetailIfNeeded(session: state?.sessionID)
    }

    private func startNextDetailIfNeeded(session: HarnessSessionID?) {
        guard detailTasks.isEmpty, let session,
              attachmentID != nil, state?.sessionID == session else { return }
        guard let request = requestedDetailOrder.first(where: {
            detailCache[$0] == nil && detailTasks[$0] == nil
                && !failedDetails.contains($0) && !deferredDetails.contains($0)
        }) else { return }
        startDetail(request, session: session)
    }

    private func startDetail(
        _ request: ConversationToolDetailRequest, session: HarnessSessionID
    ) {
        guard let attachment = attachmentID else { return }
        let attempt = UUID()
        detailAttempts[request] = attempt
        detailTasks[request] = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let detail = try await self.host.conversationToolDetail(
                    self.terminalID, session: session,
                    messageID: request.messageID, toolID: request.toolID
                )
                self.finishDetail(
                    request, detail: detail, attachment: attachment, session: session,
                    attempt: attempt
                )
            } catch {
                self.finishDetailFailure(
                    request, attachment: attachment, session: session, attempt: attempt
                )
            }
        }
    }

    private func finishDetail(
        _ request: ConversationToolDetailRequest,
        detail: OpenCodeToolDetail,
        attachment: UUID,
        session: HarnessSessionID,
        attempt: UUID
    ) {
        // Attempt identity is checked before clearing the task or touching the cache:
        // a late completion from a cancelled read must not clobber its replacement.
        guard detailAttempts[request] == attempt else { return }
        detailAttempts[request] = nil
        detailTasks[request] = nil
        guard attachmentID == attachment, state?.sessionID == session,
              requestedDetails.contains(request) else {
            startNextDetailIfNeeded(session: state?.sessionID)
            return
        }
        guard !Task.isCancelled else {
            startNextDetailIfNeeded(session: state?.sessionID)
            return
        }
        storeDetail(request, detail: detail)
        startNextDetailIfNeeded(session: session)
    }

    private func finishDetailFailure(
        _ request: ConversationToolDetailRequest,
        attachment: UUID,
        session: HarnessSessionID,
        attempt: UUID
    ) {
        guard detailAttempts[request] == attempt else { return }
        detailAttempts[request] = nil
        detailTasks[request] = nil
        guard attachmentID == attachment, state?.sessionID == session,
              requestedDetails.contains(request) else { return }
        failedDetails.insert(request)
        startNextDetailIfNeeded(session: session)
    }

    private func storeDetail(
        _ request: ConversationToolDetailRequest, detail: OpenCodeToolDetail
    ) {
        let size = Self.detailBytes(detail)
        guard size <= Self.toolDetailCacheLimit else {
            failedDetails.insert(request)
            startNextDetailIfNeeded(session: state?.sessionID)
            return
        }
        failedDetails.remove(request)
        deferredDetails.remove(request)
        if let previous = detailCache.removeValue(forKey: request) {
            toolDetailCacheBytes = max(0, toolDetailCacheBytes - Self.detailBytes(previous))
        }
        detailCacheOrder.removeAll { $0 == request }
        detailCache[request] = detail
        detailCacheOrder.append(request)
        toolDetailCacheBytes += size
        while toolDetailCacheBytes > Self.toolDetailCacheLimit,
              let oldest = detailCacheOrder.first {
            if requestedDetails.contains(oldest) {
                // Defer the evicted request instead of immediately refetching it and
                // evicting the peer on every completion.
                deferredDetails.insert(oldest)
            }
            removeCachedDetail(oldest)
        }
    }

    private func invalidateChangedToolDetail(
        from previous: OpenCodeConversationEntry, to entry: OpenCodeConversationEntry
    ) {
        guard previous.kind != entry.kind,
              let previousRequest = Self.toolDetailRequest(for: previous),
              let request = Self.toolDetailRequest(for: entry),
              previousRequest == request else { return }
        invalidateDetail(request)
    }

    private func invalidateDetail(_ request: ConversationToolDetailRequest) {
        cancelDetail(request)
        failedDetails.remove(request)
    }

    private func cancelDetail(_ request: ConversationToolDetailRequest) {
        detailTasks.removeValue(forKey: request)?.cancel()
        detailAttempts[request] = nil
        deferredDetails.remove(request)
        if detailCache[request] != nil {
            removeCachedDetail(request)
        }
    }

    private func removeCachedDetail(_ request: ConversationToolDetailRequest) {
        guard let detail = detailCache.removeValue(forKey: request) else { return }
        detailCacheOrder.removeAll { $0 == request }
        toolDetailCacheBytes = max(0, toolDetailCacheBytes - Self.detailBytes(detail))
    }

    private func clearToolDetails() {
        for task in detailTasks.values { task.cancel() }
        detailTasks.removeAll()
        detailAttempts.removeAll()
        detailCache.removeAll()
        detailCacheOrder.removeAll()
        requestedDetails.removeAll()
        requestedDetailOrder.removeAll()
        failedDetails.removeAll()
        deferredDetails.removeAll()
        toolDetailCacheBytes = 0
    }

    private static func detailBytes(_ detail: OpenCodeToolDetail) -> Int {
        var bytes = 64 + detail.input.utf8.count + (detail.error?.utf8.count ?? 0)
        for content in detail.content {
            switch content {
            case .text(let text):
                bytes += 32 + text.utf8.count
            case .file(let uri, let mime, let name):
                bytes += 48 + uri.utf8.count + mime.utf8.count + (name?.utf8.count ?? 0)
            }
        }
        for file in detail.files ?? [] {
            bytes += 48 + file.path.utf8.count
            for line in file.lines { bytes += 24 + line.text.utf8.count }
        }
        return bytes
    }

    @discardableResult
    func takeControl() async -> Bool {
        guard let attachmentID, let attachmentOwner else {
            actionError = Strings.openCodeTabsUnavailable
            return false
        }
        let owner = attachmentOwner
        let attachment = attachmentID
        do {
            try await host.takeControl(terminalID)
            guard !Task.isCancelled, self.attachmentOwner == owner,
                  self.attachmentID == attachment else { return false }
            controlling = true
            onAttachmentEvent?(terminalID, .control(
                owner: owner, attachment: attachment, controlling: true
            ))
            return true
        } catch {
            guard self.attachmentOwner == owner, self.attachmentID == attachment else { return false }
            actionError = Self.message(for: error)
            return false
        }
    }

    func copyReply(through messageID: String?) -> CopyOutcome {
        guard let state, let text = state.replyText(through: messageID) else { return .noReply }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .noText }
        _ = pasteboard.clearContents()
        return pasteboard.setString(text, forType: .string) ? .copied : .noText
    }

    private static func message(for error: Error) -> String {
        guard let error = error as? TerminalHostError else { return Strings.operationFailed }
        switch error {
        case .notRunning, .unknownTerminal:
            return Strings.openCodeTabsUnavailable
        case .launchFailed(let reason):
            return reason
        default:
            return Strings.operationFailed
        }
    }
}

private extension OpenCodeConversationUpdate {
    var sequence: UInt64 {
        switch self {
        case .snapshot(let sequence, _), .entries(let sequence, _, _, _, _),
             .textDelta(let sequence, _, _), .bottom(let sequence, _):
            return sequence
        }
    }
}
#endif
