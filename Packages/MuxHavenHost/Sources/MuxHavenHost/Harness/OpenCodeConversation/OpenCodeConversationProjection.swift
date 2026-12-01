import Foundation
import MuxHavenCore

/// Local presentation failures. These never become provider or status evidence.
enum OpenCodeConversationProjectionError: Error, Equatable, Sendable {
    case localBudgetTooSmall(minimumBytes: Int)
    case readAlreadyInFlight
    case generationMismatch
    case subscriptionMismatch
    case messageNotResident(String)
    case cursorMismatch
}

/// Typed read work owned by the Host-private reducer. Message reads replace one
/// resident row; window reads reconcile the visible recent window; older reads
/// follow one stored opaque cursor.
enum OpenCodeConversationReadTarget: Equatable, Sendable {
    case window
    case message(String)
    case older(cursor: String)
}

struct OpenCodeConversationReadTicket: Equatable, Sendable {
    let target: OpenCodeConversationReadTarget
    let selectionGeneration: UInt64
    let subscriptionGeneration: UInt64
    let subscriptionRevision: UInt64
    let residencyRevision: UInt64
    let revertRevision: UInt64
    /// Caller-held read identity. The projection stores only fixed-width fields
    /// and never retains this ticket's target string or cursor.
    let readToken: UInt64
}

enum OpenCodeConversationReadResult: Equatable, Sendable {
    case message(OpenCodeV2Message)
    case window(OpenCodeV2MessagePage)
    case older(OpenCodeV2MessagePage)
    case failure
}

enum OpenCodeConversationReadOutcome: Equatable, Sendable {
    case applied(
        updates: [OpenCodeConversationUpdate],
        dirty: Bool,
        followUp: OpenCodeConversationReadTarget?
    )
    case failed(updates: [OpenCodeConversationUpdate], dirty: Bool)
    case stale
}

struct OpenCodeConversationInvalidation: Equatable, Sendable {
    let updates: [OpenCodeConversationUpdate]
    let read: OpenCodeConversationReadTarget?

    static let none = OpenCodeConversationInvalidation(updates: [], read: nil)
}

/// Pure projection of decoded OpenCode v2 pages and events into the bounded
/// conversation state consumed by the Host wire layer. It performs no I/O and
/// owns no timers. Provider text/reasoning/tool payloads are never appended from
/// events; events are idempotent invalidations and HTTP reads are authoritative.
struct OpenCodeConversationProjection {
    static let structuralCharge = 64

    /// Fixed-width copy of the active read ticket. Request data such as a
    /// message ID or older cursor stays in the caller's ticket, so a nearly
    /// full window never needs to omit content just to book a read.
    private struct StoredReadTicket: Equatable {
        enum Target: UInt8, Equatable {
            case window
            case message
            case older
        }

        let target: Target
        let token: UInt64
        let selectionGeneration: UInt64
        let subscriptionGeneration: UInt64
        let subscriptionRevision: UInt64
        let residencyRevision: UInt64
        let revertRevision: UInt64
    }

    private let session: HarnessSessionID
    private let familyHasSelectedSession: Bool
    private let maxMessages: Int
    private let maxTextBytes: Int
    /// The owning runtime's stable release selects the observed rate contract.
    /// 2.4.x records a per-step first-token time and publishes no running rate
    /// until every current-turn step has authoritative streamed evidence. 2.2.x
    /// counts from request dispatch and keeps its completed-step rate visible
    /// while the next step is still unstreamed.
    private let usesFirstTokenRate: Bool
    var maximumRetainedBytes: Int { maxTextBytes }
    private var minimumRetainedBytes: Int {
        Self.minimumBytes(session: session)
    }

    private static func minimumBytes(session: HarnessSessionID) -> Int {
        // One control record plus one reserved slot for the fixed-width active
        // ticket. Both are charged from creation onward.
        Self.add(
            Self.add(structuralCharge, structuralCharge),
            session.rawValue.utf8.count
        )
    }

    private var sequence: UInt64 = 0
    private(set) var selectionGeneration: UInt64
    private var subscriptionGeneration: UInt64 = 0
    private var subscriptionRevision: UInt64 = 0
    private var residencyRevision: UInt64 = 0
    private var revertRevision: UInt64 = 0

    private var messages: [OpenCodeMessageFact] = []
    private var entries: [OpenCodeConversationEntry] = []
    private var assistantTurnMetadata: [String: OpenCodeV2TurnMetadata] = [:]
    private var pendingCompactionID: String?
    private var startsAtTurnBoundary = false
    private var hasOlder = false
    private var oldestCursor: String?
    private var admissionFloorID: String?
    private var admissionFloorFailClosed = false
    /// Number of leading resident messages admitted only by explicit Load older.
    /// They remain displayable but cannot prove a current recent-window suffix.
    private var historyPrefixCount = 0
    private var omissions: [String] = []
    private var genericOmission = false
    /// The generic omission dropped a slot identity; copy/footer must refuse.
    private var copyBarrier = false
    private var revertedAt: String?
    private var revertFailClosed = false
    private var revertProven = false
    private var admissionWithheld = false
    private var viewingHistory = false
    private var bottom = OpenCodeBottomState()
    private var gap = false
    private var pendingNewContent = false

    private var dirtyMessages: Set<String> = []
    private var windowDirty = false
    private var readFailed = false
    private var activeTicket: StoredReadTicket?
    private var readToken: UInt64 = 0
    private var expectedFollowUp: OpenCodeConversationReadTarget?
    private var explicitRefreshPending = false
    private var currentReadIsFollowUp = false
    private var currentReadIsRefresh = false
    /// Mutation evidence observed while a read is in flight, attributed by row.
    private var mutatedMessageIDs: Set<String> = []
    private var mutatedWindow = false
    /// A 2.4.x start can outrun the input and idle boundary of the displayed
    /// window. Hold the rate without attributing it to whichever input is resident.
    private var pendingStepStart: (messageID: String?, startedAt: Date)?

    static func create(
        session: HarnessSessionID,
        family: Set<String>,
        maxMessages: Int = 300,
        maxTextBytes: Int = 16 << 20,
        selectionGeneration: UInt64 = 1,
        runtimeVersion: String? = nil
    ) throws -> OpenCodeConversationProjection {
        let minimum = Self.minimumBytes(session: session)
        guard maxMessages >= 1, maxTextBytes >= minimum else {
            throw OpenCodeConversationProjectionError.localBudgetTooSmall(
                minimumBytes: minimum
            )
        }
        return OpenCodeConversationProjection(
            session: session,
            family: family,
            maxMessages: maxMessages,
            maxTextBytes: maxTextBytes,
            selectionGeneration: selectionGeneration,
            runtimeVersion: runtimeVersion
        )
    }

    private init(
        session: HarnessSessionID,
        family: Set<String>,
        maxMessages: Int = 300,
        maxTextBytes: Int = 16 << 20,
        selectionGeneration: UInt64 = 1,
        runtimeVersion: String? = nil
    ) {
        self.session = session
        self.familyHasSelectedSession = family.contains(session.rawValue)
        self.maxMessages = max(1, maxMessages)
        self.maxTextBytes = max(Self.structuralCharge, maxTextBytes)
        self.selectionGeneration = selectionGeneration
        let release = OpenCodeStableRelease(runtimeVersion)
        self.usesFirstTokenRate = release?.major == 2 && release?.minor == 4
    }

    var state: OpenCodeConversationState {
        OpenCodeConversationState(
            sessionID: session,
            entries: entries,
            messages: messages,
            replyFooters: replyFooters(),
            location: nil,
            hasOlder: hasOlder,
            revertedAt: revertedAt,
            bottom: bottom,
            gap: gap,
            parent: nil,
            options: OpenCodeConversationOptions(),
            currentTurn: currentTurn(),
            pendingCompactionID: pendingCompactionID,
            selectionGeneration: selectionGeneration,
            syncReasons: syncReasons,
            genericOmissionBlocksCopy: copyBarrier
        )
    }

    var snapshot: OpenCodeConversationUpdate {
        .snapshot(sequence: sequence, state)
    }

    /// The one stored history step. A missing cursor is the fail-closed state.
    var nextOlderReadTarget: OpenCodeConversationReadTarget? {
        guard hasOlder, let oldestCursor else { return nil }
        return .older(cursor: oldestCursor)
    }

    /// Deterministic proxy for the retained state, including every stored
    /// collection and record/element key. Fixed-width scalars and flags are
    /// covered by `minimumRetainedBytes`, the reserved control and ticket
    /// records.
    var retainedBytes: Int {
        measureRetainedBytes()
    }

    // MARK: - Event ingestion

    /// Receives one decoded event and returns the final coalesced read need.
    /// A stale event generation cannot dirty current state.
    mutating func receive(
        _ event: OpenCodeV2Event,
        selectionGeneration: UInt64? = nil
    ) -> OpenCodeConversationInvalidation {
        if let selectionGeneration, selectionGeneration != self.selectionGeneration {
            return .none
        }
        return applyEvent(event)
    }

    mutating func apply(_ event: OpenCodeV2Event) -> [OpenCodeConversationUpdate] {
        receive(event).updates
    }

    mutating func markGap() -> OpenCodeConversationUpdate {
        gap = true
        subscriptionRevision += 1
        windowDirty = true
        resetReadState()
        return snapshotForMutation()
    }

    // MARK: - Read lifecycle

    mutating func beginRead(
        target: OpenCodeConversationReadTarget,
        generation: UInt64,
        subscriptionGeneration: UInt64
    ) throws -> OpenCodeConversationReadTicket {
        guard generation == selectionGeneration else {
            throw OpenCodeConversationProjectionError.generationMismatch
        }
        guard subscriptionGeneration == self.subscriptionGeneration else {
            throw OpenCodeConversationProjectionError.subscriptionMismatch
        }
        guard activeTicket == nil else {
            throw OpenCodeConversationProjectionError.readAlreadyInFlight
        }
        switch target {
        case .window:
            break
        case .message(let messageID):
            guard isResidentAndAdmissible(messageID) else {
                throw OpenCodeConversationProjectionError.messageNotResident(messageID)
            }
        case .older(let cursor):
            guard hasOlder, cursor == oldestCursor else {
                throw OpenCodeConversationProjectionError.cursorMismatch
            }
        }

        if case .window = target { windowDirty = false }
        mutatedWindow = false
        if case .message(let messageID) = target { dirtyMessages.remove(messageID) }
        currentReadIsRefresh = target == .window && explicitRefreshPending
        if currentReadIsRefresh {
            explicitRefreshPending = false
            viewingHistory = false
        }
        currentReadIsFollowUp = !currentReadIsRefresh && expectedFollowUp == target
        expectedFollowUp = nil
        mutatedMessageIDs.removeAll()

        readToken &+= 1
        let ticket = OpenCodeConversationReadTicket(
            target: target,
            selectionGeneration: selectionGeneration,
            subscriptionGeneration: subscriptionGeneration,
            subscriptionRevision: subscriptionRevision,
            residencyRevision: residencyRevision,
            revertRevision: revertRevision,
            readToken: readToken
        )
        activeTicket = StoredReadTicket(
            target: Self.storedTarget(target),
            token: readToken,
            selectionGeneration: selectionGeneration,
            subscriptionGeneration: subscriptionGeneration,
            subscriptionRevision: subscriptionRevision,
            residencyRevision: residencyRevision,
            revertRevision: revertRevision
        )
        return ticket
    }

    private static func storedTarget(
        _ target: OpenCodeConversationReadTarget
    ) -> StoredReadTicket.Target {
        switch target {
        case .window: return .window
        case .message: return .message
        case .older: return .older
        }
    }

    mutating func finishRead(
        ticket: OpenCodeConversationReadTicket,
        result: OpenCodeConversationReadResult
    ) -> OpenCodeConversationReadOutcome {
        guard let active = activeTicket,
              active.token == ticket.readToken,
              active.target == Self.storedTarget(ticket.target),
              active.selectionGeneration == ticket.selectionGeneration,
              active.subscriptionGeneration == ticket.subscriptionGeneration,
              active.subscriptionRevision == ticket.subscriptionRevision,
              active.residencyRevision == ticket.residencyRevision,
              active.revertRevision == ticket.revertRevision else { return .stale }

        let wasFollowUp = currentReadIsFollowUp
        let wasRefresh = currentReadIsRefresh
        let mutatedMessages = mutatedMessageIDs
        let mutatedWindowValue = mutatedWindow
        currentReadIsFollowUp = false
        currentReadIsRefresh = false
        mutatedMessageIDs.removeAll()
        mutatedWindow = false

        guard ticket.selectionGeneration == selectionGeneration,
              ticket.subscriptionGeneration == subscriptionGeneration,
              ticket.subscriptionRevision == subscriptionRevision,
              ticket.residencyRevision == residencyRevision,
              ticket.revertRevision == revertRevision else {
            activeTicket = nil
            return .stale
        }
        let mutated = switch ticket.target {
        case .window:
            mutatedWindowValue
        case .message(let messageID):
            mutatedMessages.contains(messageID)
        case .older:
            false
        }

        switch result {
        case .failure:
            restoreConsumedDirty(for: ticket.target)
            readFailed = true
            activeTicket = nil
            let updates = [snapshotForMutation()]
            return .failed(updates: updates, dirty: hasDirtyState)

        case .message(let message):
            guard case .message(let messageID) = ticket.target,
                  message.id == messageID,
                  isResidentAndAdmissible(messageID) else {
                // A response for another row cannot be applied. Release the read
                // slot and keep the dirty evidence for the next attempt.
                restoreConsumedDirty(for: ticket.target)
                activeTicket = nil
                return .stale
            }
            replaceMessageContents(message)
            readFailed = false
            let retained = mutated && isResidentAndAdmissible(messageID)
            if retained {
                dirtyMessages.insert(messageID)
            }
            var followUp = followUpAfterRead(
                target: .message(messageID),
                wasFollowUp: wasFollowUp,
                mutated: retained
            )
            expectedFollowUp = followUp
            activeTicket = nil
            trimMessageWindow(evictOldest: true)
            accountPendingStepStart(admittedIDs: [messageID])
            if !isResidentAndAdmissible(messageID) {
                // The replacement itself was omitted under the allowance; an
                // omitted row must not carry a message-owned dirty record or a
                // message retry.
                dirtyMessages.remove(messageID)
                if followUp == .message(messageID) {
                    followUp = nil
                    expectedFollowUp = nil
                }
            }
            if followUp == nil, !wasFollowUp, mutatedWindowValue {
                // A window-producing update during this resident read shares the
                // single immediate follow-up allowance; another message's
                // invalidation stays pending for its next concrete trigger.
                followUp = .window
                expectedFollowUp = followUp
            }
            followUp = expectedFollowUp
            return .applied(
                updates: [snapshotForMutation()],
                dirty: retained
                    && isResidentAndAdmissible(messageID)
                    && dirtyMessages.contains(messageID),
                followUp: followUp
            )

        case .window(let page):
            guard case .window = ticket.target else {
                activeTicket = nil
                return .stale
            }
            return finishWindow(
                page,
                older: false,
                wasFollowUp: wasFollowUp,
                wasRefresh: wasRefresh,
                mutatedWindow: mutatedWindowValue,
                mutatedMessages: mutatedMessages
            )

        case .older(let page):
            guard case .older(let cursor) = ticket.target, cursor == oldestCursor else {
                activeTicket = nil
                return .stale
            }
            return finishWindow(
                page,
                older: true,
                wasFollowUp: wasFollowUp,
                wasRefresh: wasRefresh,
                mutatedWindow: mutatedWindowValue,
                mutatedMessages: mutatedMessages
            )
        }
    }

    mutating func flush() -> [OpenCodeConversationUpdate] {
        []
    }

    mutating func requestRefresh(generation: UInt64) -> OpenCodeConversationReadTarget? {
        guard generation == selectionGeneration else { return nil }
        guard !explicitRefreshPending else { return nil }
        explicitRefreshPending = true
        guard activeTicket == nil else { return nil }
        return .window
    }

    /// Host-private scheduling helper for an explicit Refresh round. It exposes only
    /// the next allowed target, never a stored payload or the dirty identifiers.
    mutating func nextDirtyReadTarget(
        excludingMessages: Set<String>,
        excludingWindow: Bool
    ) -> OpenCodeConversationReadTarget? {
        guard activeTicket == nil else { return nil }
        if !excludingWindow, explicitRefreshPending || windowDirty {
            return .window
        }
        let candidates = dirtyMessages
            .filter { !excludingMessages.contains($0) && isResidentAndAdmissible($0) }
            .sorted()
        guard let messageID = candidates.first else { return nil }
        return .message(messageID)
    }

    /// Seeds the composer from the validated session-scoped request lists. The
    /// caller has already checked that every item belongs to the displayed session.
    mutating func hydrateRequests(
        permission: OpenCodePendingPermission?,
        forms: [OpenCodePendingForm]
    ) -> [OpenCodeConversationUpdate] {
        let selectedForm = forms
            .filter { $0.owner == .session(session) }
            .sorted { $0.id < $1.id }
            .first
        guard bottom.permission != permission || bottom.form != selectedForm else {
            return []
        }
        bottom.permission = permission
        bottom.form = selectedForm
        return [snapshotForMutation()]
    }

    mutating func clearPermission(id: String) -> [OpenCodeConversationUpdate] {
        guard bottom.permission?.id == id else { return [] }
        bottom.permission = nil
        return [snapshotForMutation()]
    }

    /// Replace the selected session's queued-user prompts from the provider inbox.
    /// This is presentation state only; it never creates a turn or completion.
    mutating func setQueued(_ queued: [OpenCodeQueuedPrompt]) -> [OpenCodeConversationUpdate] {
        guard bottom.queued != queued else { return [] }
        bottom.queued = queued
        return [snapshotForMutation()]
    }

    mutating func clearFormRequest(
        id: String,
        owner: OpenCodeFormOwner
    ) -> [OpenCodeConversationUpdate] {
        guard clearForm(id: id, owner: owner) else { return [] }
        return [snapshotForMutation()]
    }

    mutating func reconcileSessionContext(
        _ context: OpenCodeV2SessionContext
    ) -> [OpenCodeConversationUpdate] {
        let next = context.revertMessageID
        guard next != revertedAt || revertFailClosed else { return [] }
        revertRevision += 1
        if let next {
            applyRevertFence(next)
        } else {
            revertedAt = nil
            revertFailClosed = false
            revertProven = false
            admissionWithheld = false
            windowDirty = true
        }
        markWindowDirty()
        return [snapshotForMutation()]
    }

    mutating func updateSelectionGeneration(
        _ generation: UInt64
    ) -> [OpenCodeConversationUpdate] {
        guard generation != selectionGeneration else { return [] }
        selectionGeneration = generation
        residencyRevision += 1
        explicitRefreshPending = false
        viewingHistory = false
        resetReadState()
        dirtyMessages.removeAll()
        windowDirty = false
        pendingStepStart = nil
        return [snapshotForMutation()]
    }

    mutating func updateSubscriptionGeneration(
        _ generation: UInt64
    ) -> [OpenCodeConversationUpdate] {
        guard generation != subscriptionGeneration else { return [] }
        subscriptionGeneration = generation
        subscriptionRevision += 1
        resetReadState()
        return [snapshotForMutation()]
    }

    /// Invalidates outstanding read work without touching resident content.
    /// An explicit refresh request survives a re-subscribe; a selection change
    /// clears it because it belongs to the previous selection.
    private mutating func resetReadState() {
        activeTicket = nil
        expectedFollowUp = nil
        currentReadIsFollowUp = false
        currentReadIsRefresh = false
        mutatedMessageIDs.removeAll()
        mutatedWindow = false
    }

    // MARK: - Window replacement

    mutating func applyPage(
        _ page: OpenCodeV2MessagePage,
        older: Bool
    ) -> [OpenCodeConversationUpdate] {
        replaceWindow(page, older: older, reconsiderOmissions: false)
    }

    mutating func replaceWindow(
        _ page: OpenCodeV2MessagePage,
        older: Bool,
        reconsiderOmissions: Bool = false
    ) -> [OpenCodeConversationUpdate] {
        replaceWindowContents(
            page,
            older: older,
            reconsiderOmissions: reconsiderOmissions,
            preserveWindowDirty: false
        )
        readFailed = false
        return [snapshotForMutation()]
    }

    // MARK: - Invalidation

    mutating func invalidate(messageID: String) -> OpenCodeConversationInvalidation {
        let previousState = state
        markMessageDirty(messageID)
        let read = isResidentAndAdmissible(messageID)
            ? readNeed(preferred: .message(messageID))
            : nil
        return OpenCodeConversationInvalidation(
            updates: previousState == state ? [] : [snapshotForMutation()],
            read: read
        )
    }

    // MARK: - Event handling

    private mutating func clearForm(
        id: String, owner: OpenCodeFormOwner
    ) -> Bool {
        guard let form = bottom.form, form.id == id, form.owner == owner else {
            return false
        }
        bottom.form = nil
        return true
    }

    private mutating func applyEvent(
        _ event: OpenCodeV2Event
    ) -> OpenCodeConversationInvalidation {
        switch event.data {
        case .formCreated(let created):
            guard isPlaceable(created.form.owner) else { return .none }
            bottom.form = created.form
            return .init(updates: [snapshotForMutation()], read: nil)
        case .formReplied(let reply):
            guard clearForm(id: reply.formID, owner: reply.owner) else { return .none }
            return .init(updates: [snapshotForMutation()], read: nil)
        case .formCancelled(let cancelled):
            guard clearForm(id: cancelled.formID, owner: cancelled.owner) else { return .none }
            return .init(updates: [snapshotForMutation()], read: nil)
        default:
            break
        }

        guard isSelected(event) else { return .none }

        switch event.data {
        case .permissionAsked(let request):
            bottom.permission = request.pendingPermission
            return .init(updates: [snapshotForMutation()], read: nil)
        case .permissionReplied(let reply):
            guard bottom.permission?.id == reply.requestID else { return .none }
            bottom.permission = nil
            return .init(updates: [snapshotForMutation()], read: nil)
        case .execution(let execution):
            bottom.running = execution.outcome == .started
            markWindowDirty()
            return .init(updates: [snapshotForMutation()], read: readNeed(preferred: nil))
        case .inbox(let inbox):
            let previous = pendingCompactionID
            let refreshWindow: Bool
            switch inbox {
            case .enqueued(_, let inboxID, let itemType):
                if itemType == "compaction", pendingCompactionID != inboxID {
                    pendingCompactionID = inboxID
                }
                refreshWindow = false
            case .delivered(_, let inboxID):
                if pendingCompactionID == inboxID {
                    pendingCompactionID = nil
                }
                refreshWindow = true
            case .cancelled(_, let inboxID):
                if pendingCompactionID == inboxID {
                    pendingCompactionID = nil
                }
                refreshWindow = false
            case .deliveryChanged:
                refreshWindow = false
            }
            if refreshWindow {
                markWindowDirty()
            }
            guard previous != pendingCompactionID || refreshWindow else { return .none }
            return .init(updates: [snapshotForMutation()], read: readNeed(preferred: nil))
        case .compaction(let compaction):
            if compaction.kind == .started,
               let inputID = compaction.inputID,
               pendingCompactionID == inputID {
                pendingCompactionID = nil
            }
            markWindowDirty()
            return .init(updates: [snapshotForMutation()], read: readNeed(preferred: nil))
        case .revert(let revert):
            return applyRevert(revert)
        default:
            guard let invalidation = event.transcriptInvalidation else { return .none }
            return apply(invalidation)
        }
    }

    private mutating func apply(
        _ invalidation: OpenCodeV2TranscriptInvalidation
    ) -> OpenCodeConversationInvalidation {
        let previousState = state
        if case .window = invalidation.scope {
            markWindowDirty()
        } else if let messageID = invalidation.messageID {
            if usesFirstTokenRate, let startedAt = invalidation.stepStartedAt {
                beginPendingStepStart(messageID: messageID, startedAt: startedAt)
            }
            markMessageDirty(messageID)
            if case .windowAndMessage = invalidation.scope { markWindowDirty() }
        }
        // Retention may evict or omit content without changing the set of sync
        // reasons. A function-local before/after comparison publishes that final
        // consumer-visible state; the snapshot itself is not stored.
        let updates = previousState == state ? [] : [snapshotForMutation()]
        let read: OpenCodeConversationReadTarget?
        if case .message = invalidation.scope {
            read = invalidation.messageID.flatMap { messageID in
                isResidentAndAdmissible(messageID) ? readNeed(preferred: .message(messageID)) : nil
            }
        } else {
            read = readNeed(preferred: nil)
        }
        return .init(updates: updates, read: read)
    }

    private mutating func applyRevert(
        _ revert: OpenCodeV2RevertEvent
    ) -> OpenCodeConversationInvalidation {
        switch revert {
        case .staged(_, let messageID):
            revertRevision += 1
            applyRevertFence(messageID)
            markWindowDirty()
            return .init(updates: [snapshotForMutation()], read: readNeed(preferred: nil))
        case .cleared, .committed:
            // An event is only a change signal. Current Session.Info owns the fence.
            revertRevision += 1
            markWindowDirty()
            admissionWithheld = revertedAt != nil || revertFailClosed
            return .init(updates: [snapshotForMutation()], read: readNeed(preferred: nil))
        }
    }

    // MARK: - Dirty and read needs

    private mutating func markMessageDirty(_ messageID: String) {
        guard isResidentAndAdmissible(messageID) else {
            if let activeTicket, case .window = activeTicket.target {
                mutatedWindow = true
                markWindowDirty()
            }
            return
        }
        dirtyMessages.insert(messageID)
        if let activeTicket {
            mutatedMessageIDs.insert(messageID)
            if case .window = activeTicket.target {
                mutatedWindow = true
            }
        }
        if retainedBytes > maxTextBytes { trimMessageWindow(evictOldest: true) }
    }

    private mutating func markWindowDirty() {
        windowDirty = true
        if activeTicket != nil {
            mutatedWindow = true
        }
        if retainedBytes > maxTextBytes { trimMessageWindow(evictOldest: true) }
    }

    /// Bookkeeping is charged; the growing call must still fit before publishing.
    private func readNeed(
        preferred: OpenCodeConversationReadTarget?
    ) -> OpenCodeConversationReadTarget? {
        guard activeTicket == nil else { return nil }
        if explicitRefreshPending || windowDirty { return .window }
        return preferred
    }

    private var hasDirtyState: Bool {
        !dirtyMessages.isEmpty || windowDirty || admissionWithheld
    }

    private mutating func followUpAfterRead(
        target: OpenCodeConversationReadTarget,
        wasFollowUp: Bool,
        mutated: Bool
    ) -> OpenCodeConversationReadTarget? {
        if explicitRefreshPending {
            // The queued refresh owns a fresh round. Keep the bit until that
            // window read starts so it cannot be mistaken for the provider
            // follow-up allowance.
            return .window
        }
        guard mutated, !wasFollowUp else { return nil }
        switch target {
        case .window:
            return .window
        case .message(let messageID):
            return .message(messageID)
        case .older:
            return nil
        }
    }

    private mutating func restoreConsumedDirty(for target: OpenCodeConversationReadTarget) {
        switch target {
        case .window:
            windowDirty = true
        case .message(let messageID):
            if isResidentAndAdmissible(messageID) {
                dirtyMessages.insert(messageID)
            }
        case .older:
            break
        }
    }

    // MARK: - Read completion

    private mutating func finishWindow(
        _ page: OpenCodeV2MessagePage,
        older: Bool,
        wasFollowUp: Bool,
        wasRefresh: Bool,
        mutatedWindow: Bool,
        mutatedMessages: Set<String>
    ) -> OpenCodeConversationReadOutcome {
        let mutated = mutatedWindow || (!older && !mutatedMessages.isEmpty)
        replaceWindowContents(
            page,
            older: older,
            reconsiderOmissions: wasRefresh,
            preserveWindowDirty: mutated,
            changedDuringRead: mutatedMessages
        )
        readFailed = false
        if older, !messages.isEmpty {
            viewingHistory = true
        }
        dirtyMessages.formUnion(mutatedMessages.filter(isResidentAndAdmissible))
        var followUp = followUpAfterRead(
            target: older ? .older(cursor: oldestCursor ?? "") : .window,
            wasFollowUp: wasFollowUp,
            mutated: mutated
        )
        expectedFollowUp = followUp
        activeTicket = nil
        trimMessageWindow(evictOldest: true)
        followUp = expectedFollowUp
        return .applied(
            updates: [snapshotForMutation()],
            dirty: hasDirtyState,
            followUp: followUp
        )
    }

    private mutating func replaceWindowContents(
        _ page: OpenCodeV2MessagePage,
        older: Bool,
        reconsiderOmissions: Bool,
        preserveWindowDirty: Bool,
        changedDuringRead: Set<String> = []
    ) {
        let previousEntries = entries
        let previousMessages = messages

        gap = false
        readFailed = false

        var pageMessages = page.messages
        var boundaryFound = false
        if let revertedAt {
            if let index = pageMessages.firstIndex(where: { $0.id == revertedAt }) {
                pageMessages = Array(pageMessages[..<index])
                boundaryFound = true
            }
        }

        if older, page.messages.isEmpty {
            // An empty cursor response cannot distinguish a deleted anchor from
            // exhausted history. Keep the one stored step and show pending state.
            admissionWithheld = hasOlder || revertFailClosed
            reduceControlsToFit()
            return
        }

        if revertFailClosed {
            messages = []
            entries = []
            assistantTurnMetadata = [:]
            dirtyMessages.removeAll()
            pendingStepStart = nil
            omissions.removeAll()
            historyPrefixCount = 0
            admissionWithheld = true
            windowDirty = true
            if page.next != nil { oldestCursor = page.next }
            reduceControlsToFit()
            return
        }

        let result = older
            ? olderCandidate(
                pageMessages: pageMessages, boundaryFound: boundaryFound,
                previousMessages: previousMessages
            )
            : recentCandidate(
                pageMessages: pageMessages, boundaryFound: boundaryFound,
                previousMessages: previousMessages, reconsiderOmissions: reconsiderOmissions,
                historyView: viewingHistory
            )
        let admittedIDs = result.admittedIDs

        if result.withheld {
            // Retain existing evidence and disclose pending synchronization. A
            // failed proof is not an automatic retry trigger.
            messages = previousMessages
            entries = previousEntries
            admissionWithheld = true
            windowDirty = true
            if page.next != nil || (older && !page.messages.isEmpty) {
                oldestCursor = page.next
            }
            hasOlder = oldestCursor != nil || (older && hasOlder)
            if !older, !pageMessages.isEmpty {
                pendingNewContent = true
            }
            reduceControlsToFit()
            return
        }

        messages = result.messages
        entries = result.entries
        assistantTurnMetadata = result.metadata
        if older {
            historyPrefixCount = min(
                messages.count,
                Self.add(historyPrefixCount, max(0, messages.count - previousMessages.count))
            )
        } else {
            historyPrefixCount = min(historyPrefixCount, messages.count)
        }

        if boundaryFound {
            revertProven = true
        }
        admissionWithheld = false

        let oldIDs = Set(previousMessages.map(\.id))
        let newIDs = Set(messages.map(\.id))
        let dropped = oldIDs.subtracting(newIDs)
        omissions.removeAll { dropped.contains($0) || admittedIDs.contains($0) }
        dirtyMessages.subtract(dropped)
        dirtyMessages = dirtyMessages.filter { messageID in
            let resident = messages.contains { $0.id == messageID }
            return resident
                && (!admittedIDs.contains(messageID)
                    || older
                    || changedDuringRead.contains(messageID))
        }

        let beforeTrim = messages
        let preferredOmissions = older
            ? Set<String>()
            : Set(previousMessages.map(\.id)).intersection(Set(pageMessages.map(\.id)))
        trimMessageWindow(evictOldest: !older, preferOmitIDs: preferredOmissions)
        if !beforeTrim.isEmpty, messages.count < beforeTrim.count, !older {
            let evictedPrefix = Array(beforeTrim.prefix(beforeTrim.count - messages.count))
            if !evictedPrefix.isEmpty {
                startsAtTurnBoundary = boundaryAfterEviction(
                    from: beforeTrim,
                    dropped: evictedPrefix.count
                )
                hasOlder = true
            }
        }

        if older {
            if !page.messages.isEmpty || page.next != nil {
                oldestCursor = page.next
            }
            hasOlder = oldestCursor != nil || pendingNewContent
            startsAtTurnBoundary = !messages.isEmpty && page.next == nil
            if !messages.isEmpty {
                viewingHistory = true
            }
        } else {
            if !viewingHistory {
                if page.next != nil {
                    oldestCursor = page.next
                } else if previousMessages.isEmpty {
                    oldestCursor = nil
                }
            }
            if previousMessages.isEmpty {
                startsAtTurnBoundary = page.next == nil
            }
            hasOlder = oldestCursor != nil || hasOlder || messages.count < beforeTrim.count
            // A successful current recent reconciliation proves the visible
            // window again. Only an active history view or a deliberately
            // deferred new window keeps new-content state pending.
            pendingNewContent = viewingHistory || result.deferredNewContent
        }

        if !older, !preserveWindowDirty {
            windowDirty = false
        }
        if admittedIDs.isEmpty, !pageMessages.isEmpty, !result.deferredNewContent {
            // Nothing could be proven despite an HTTP success.
            admissionWithheld = true
        }

        reduceControlsToFit()
        accountPendingStepStart(admittedIDs: admittedIDs)

        if previousMessages != messages || previousEntries != entries {
            residencyRevision += 1
        }
    }

    private struct CandidateResult {
        let messages: [OpenCodeMessageFact]
        let entries: [OpenCodeConversationEntry]
        let metadata: [String: OpenCodeV2TurnMetadata]
        let admittedIDs: Set<String>
        let withheld: Bool
        var deferredNewContent = false
    }

    private func withheldCandidate(
        messages: [OpenCodeMessageFact] = [],
        entries: [OpenCodeConversationEntry] = [],
        metadata: [String: OpenCodeV2TurnMetadata] = [:]
    ) -> CandidateResult {
        CandidateResult(
            messages: messages, entries: entries, metadata: metadata,
            admittedIDs: [], withheld: true
        )
    }

    private func updateTurn(
        _ page: OpenCodeV2Message,
        in metadata: inout [String: OpenCodeV2TurnMetadata]
    ) {
        if let turn = page.turn {
            metadata[page.id] = turn
        } else {
            metadata.removeValue(forKey: page.id)
        }
    }

    private func recentCandidate(
        pageMessages: [OpenCodeV2Message],
        boundaryFound: Bool,
        previousMessages: [OpenCodeMessageFact],
        reconsiderOmissions: Bool,
        historyView: Bool
    ) -> CandidateResult {
        let previousIDs = Set(previousMessages.map(\.id))
        let pageIDs = Set(pageMessages.map(\.id))
        let pageByID = Dictionary(uniqueKeysWithValues: pageMessages.map { ($0.id, $0) })
        var metadata = assistantTurnMetadata
        var admittedIDs: Set<String> = []

        guard !revertFailClosed else {
            return withheldCandidate(messages: previousMessages, entries: entries, metadata: metadata)
        }
        if revertedAt != nil, !boundaryFound {
            guard revertProven, !previousMessages.isEmpty else {
                return withheldCandidate()
            }
            return residentCandidate(
                pageMessages: pageMessages, previousMessages: previousMessages,
                reconsiderOmissions: reconsiderOmissions,
                withheld: !pageIDs.isSubset(of: previousIDs)
            )
        }
        let initial = previousMessages.isEmpty
            && admissionFloorID == nil
            && !admissionFloorFailClosed
            && omissions.isEmpty
        if historyView, !initial {
            var result = residentCandidate(
                pageMessages: pageMessages, previousMessages: previousMessages,
                reconsiderOmissions: reconsiderOmissions, withheld: false
            )
            result.deferredNewContent = true
            return result
        }
        if initial {
            for page in pageMessages { updateTurn(page, in: &metadata) }
            return CandidateResult(
                messages: pageMessages.map(\.fact),
                entries: pageMessages.flatMap { $0.entries(ordinal: 0) },
                metadata: metadata, admittedIDs: pageIDs, withheld: false
            )
        }
        guard !admissionFloorFailClosed else {
            return withheldCandidate(messages: previousMessages, entries: entries, metadata: metadata)
        }
        let floorAnchor = admissionFloorID.flatMap { pageIDs.contains($0) ? $0 : nil }
        let residentAnchors = pageMessages.compactMap { page -> String? in
            guard previousIDs.contains(page.id), !omissions.contains(page.id),
                  let index = previousMessages.firstIndex(where: { $0.id == page.id }),
                  index >= historyPrefixCount else { return nil }
            if let floor = admissionFloorID,
               let floorIndex = previousMessages.firstIndex(where: { $0.id == floor }),
               index <= floorIndex {
                return nil
            }
            return page.id
        }
        guard let anchorID = floorAnchor ?? residentAnchors.last,
              let anchorIndex = pageMessages.firstIndex(where: { $0.id == anchorID }) else {
            return withheldCandidate(messages: previousMessages, entries: entries, metadata: metadata)
        }
        var candidate = previousMessages
        var indexByID: [String: Int] = [:]
        for (index, fact) in candidate.enumerated() { indexByID[fact.id] = index }
        let floorIndex = admissionFloorID.flatMap { floor in
            pageMessages.firstIndex { $0.id == floor }
        }
        for (pageIndex, page) in pageMessages.enumerated() {
            if let index = indexByID[page.id] {
                if omissions.contains(page.id), !reconsiderOmissions { continue }
                candidate[index] = page.fact
            } else if pageIndex > anchorIndex,
                      reconsiderOmissions || !omissions.contains(page.id),
                      floorIndex.map({ pageIndex > $0 }) ?? true {
                candidate.append(page.fact)
            } else {
                continue
            }
            admittedIDs.insert(page.id)
            updateTurn(page, in: &metadata)
        }
        return CandidateResult(
            messages: candidate,
            entries: rebuildEntries(
                messages: candidate, pageByID: pageByID, previousEntries: entries,
                reconsiderOmissions: reconsiderOmissions, admittedIDs: admittedIDs
            ),
            metadata: metadata, admittedIDs: admittedIDs, withheld: false
        )
    }

    private func residentCandidate(
        pageMessages: [OpenCodeV2Message],
        previousMessages: [OpenCodeMessageFact],
        reconsiderOmissions: Bool,
        withheld: Bool
    ) -> CandidateResult {
        let pageByID = Dictionary(uniqueKeysWithValues: pageMessages.map { ($0.id, $0) })
        var candidate = previousMessages
        var metadata = assistantTurnMetadata
        var admittedIDs: Set<String> = []
        for (index, fact) in candidate.enumerated() {
            guard let page = pageByID[fact.id],
                  reconsiderOmissions || !omissions.contains(fact.id) else { continue }
            candidate[index] = page.fact
            updateTurn(page, in: &metadata)
            admittedIDs.insert(fact.id)
        }
        return CandidateResult(
            messages: candidate,
            entries: rebuildEntries(
                messages: candidate, pageByID: pageByID, previousEntries: entries,
                reconsiderOmissions: reconsiderOmissions, admittedIDs: admittedIDs
            ),
            metadata: metadata, admittedIDs: admittedIDs, withheld: withheld
        )
    }

    private func olderCandidate(
        pageMessages: [OpenCodeV2Message],
        boundaryFound: Bool,
        previousMessages: [OpenCodeMessageFact]
    ) -> CandidateResult {
        guard !revertFailClosed,
              !admissionFloorFailClosed,
              revertedAt == nil || boundaryFound || revertProven else {
            return withheldCandidate()
        }
        let previousIDs = Set(previousMessages.map(\.id))
        let pageByID = Dictionary(uniqueKeysWithValues: pageMessages.map { ($0.id, $0) })
        var metadata = assistantTurnMetadata
        var admittedIDs: Set<String> = []
        // Older snapshots cannot overwrite a resident newer row.
        let added = pageMessages.filter { !previousIDs.contains($0.id) }
        for page in added {
            admittedIDs.insert(page.id)
            updateTurn(page, in: &metadata)
        }
        let candidate = added.map(\.fact) + previousMessages
        return CandidateResult(
            messages: candidate,
            entries: rebuildEntries(
                messages: candidate, pageByID: pageByID, previousEntries: entries,
                reconsiderOmissions: true, admittedIDs: admittedIDs
            ),
            metadata: metadata, admittedIDs: admittedIDs, withheld: false
        )
    }

    private func rebuildEntries(
        messages: [OpenCodeMessageFact],
        pageByID: [String: OpenCodeV2Message],
        previousEntries: [OpenCodeConversationEntry],
        reconsiderOmissions: Bool,
        admittedIDs: Set<String>
    ) -> [OpenCodeConversationEntry] {
        var result: [OpenCodeConversationEntry] = []
        for fact in messages {
            if omissions.contains(fact.id), !reconsiderOmissions { continue }
            if admittedIDs.contains(fact.id), let page = pageByID[fact.id] {
                result.append(contentsOf: page.entries(ordinal: 0))
            } else {
                result.append(contentsOf: previousEntries.filter { $0.messageID == fact.id })
            }
        }
        return result
    }

    private mutating func replaceMessageContents(
        _ message: OpenCodeV2Message
    ) {
        guard isResidentAndAdmissible(message.id),
              let index = messages.firstIndex(where: { $0.id == message.id }) else { return }
        messages[index] = message.fact
        if let turn = message.turn {
            assistantTurnMetadata[message.id] = turn
        } else {
            assistantTurnMetadata.removeValue(forKey: message.id)
        }
        entries.removeAll { $0.messageID == message.id }

        let laterIDs = Set(messages[(index + 1)...].map(\.id))
        let newEntries = message.entries(ordinal: 0)
        if let insertion = entries.firstIndex(where: { laterIDs.contains($0.messageID) }) {
            entries.insert(contentsOf: newEntries, at: insertion)
        } else {
            entries.append(contentsOf: newEntries)
        }
        dirtyMessages.remove(message.id)
        if retainedBytes > maxTextBytes {
            omitMessage(message.id)
        }
        reduceControlsToFit()
    }

    // MARK: - Revert admission

    private mutating func applyRevertFence(_ messageID: String) {
        setRevertFence(messageID)
        revertProven = false
        pendingStepStart = nil
        guard revertedAt != nil else {
            admissionWithheld = true
            return
        }
        if let boundary = messages.firstIndex(where: { $0.id == messageID }) {
            let removed = Set(messages[boundary...].map(\.id))
            messages.removeSubrange(boundary...)
            historyPrefixCount = min(historyPrefixCount, messages.count)
            entries.removeAll { removed.contains($0.messageID) }
            assistantTurnMetadata = assistantTurnMetadata.filter { !removed.contains($0.key) }
            dirtyMessages.subtract(removed)
            mutatedMessageIDs.subtract(removed)
            omissions.removeAll { removed.contains($0) }
            revertProven = true
            admissionWithheld = false
            residencyRevision += 1
        } else {
            clearWindowForUnprovenFence()
            admissionWithheld = true
        }
    }

    private mutating func setRevertFence(_ messageID: String) {
        revertedAt = messageID
        revertFailClosed = false
        if retainedBytes > maxTextBytes {
            // Keep the reject visible without retaining an unchargeable ID.
            revertedAt = nil
            revertFailClosed = true
            genericOmission = true
            admissionWithheld = true
            clearWindowForUnprovenFence()
        }
    }

    private mutating func clearWindowForUnprovenFence() {
        messages.removeAll()
        entries.removeAll()
        assistantTurnMetadata.removeAll()
        dirtyMessages.removeAll()
        mutatedMessageIDs.removeAll()
        pendingStepStart = nil
        omissions.removeAll()
        historyPrefixCount = 0
        hasOlder = oldestCursor != nil
        startsAtTurnBoundary = false
        residencyRevision += 1
    }

    // MARK: - Budgets and accounting

    private mutating func trimMessageWindow(
        evictOldest: Bool,
        preferOmitIDs: Set<String> = []
    ) {
        while messages.count > maxMessages {
            let id = evictOldest ? messages.first!.id : messages.last!.id
            evictMessage(id, oldest: evictOldest)
        }

        while retainedBytes > maxTextBytes {
            let preferred = preferOmitIDs
                .filter { id in messages.contains { $0.id == id } && !omissions.contains(id) }
                .max { messageUnitCost($0) < messageUnitCost($1) }
            if let preferred {
                omitMessage(preferred)
                continue
            }
            if let oversized = messages.first(where: {
                !omissions.contains($0.id)
                    && Self.add(minimumRetainedBytes, messageUnitCost($0.id)) > maxTextBytes
            }) {
                omitMessage(oversized.id)
                continue
            }
            if messages.count > 1 {
                let id = evictOldest ? messages.first!.id : messages.last!.id
                evictMessage(id, oldest: evictOldest)
                continue
            }
            if let only = messages.first, !omissions.contains(only.id) {
                omitMessage(only.id)
                continue
            }
            guard reduceOneControl() else { break }
        }
    }

    /// Drops one charged control record. Returns false only when the remaining
    /// state is the reserved control/ticket record, which creation proved fits.
    private mutating func reduceOneControl() -> Bool {
        guard retainedBytes > maxTextBytes else { return false }
        if let omitted = omissions.first {
            removeMessageUnit(omitted)
            genericOmission = true
            copyBarrier = true
            return true
        }
        if admissionFloorID != nil {
            admissionFloorID = nil
            admissionFloorFailClosed = true
            return true
        }
        if oldestCursor != nil {
            oldestCursor = nil
            hasOlder = false
            genericOmission = true
            return true
        }
        if pendingCompactionID != nil {
            pendingCompactionID = nil
            genericOmission = true
            return true
        }
        if pendingStepStart?.messageID != nil {
            // A tight budget may lose the ID, but not the fixed-width rate hold.
            pendingStepStart?.messageID = nil
            return true
        }
        if bottom.form != nil {
            bottom.form = nil
            genericOmission = true
            return true
        }
        if bottom.permission != nil {
            bottom.permission = nil
            genericOmission = true
            return true
        }
        if !bottom.queued.isEmpty {
            bottom.queued = []
            genericOmission = true
            return true
        }
        if !bottom.subagents.isEmpty {
            bottom.subagents = []
            genericOmission = true
            return true
        }
        if revertedAt != nil {
            revertedAt = nil
            revertFailClosed = true
            genericOmission = true
            admissionWithheld = true
            clearWindowForUnprovenFence()
            return true
        }
        if expectedFollowUp != nil {
            expectedFollowUp = nil
            return true
        }
        if activeTicket != nil {
            resetReadState()
            genericOmission = true
            return true
        }
        return false
    }

    private mutating func reduceControlsToFit() {
        while reduceOneControl() {}
    }

    private func messageUnitCost(_ messageID: String) -> Int {
        var cost = Self.structuralCharge
        if let fact = messages.first(where: { $0.id == messageID }) {
            cost = Self.add(cost, Self.cost(fact))
        }
        for entry in entries where entry.messageID == messageID {
            cost = Self.add(cost, Self.cost(entry))
        }
        if let metadata = assistantTurnMetadata[messageID] {
            cost = Self.add(cost, Self.cost(key: messageID, metadata: metadata))
        }
        return cost
    }

    private mutating func omitMessage(_ messageID: String) {
        guard let index = messages.firstIndex(where: { $0.id == messageID }) else { return }
        if omissions.contains(messageID) {
            removeMessageUnit(messageID)
            genericOmission = true
            copyBarrier = true
            return
        }
        let fact = messages[index]
        entries.removeAll { $0.messageID == messageID }
        assistantTurnMetadata.removeValue(forKey: messageID)
        dirtyMessages.remove(messageID)
        mutatedMessageIDs.remove(messageID)
        // A compaction placeholder is rendered as an answer slot so Core copy
        // cannot fall back to an earlier reply; the omission marker discloses it.
        let kind: OpenCodeMessageKind = fact.kind == .compaction ? .assistant : fact.kind
        let placeholder = OpenCodeMessageFact(id: fact.id, kind: kind, created: fact.created)
        if Self.add(
            minimumRetainedBytes,
            Self.add(Self.cost(placeholder), Self.recordCost([messageID]))
        ) <= maxTextBytes {
            messages[index] = placeholder
            omissions.append(messageID)
        } else {
            removeMessageUnit(messageID)
            genericOmission = true
            copyBarrier = true
        }
        residencyRevision += 1
    }

    private mutating func evictMessage(_ messageID: String, oldest: Bool) {
        removeMessageUnit(messageID)
        if oldest {
            hasOlder = true
            if !admissionFloorFailClosed {
                admissionFloorID = messageID
            }
        } else {
            pendingNewContent = true
        }
        residencyRevision += 1
    }

    private mutating func removeMessageUnit(_ messageID: String) {
        if let index = messages.firstIndex(where: { $0.id == messageID }) {
            if index < historyPrefixCount { historyPrefixCount -= 1 }
            messages.remove(at: index)
        }
        entries.removeAll { $0.messageID == messageID }
        assistantTurnMetadata.removeValue(forKey: messageID)
        dirtyMessages.remove(messageID)
        mutatedMessageIDs.remove(messageID)
        omissions.removeAll { $0 == messageID }
        residencyRevision += 1
    }

    private func measureRetainedBytes() -> Int {
        var cost = minimumRetainedBytes
        for fact in messages {
            cost = Self.add(cost, Self.cost(fact))
        }
        for entry in entries {
            cost = Self.add(cost, Self.cost(entry))
        }
        for (key, metadata) in assistantTurnMetadata {
            cost = Self.add(cost, Self.cost(key: key, metadata: metadata))
        }
        for collection in [dirtyMessages, mutatedMessageIDs, Set(omissions)] {
            for messageID in collection {
                cost = Self.add(cost, Self.recordCost([messageID]))
            }
        }
        for value in [
            admissionFloorID, oldestCursor, revertedAt, pendingCompactionID,
            pendingStepStart?.messageID,
        ] {
            if let value { cost = Self.add(cost, Self.recordCost([value])) }
        }
        // The active ticket is fixed-width and covered by the reserved slot in
        // `minimumRetainedBytes`; only a pending follow-up target is variable.
        if let expectedFollowUp {
            cost = Self.add(cost, Self.recordCost([targetCost(expectedFollowUp)]))
        }
        cost = Self.add(cost, Self.cost(bottom))
        return cost
    }

    private func targetCost(_ target: OpenCodeConversationReadTarget) -> String {
        switch target {
        case .window:
            return "window"
        case .message(let messageID):
            return messageID
        case .older(let cursor):
            return cursor
        }
    }

    private var syncReasons: [OpenCodeConversationSyncReason] {
        var reasons: Set<OpenCodeConversationSyncReason> = []
        if !dirtyMessages.isEmpty || windowDirty || pendingNewContent || admissionWithheld {
            reasons.insert(.recovering)
        }
        if readFailed {
            reasons.insert(.readFailed)
        }
        if !omissions.isEmpty || genericOmission || admissionFloorID != nil
            || admissionFloorFailClosed || revertFailClosed {
            reasons.insert(.locallyOmitted)
        }
        return OpenCodeConversationSyncReason.allCases.filter { reasons.contains($0) }
    }

    private func isResidentAndAdmissible(_ messageID: String) -> Bool {
        guard !revertFailClosed, !omissions.contains(messageID),
              messages.contains(where: { $0.id == messageID }) else { return false }
        if let revertedAt {
            if let boundary = messages.firstIndex(where: { $0.id == revertedAt }) {
                guard let index = messages.firstIndex(where: { $0.id == messageID }) else {
                    return false
                }
                return index < boundary
            }
            return revertProven
        }
        return true
    }

    // MARK: - Footers and turn lines

    private func replyFooters() -> [OpenCodeReplyFooter] {
        guard !messages.isEmpty, !copyBarrier else { return [] }
        let entriesByMessageID = Dictionary(grouping: entries, by: \.messageID)
        var footers: [OpenCodeReplyFooter] = []
        var previousIdleIndex: Int?

        for index in messages.indices where messages[index].kind == .idle {
            let start: Int?
            if let previousIdleIndex {
                start = previousIdleIndex + 1
            } else if startsAtTurnBoundary {
                start = 0
            } else {
                start = nil
            }
            previousIdleIndex = index

            guard let start, start < index else { continue }
            var anchor: OpenCodeConversationEntry?
            for messageIndex in start..<index {
                let messageID = messages[messageIndex].id
                if let messageEntries = entriesByMessageID[messageID],
                   let last = messageEntries.last {
                    anchor = last
                }
            }
            guard let anchor else { continue }

            let range = start..<index
            if range.contains(where: { omissions.contains(messages[$0].id) }) {
                continue
            }
            let input = firstInput(in: range)
            let lastAssistant = messages[range].last { $0.kind == .assistant }
            let metadata = lastAssistant.flatMap { assistantTurnMetadata[$0.id] }
            let line = OpenCodeTurnLine(
                agent: metadata?.agent,
                providerID: metadata?.providerID,
                modelID: metadata?.modelID,
                variant: metadata?.variant,
                tokensPerSecond: footerTokensPerSecond(
                    in: range,
                    inputLoaded: input != nil
                )
            )
            let duration: TimeInterval?
            if let input, let completed = lastAssistant?.assistantCompleted {
                duration = max(0, completed.timeIntervalSince(input.created))
            } else {
                duration = nil
            }
            footers.append(OpenCodeReplyFooter(
                boundaryMessageID: messages[index].id,
                lastEntryID: anchor.id,
                nextMessageID: index + 1 < messages.count ? messages[index + 1].id : nil,
                finished: messages[index].created,
                line: line,
                duration: duration,
                interrupted: metadata?.interrupted ?? false
            ))
        }
        return footers
    }

    private func currentTurn() -> OpenCodeRunningTurn? {
        guard !messages.isEmpty else { return nil }
        let lastIdle = messages.lastIndex { $0.kind == .idle }
        let start: Int
        if let lastIdle {
            guard lastIdle + 1 < messages.count else { return nil }
            start = lastIdle + 1
        } else if startsAtTurnBoundary {
            start = 0
        } else {
            return nil
        }
        let range = start..<messages.count
        guard let input = firstInput(in: range) else { return nil }
        let latestAssistant = messages[range].last { $0.kind == .assistant }
        let metadata = latestAssistant.flatMap { assistantTurnMetadata[$0.id] }
        return OpenCodeRunningTurn(
            line: OpenCodeTurnLine(
                agent: metadata?.agent,
                providerID: metadata?.providerID,
                modelID: metadata?.modelID,
                variant: metadata?.variant,
                tokensPerSecond: runningTokensPerSecond(in: range)
            ),
            startedAt: input.created
        )
    }

    private func firstInput(in range: Range<Int>) -> OpenCodeMessageFact? {
        for index in range where messages[index].kind == .user || messages[index].kind == .synthetic {
            return messages[index]
        }
        return nil
    }

    private func footerTokensPerSecond(
        in range: Range<Int>,
        inputLoaded: Bool
    ) -> Double? {
        guard inputLoaded else { return nil }
        let steps = messages[range].filter { $0.kind == .assistant }
        guard !steps.isEmpty else { return nil }
        let durations = steps.compactMap(stepDuration)
        guard durations.count == steps.count else { return nil }
        return tokensPerSecond(steps: steps, durations: durations)
    }

    private func runningTokensPerSecond(in range: Range<Int>) -> Double? {
        guard !usesFirstTokenRate else {
            // 2.4.x rate covers every assistant step of the turn and is
            // unavailable until each one has a streamed body. A Step.Started row
            // is withheld until an authoritative read accounts for it, so the
            // dirty snapshot does not republish the previous step's rate.
            guard pendingStepStart == nil else { return nil }
            let steps = messages[range].filter { $0.kind == .assistant }
            guard !steps.isEmpty else { return nil }
            let durations = steps.compactMap(stepDuration)
            guard durations.count == steps.count else { return nil }
            return tokensPerSecond(steps: steps, durations: durations)
        }
        // 2.2.x keeps its completed-step rate visible while the next step is
        // still unstreamed; its rate counts from request dispatch.
        let complete = messages[range].filter {
            $0.kind == .assistant && $0.assistantStreamed != nil && $0.generatedTokens != nil
        }
        let durations = complete.compactMap { step -> Double? in
            guard let streamed = step.assistantStreamed else { return nil }
            let value = streamed.timeIntervalSince(step.created)
            guard value.isFinite else { return nil }
            return max(0, value)
        }
        guard durations.count == complete.count, !complete.isEmpty else { return nil }
        return tokensPerSecond(steps: complete, durations: durations)
    }

    /// 2.2.x counts from request dispatch. 2.4.x adds `time.firstToken` and
    /// counts only the provider's streaming window after it.
    private func stepDuration(_ step: OpenCodeMessageFact) -> Double? {
        guard let streamed = step.assistantStreamed else { return nil }
        let start: Date
        if usesFirstTokenRate {
            start = assistantTurnMetadata[step.id]?.firstToken ?? step.created
        } else {
            start = step.created
        }
        let value = streamed.timeIntervalSince(start)
        guard value.isFinite else { return nil }
        return max(0, value)
    }

    private mutating func beginPendingStepStart(messageID: String, startedAt: Date) {
        guard pendingStepStart.map({ $0.startedAt <= startedAt }) ?? true,
              !messages.contains(where: { $0.kind == .idle && $0.created > startedAt }) else { return }
        pendingStepStart = (messageID, startedAt)
    }

    private mutating func accountPendingStepStart(admittedIDs: Set<String>) {
        guard let pendingStepStart else { return }
        // Step.Started's dispatch time is stored as the assistant's created
        // time, including when a restart reuses the ID. A same-time idle can't
        // order itself against a missing step, so require a later boundary.
        if messages.contains(where: { row in
            guard admittedIDs.contains(row.id), !omissions.contains(row.id) else { return false }
            switch row.kind {
            case .assistant:
                return row.id == pendingStepStart.messageID && row.created >= pendingStepStart.startedAt
            case .idle:
                return row.created > pendingStepStart.startedAt
            default:
                return false
            }
        }) {
            self.pendingStepStart = nil
        }
    }

    private func tokensPerSecond(
        steps: [OpenCodeMessageFact],
        durations: [Double]
    ) -> Double? {
        guard steps.count == durations.count, !steps.isEmpty else { return nil }
        var totalTokens = 0
        for step in steps {
            let (value, overflow) = totalTokens.addingReportingOverflow(step.generatedTokens ?? 0)
            guard !overflow else { return nil }
            totalTokens = value
        }
        let totalDuration = durations.reduce(0, +)
        guard totalTokens > 0, totalDuration.isFinite, totalDuration > 0 else { return nil }
        let value = Double(totalTokens) / totalDuration
        return value.isFinite ? value : nil
    }

    private func boundaryAfterEviction(
        from before: [OpenCodeMessageFact],
        dropped: Int
    ) -> Bool {
        guard dropped > 0, dropped < before.count else { return false }
        return before[dropped - 1].kind == .idle
    }

    // MARK: - Updates

    private mutating func snapshotForMutation() -> OpenCodeConversationUpdate {
        trimMessageWindow(evictOldest: true)
        return .snapshot(sequence: nextSequence(), state)
    }

    private mutating func nextSequence() -> UInt64 {
        sequence += 1
        return sequence
    }

    // MARK: - Filtering

    private func isSelected(_ event: OpenCodeV2Event) -> Bool {
        guard familyHasSelectedSession, let sessionID = event.sessionID else {
            return false
        }
        return sessionID == session.rawValue
    }

    private func isPlaceable(_ owner: OpenCodeFormOwner) -> Bool {
        switch owner {
        case .session(let ownerSession):
            return ownerSession == session
        case .global:
            return true
        case .unknown:
            return false
        }
    }

    // MARK: - Cost table

    private static func add(_ lhs: Int, _ rhs: Int) -> Int {
        let (value, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? Int.max : value
    }

    private static func recordCost(_ strings: [String?]) -> Int {
        var cost = structuralCharge
        for string in strings {
            cost = add(cost, string?.utf8.count ?? 0)
        }
        return cost
    }

    private static func cost(_ fact: OpenCodeMessageFact) -> Int {
        var cost = recordCost([fact.id])
        switch fact.compaction {
        case .running(let summary), .completed(let summary, _):
            cost = add(cost, summary.utf8.count)
        case .failed(let error):
            cost = add(cost, error.utf8.count)
        case .cancelled, .none:
            break
        }
        return cost
    }

    private static func cost(_ entry: OpenCodeConversationEntry) -> Int {
        var cost = recordCost([entry.id, entry.messageID])
        switch entry.kind {
        case .user(let text, _):
            cost = add(cost, text.utf8.count)
        case .text(let text), .reasoning(let text):
            cost = add(cost, text.utf8.count)
        case .tool(let tool):
            cost = add(cost, recordCost([tool.toolID, tool.name, tool.summary]))
        case .subagent(let row):
            cost = add(cost, recordCost([
                row.toolID,
                row.sessionID?.rawValue,
                row.agent,
                row.description,
                row.model
            ]))
        case .completion(let completion):
            cost = add(cost, recordCost([
                completion.agent,
                completion.description,
                completion.childSessionID?.rawValue
            ]))
            if case .other(let raw) = completion.state {
                cost = add(cost, raw.utf8.count)
            }
        case .notice(let notice):
            cost = add(cost, notice.text.utf8.count)
            if let paths = notice.instructionPaths {
                for path in paths {
                    cost = add(cost, recordCost([path]))
                }
            }
        case .unknown:
            break
        }
        return cost
    }

    private static func cost(key: String, metadata: OpenCodeV2TurnMetadata) -> Int {
        recordCost([key, metadata.agent, metadata.providerID, metadata.modelID, metadata.variant])
    }

    private static func cost(_ bottom: OpenCodeBottomState) -> Int {
        var cost = 0
        for string in [bottom.agent, bottom.model, bottom.provider, bottom.location] {
            cost = add(cost, string.utf8.count)
        }
        cost = add(cost, bottom.variant?.utf8.count ?? 0)
        for item in bottom.subagents {
            cost = add(cost, recordCost([item.id.rawValue, item.title]))
        }
        for item in bottom.queued {
            cost = add(cost, recordCost([item.id, item.text]))
        }
        if let permission = bottom.permission {
            cost = add(cost, recordCost([
                permission.id,
                permission.sessionID.rawValue,
                permission.title,
                permission.body,
                permission.toolID
            ]))
        }
        if let form = bottom.form {
            cost = add(cost, Self.cost(form))
        }
        return cost
    }

    private static func cost(_ form: OpenCodePendingForm) -> Int {
        var cost = recordCost([form.id, form.title])
        switch form.owner {
        case .session(let sessionID):
            cost = add(cost, sessionID.rawValue.utf8.count)
        case .unknown(let raw):
            cost = add(cost, raw.utf8.count)
        case .global:
            break
        }
        switch form.presentation {
        case .unsupported(let reason):
            cost = add(cost, reason.utf8.count)
        case .supported(let fields):
            for field in fields {
                cost = add(cost, recordCost([
                    field.key, field.title, field.description
                ]))
                if let options = field.options {
                    for option in options {
                        cost = add(cost, recordCost([
                            option.value, option.label, option.description
                        ]))
                    }
                }
                if let value = field.defaultValue {
                    cost = add(cost, Self.cost(value))
                }
            }
        }
        return cost
    }

    private static func cost(_ value: OpenCodeFormValue) -> Int {
        switch value {
        case .text(let text):
            return text.utf8.count
        case .bool:
            return 0
        case .choices(let choices):
            return choices.reduce(0) { add($0, recordCost([$1])) }
        }
    }
}
