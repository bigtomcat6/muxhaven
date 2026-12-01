#if os(macOS)
import Foundation
import MuxHavenCore
import Observation

enum AutomationsHostState: Equatable {
    case loading
    case available
    case unsupported
    case failed(String)
}

@MainActor
protocol AutomationsProviding: AnyObject {
    func perform(_ request: OpenCodeAutomationRequest) async -> OpenCodeAutomationResponse
}

struct AutomationReplacementCleanupNotice: Identifiable, Equatable, Sendable {
    let service: OpenCodeAutomationService
    let original: OpenCodeAutomationReference
    let replacement: OpenCodeAutomationReference
    let message: String
    let canRetryDelete: Bool

    var id: String { "\(original.id)|\(replacement.id)" }
}

struct AutomationsNotice: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case info
        case warning
        case error
    }

    let id = UUID()
    let kind: Kind
    let message: String
    let cleanup: AutomationReplacementCleanupNotice?
}

struct AutomationFolderKey: Hashable, Sendable {
    let service: OpenCodeAutomationService
    let directory: String
}

/// Scoped evidence for one service generation and one folder. It never replaces
/// the shared section's availability: an unfiltered catalogue omits disabled
/// folders, so this is the only place a selected folder may report disablement.
enum AutomationFolderGate: Equatable, Sendable {
    case checking
    case enabled
    case disabled
    case unknown(OpenCodeAutomationFailure?)

    var isEnabled: Bool { self == .enabled }
}

/// One window's list, polling and mutation lifetime. Polling stops when the window is not
/// visible; mutation tasks are independent and finish even if the window closes.
@MainActor @Observable
final class AutomationsModel {
    static let pollInterval: Duration = .seconds(30)

    private let provider: any AutomationsProviding
    private let sleep: @Sendable (Duration) async throws -> Void
    private let now: @Sendable () -> Date

    private(set) var services: [OpenCodeAutomationServiceSection] = []
    private(set) var hostState: AutomationsHostState = .loading
    private(set) var isLoading = false
    private(set) var lastUpdated: Date?
    private(set) var problem: String?
    private(set) var isVisible = false
    private(set) var mutatingReferences: Set<OpenCodeAutomationReference> = []
    private(set) var cleanupRetrying = false
    private(set) var needsRefreshWhenVisible = false
    private(set) var folderGates: [AutomationFolderKey: AutomationFolderGate] = [:]
    private(set) var folderCommands: [AutomationFolderKey: Bool] = [:]
    var notice: AutomationsNotice?
    var editor: AutomationEditorModel?
    var deleteTarget: OpenCodeAutomationReference?
    var selectedReference: OpenCodeAutomationReference? {
        didSet {
            if selectedReference != oldValue { requestSelectedFolderGate() }
        }
    }
    var collapsedGroups: Set<OpenCodeAutomationStatusGroup> = [.done]

    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var refreshToken = UUID()
    @ObservationIgnored private var refreshPending = false
    @ObservationIgnored private var folderGateTasks: [AutomationFolderKey: Task<Void, Never>] = [:]
    @ObservationIgnored private var folderGateTokens: [AutomationFolderKey: UUID] = [:]

    init(provider: any AutomationsProviding,
         sleep: @escaping @Sendable (Duration) async throws -> Void = { interval in
             try await Task.sleep(for: interval)
         },
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.provider = provider
        self.sleep = sleep
        self.now = now
    }

    func section(_ service: OpenCodeAutomationService) -> OpenCodeAutomationServiceSection? {
        services.first { $0.service.serviceGeneration == service.serviceGeneration
            && $0.service.hostID == service.hostID
            && $0.service.hostGeneration == service.hostGeneration }
    }

    func row(for reference: OpenCodeAutomationReference) -> OpenCodeAutomationRow? {
        section(reference.service)?.rows.first { $0.automationID == reference.automationID }
    }

    var selectedRow: OpenCodeAutomationRow? {
        guard let selectedReference else { return nil }
        return row(for: selectedReference)
    }

    var selectedSection: OpenCodeAutomationServiceSection? {
        guard let selectedReference else { return nil }
        return section(selectedReference.service)
    }

    var isEmpty: Bool {
        services.allSatisfy { $0.rows.isEmpty && $0.availability == .enabled }
    }

    func reference(for row: OpenCodeAutomationRow,
                   in section: OpenCodeAutomationServiceSection) -> OpenCodeAutomationReference {
        OpenCodeAutomationReference(service: section.service, automationID: row.automationID)
    }

    func isMutating(_ row: OpenCodeAutomationRow,
                    in section: OpenCodeAutomationServiceSection) -> Bool {
        mutatingReferences.contains(reference(for: row, in: section))
    }

    func folderGate(for service: OpenCodeAutomationService,
                    directory: String) -> AutomationFolderGate? {
        folderGates[AutomationFolderKey(service: service, directory: directory)]
    }

    func folderGate(for row: OpenCodeAutomationRow,
                    in section: OpenCodeAutomationServiceSection) -> AutomationFolderGate? {
        folderGate(for: section.service, directory: row.directory)
    }

    func draftCommandAvailable(at destination: AutomationDraftDestination) -> Bool? {
        folderCommands[.init(service: destination.service, directory: destination.directory)]
    }

    func canOpenDraft(at destination: AutomationDraftDestination) -> Bool {
        section(destination.service) != nil
            && folderGate(for: destination.service, directory: destination.directory)?.isEnabled == true
            && draftCommandAvailable(at: destination) == true
    }

    /// The unfiltered poll cannot prove a folder is enabled. This one scoped read
    /// checks only the selected creator/row folder on its exact service generation;
    /// its result is kept beside the shared section instead of disabling it.
    func requestFolderGate(service: OpenCodeAutomationService, directory: String) {
        guard section(service) != nil else {
            folderGates[AutomationFolderKey(service: service, directory: directory)] =
                .unknown(.staleService)
            return
        }
        guard directory.hasPrefix("/"), !directory.utf8.contains(0) else {
            folderGates[AutomationFolderKey(service: service, directory: directory)] =
                .unknown(.unsupportedAuthoring(.invalidDirectory))
            return
        }
        let key = AutomationFolderKey(service: service, directory: directory)
        if folderGates[key] == .checking, folderGateTasks[key] != nil { return }
        let token = UUID()
        folderGateTokens[key] = token
        folderGates[key] = .checking
        folderCommands[key] = nil
        folderGateTasks[key] = Task { [weak self] in
            guard let self else { return }
            let response = await self.provider.perform(.catalogue(.directory(directory)))
            guard !Task.isCancelled, self.folderGateTokens[key] == token else { return }
            self.folderGateTokens[key] = nil
            self.folderGateTasks[key] = nil
            let evidence = Self.folderEvidence(response, service: service, directory: directory)
            self.folderGates[key] = evidence.gate
            self.folderCommands[key] = evidence.command
        }
    }

    private func requestSelectedFolderGate() {
        guard let selectedReference,
              let section = section(selectedReference.service),
              let row = row(for: selectedReference) else { return }
        requestFolderGate(service: section.service, directory: row.directory)
    }

    static func folderEvidence(_ response: OpenCodeAutomationResponse,
                               service: OpenCodeAutomationService,
                               directory: String) -> (gate: AutomationFolderGate, command: Bool?) {
        guard case .catalogue(let catalogue) = response else {
            if case .failure(let failure) = response { return (.unknown(failure), nil) }
            return (.unknown(.invalidResponse), nil)
        }
        guard catalogue.scope == .directory(directory) else { return (.unknown(.invalidResponse), nil) }
        guard let section = catalogue.services.first(where: {
            $0.service.hostID == service.hostID
                && $0.service.hostGeneration == service.hostGeneration
                && $0.service.serviceGeneration == service.serviceGeneration
        }) else {
            return (.unknown(.staleService), nil)
        }
        if let failure = section.failure {
            return (.unknown(failure), nil)
        }
        switch section.availability {
        case .enabled:
            return (.enabled, section.automationCommandAvailable)
        case .disabled:
            return (.disabled, section.automationCommandAvailable)
        case .unsupported(let version):
            return (.unknown(.unsupportedService(version)), nil)
        case .unknown:
            return (.unknown(nil), nil)
        }
    }

    func toggleGroup(_ group: OpenCodeAutomationStatusGroup) {
        if collapsedGroups.contains(group) { collapsedGroups.remove(group) }
        else { collapsedGroups.insert(group) }
    }

    func editability(for row: OpenCodeAutomationRow,
                     in section: OpenCodeAutomationServiceSection) -> AutomationEditability {
        AutomationRowPresentation.editability(for: row, section: section, now: now())
    }

    // MARK: Visibility and polling

    func setVisible(_ visible: Bool) {
        guard visible != isVisible else { return }
        isVisible = visible
        if visible {
            startPolling()
            requestRefresh()
        } else {
            stopPolling()
            invalidateRefresh()
        }
    }

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self, sleep] in
            while !Task.isCancelled {
                do { try await sleep(AutomationsModel.pollInterval) }
                catch { return }
                guard let self, !Task.isCancelled, self.isVisible else { return }
                self.requestRefresh()
            }
        }
    }

    private func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    // MARK: Refreshing

    /// A visible window coalesces requests: a refresh arriving during one load runs once
    /// afterwards. The token rejects replies for a hidden or superseded window state.
    func requestRefresh() {
        guard isVisible else { return }
        guard refreshTask == nil else {
            refreshPending = true
            return
        }
        let token = UUID()
        refreshToken = token
        isLoading = true
        refreshTask = Task { [weak self] in
            guard let self else { return }
            let response = await self.provider.perform(.catalogue(.all))
            guard !Task.isCancelled, self.refreshToken == token else { return }
            self.apply(response)
            self.isLoading = false
            self.refreshTask = nil
            if self.refreshPending, self.isVisible {
                self.refreshPending = false
                self.requestRefresh()
            }
        }
    }

    private func invalidateRefresh() {
        refreshToken = UUID()
        refreshTask?.cancel()
        refreshTask = nil
        refreshPending = false
        isLoading = false
    }

    private func apply(_ response: OpenCodeAutomationResponse) {
        switch response {
        case .catalogue(let catalogue):
            if catalogue.hosts.isEmpty || catalogue.hosts.contains(where: \.supported) {
                hostState = .available
                services = catalogue.services
                problem = nil
                lastUpdated = catalogue.observedAt
                needsRefreshWhenVisible = false
                reconcileSelection()
            } else {
                hostState = .unsupported
                services = []
                selectedReference = nil
                problem = nil
                lastUpdated = catalogue.observedAt
            }
        case .failure(let failure):
            if failure == .unsupportedHost {
                hostState = .unsupported
                services = []
                selectedReference = nil
                problem = nil
            } else {
                let message = AutomationFailureText.message(failure)
                problem = message
                if services.isEmpty { hostState = .failed(message) }
            }
        case .item, .mutation, .replacement:
            problem = Strings.automationInvalidResponse
        }
    }

    private func reconcileSelection() {
        guard let selectedReference else { return }
        guard let section = section(selectedReference.service),
              let row = row(for: selectedReference) else {
            self.selectedReference = nil
            return
        }
        let key = AutomationFolderKey(service: section.service, directory: row.directory)
        if folderGates[key] == nil { requestFolderGate(service: section.service, directory: row.directory) }
    }

    private func finishMutation(refresh: Bool) {
        if refresh {
            if isVisible { requestRefresh() }
            else { needsRefreshWhenVisible = true }
        }
    }

    // MARK: Row mutations

    func pause(_ row: OpenCodeAutomationRow, in section: OpenCodeAutomationServiceSection) {
        Task { [weak self] in await self?.pauseNow(row, in: section) }
    }

    func resume(_ row: OpenCodeAutomationRow, in section: OpenCodeAutomationServiceSection) {
        Task { [weak self] in await self?.resumeNow(row, in: section) }
    }

    func delete(_ reference: OpenCodeAutomationReference) {
        Task { [weak self] in await self?.deleteNow(reference) }
    }

    func pauseNow(_ row: OpenCodeAutomationRow, in section: OpenCodeAutomationServiceSection) async {
        let reference = reference(for: row, in: section)
        guard beginMutation(reference) else { return }
        let response = await provider.perform(.pause(reference))
        finishMutation(reference)
        handleMutation(response)
        finishMutation(refresh: true)
    }

    func resumeNow(_ row: OpenCodeAutomationRow, in section: OpenCodeAutomationServiceSection) async {
        let reference = reference(for: row, in: section)
        guard beginMutation(reference) else { return }
        let response = await provider.perform(.resume(reference))
        finishMutation(reference)
        handleMutation(response)
        finishMutation(refresh: true)
    }

    func deleteNow(_ reference: OpenCodeAutomationReference) async {
        guard beginMutation(reference) else { return }
        let response = await provider.perform(.delete(reference))
        finishMutation(reference)
        if deleteTarget == reference { deleteTarget = nil }
        handleMutation(response)
        finishMutation(refresh: true)
    }

    private func beginMutation(_ reference: OpenCodeAutomationReference) -> Bool {
        guard !mutatingReferences.contains(reference) else { return false }
        mutatingReferences.insert(reference)
        // A list read that began before the mutation cannot publish stale row state.
        invalidateRefresh()
        return true
    }

    private func finishMutation(_ reference: OpenCodeAutomationReference) {
        mutatingReferences.remove(reference)
    }

    private func handleMutation(_ response: OpenCodeAutomationResponse) {
        switch response {
        case .mutation(let result):
            switch result.outcome {
            case .succeeded:
                break
            case .refused(let failure):
                notice = AutomationsNotice(kind: .error,
                    message: AutomationFailureText.message(failure), cleanup: nil)
            case .uncertain:
                notice = AutomationsNotice(kind: .warning,
                    message: Strings.automationMutationUnconfirmed, cleanup: nil)
            }
        case .failure(let failure):
            notice = AutomationsNotice(kind: .error,
                message: AutomationFailureText.message(failure), cleanup: nil)
        default:
            notice = AutomationsNotice(kind: .warning,
                message: Strings.automationInvalidResponse, cleanup: nil)
        }
    }

    // MARK: Editor

    func beginCreate(service: OpenCodeAutomationService) {
        guard let section = section(service), section.availability == .enabled,
              section.failure == nil else { return }
        let creators = AutomationRowPresentation.creatorCandidates(in: section)
        guard !creators.isEmpty else {
            notice = AutomationsNotice(kind: .info, message: Strings.automationsNoCreator, cleanup: nil)
            return
        }
        if let creator = creators.first {
            requestFolderGate(service: section.service, directory: creator.jump.directory)
        }
        editor = AutomationEditorModel(context: AutomationEditorContext(
            mode: .create, service: service, original: nil, originalRow: nil,
            creators: creators, seed: nil,
            commandAvailable: section.automationCommandAvailable
        ))
    }

    /// Replacement is offered only for a known active row with a form-compatible seed.
    /// Paused, Done, unknown, shell and MCP-event rows stay read-only here.
    func beginReplace(_ row: OpenCodeAutomationRow, in section: OpenCodeAutomationServiceSection) {
        guard case .enabled(let seed) = editability(for: row, in: section) else { return }
        requestFolderGate(service: section.service, directory: row.directory)
        let reference = reference(for: row, in: section)
        editor = AutomationEditorModel(context: AutomationEditorContext(
            mode: .replace, service: section.service, original: reference, originalRow: row,
            creators: [], seed: seed,
            commandAvailable: section.automationCommandAvailable
        ))
    }

    func submitEditor(replacementConfirmed: Bool = false) {
        guard let editor, !editor.isSubmitting, !editor.submissionsSuspended else { return }
        if editor.isReplacement, !replacementConfirmed, !editor.confirmingReplacement { return }
        let destination = AutomationDraftDestination.editor(editor)
        let gate = folderGate(for: destination.service, directory: destination.directory)
        guard gate?.isEnabled == true else {
            editor.problem = gate?.authoringMessage ?? Strings.automationsLoading
            return
        }
        let draft: AutomationEditorDraft
        switch editor.validation {
        case .invalid(let reason):
            editor.problem = Strings.automationEditorInvalid(reason)
            return
        case .valid(let value):
            draft = value
        }
        editor.problem = nil
        editor.isSubmitting = true
        invalidateRefresh()
        let automationDraft = OpenCodeAutomationDraft(
            name: draft.name, trigger: draft.trigger, action: draft.action,
            expiresAt: draft.expiresAt
        )
        if editor.isReplacement {
            guard let original = editor.context.original else {
                editor.isSubmitting = false
                return
            }
            let request = OpenCodeAutomationReplacementRequest(original: original, draft: automationDraft)
            Task { [weak self, weak editor] in
                guard let self else { return }
                let response = await self.provider.perform(.replace(request))
                editor?.isSubmitting = false
                self.finishReplacement(response, editor: editor, original: original)
            }
        } else {
            let service = editor.context.service
            let request = OpenCodeAutomationCreateRequest(
                service: service, draft: automationDraft,
                creator: draft.creator?.id, directory: draft.directory
            )
            Task { [weak self, weak editor] in
                guard let self else { return }
                let response = await self.provider.perform(.create(request))
                editor?.isSubmitting = false
                self.finishCreate(response, editor: editor)
            }
        }
    }

    /// A success message must not hide an unresolved replacement cleanup; that
    /// notice keeps both exact IDs and its explicit action until reconciled.
    private func showSuccess(_ message: String?) {
        guard notice?.cleanup == nil else { return }
        notice = message.map { AutomationsNotice(kind: .info, message: $0, cleanup: nil) }
    }

    private func finishCreate(_ response: OpenCodeAutomationResponse, editor: AutomationEditorModel?) {
        switch response {
        case .mutation(let result):
            switch result.outcome {
            case .succeeded:
                self.editor = nil
                showSuccess(result.automationID.map(Strings.automationCreated))
            case .refused(let failure):
                editor?.problem = AutomationFailureText.message(failure)
            case .uncertain:
                editor?.submissionsSuspended = true
                self.editor = nil
                notice = AutomationsNotice(kind: .warning,
                    message: Strings.automationsAmbiguousCreate, cleanup: nil)
            }
        case .failure(let failure):
            editor?.problem = AutomationFailureText.message(failure)
        case .replacement:
            editor?.problem = Strings.automationInvalidResponse
        case .item, .catalogue:
            editor?.problem = Strings.automationInvalidResponse
        }
        finishMutation(refresh: true)
    }

    private func finishReplacement(_ response: OpenCodeAutomationResponse,
                                   editor: AutomationEditorModel?,
                                   original: OpenCodeAutomationReference) {
        switch response {
        case .replacement(let result):
            guard result.original == original,
                  result.replacement.map({ $0.service == original.service && $0.automationID != original.automationID }) != false else {
                editor?.problem = Strings.automationInvalidResponse
                finishMutation(refresh: true)
                return
            }
            finishReplacementResult(result, editor: editor, service: original.service)
        case .failure(let failure):
            editor?.problem = AutomationFailureText.message(failure)
            finishMutation(refresh: true)
        case .mutation(let result):
            if case .refused(let failure) = result.outcome {
                editor?.problem = AutomationFailureText.message(failure)
            } else {
                editor?.problem = Strings.automationInvalidResponse
            }
            finishMutation(refresh: true)
        case .item, .catalogue:
            editor?.problem = Strings.automationInvalidResponse
            finishMutation(refresh: true)
        }
    }

    private func finishReplacementResult(_ result: OpenCodeAutomationReplacementResult,
                                         editor: AutomationEditorModel?,
                                         service: OpenCodeAutomationService) {
        switch result.outcome {
        case .replaced:
            self.editor = nil
            if let replacement = result.replacement {
                showSuccess(Strings.automationsReplaced(newID: replacement.automationID))
            } else {
                showSuccess(Strings.automationsOriginalDeleted)
            }
        case .refused(let failure):
            editor?.problem = AutomationFailureText.message(failure)
        case .replacementCreated(let originalDeletion):
            self.editor = nil
            guard let replacement = result.replacement else {
                notice = AutomationsNotice(kind: .warning,
                    message: Strings.automationInvalidResponse, cleanup: nil)
                finishMutation(refresh: true)
                return
            }
            switch originalDeletion {
            case .succeeded:
                showSuccess(Strings.automationsReplaced(newID: replacement.automationID))
            case .refused(let failure):
                notice = cleanupNotice(
                    result, service: service, replacement: replacement,
                    message: AutomationFailureText.message(failure),
                    kind: .error, canRetryDelete: Self.verifiedBothRows(result)
                )
            case .uncertain:
                notice = cleanupNotice(
                    result, service: service, replacement: replacement,
                    message: Strings.automationMutationUnconfirmed,
                    kind: .warning, canRetryDelete: Self.verifiedBothRows(result)
                )
            }
        case .uncertain(let uncertainty):
            self.editor = nil
            if let replacement = result.replacement {
                notice = cleanupNotice(
                    result, service: service, replacement: replacement,
                    message: Strings.automationUncertainty(uncertainty),
                    kind: .warning, canRetryDelete: Self.verifiedBothRows(result)
                )
            } else {
                notice = AutomationsNotice(kind: .warning,
                    message: Strings.automationsAmbiguousReplacement, cleanup: nil)
            }
        }
        finishMutation(refresh: true)
    }

    /// Only a Host read that verified both exact rows may authorize another
    /// explicit original-only DELETE. Unknown or one-sided evidence never does.
    private static func verifiedBothRows(_ result: OpenCodeAutomationReplacementResult) -> Bool {
        switch result.outcome {
        case .uncertain(.serviceChanged), .replacementCreated(originalDeletion: .uncertain(.serviceChanged)),
             .replacementCreated(originalDeletion: .refused(.staleService)):
            return false
        default: break
        }
        guard let replacement = result.replacement, replacement.service == result.original.service,
              replacement.automationID != result.original.automationID,
              case .present(let originalRow) = result.originalState,
              case .present(let replacementRow)? = result.replacementState,
              originalRow.automationID == result.original.automationID,
              replacementRow.automationID == replacement.automationID else { return false }
        return true
    }

    private func cleanupNotice(_ result: OpenCodeAutomationReplacementResult,
                               service: OpenCodeAutomationService,
                               replacement: OpenCodeAutomationReference,
                               message: String, kind: AutomationsNotice.Kind,
                               canRetryDelete: Bool) -> AutomationsNotice {
        let cleanup = AutomationReplacementCleanupNotice(
            service: service, original: result.original, replacement: replacement,
            message: message, canRetryDelete: canRetryDelete
        )
        let text = switch kind {
        case .error:
            Strings.automationsReplacementCleanupFailed(
                newID: replacement.automationID, originalID: result.original.automationID,
                message: message)
        case .warning:
            Strings.automationsReplacementCleanupUnconfirmed(
                newID: replacement.automationID, originalID: result.original.automationID,
                message: message)
        case .info:
            message
        }
        return AutomationsNotice(kind: kind, message: text, cleanup: cleanup)
    }

    func retryCleanup() {
        guard !cleanupRetrying, let cleanup = notice?.cleanup, canRetryCleanup(cleanup) else { return }
        cleanupRetrying = true
        Task { [weak self] in
            guard let self else { return }
            let request = OpenCodeAutomationReconcileRequest(
                original: cleanup.original, replacement: cleanup.replacement
            )
            let response = await self.provider.perform(.reconcile(request))
            self.cleanupRetrying = false
            switch response {
            case .replacement(let result):
                self.applyCleanupRetryResult(result, cleanup: cleanup)
            case .failure(let failure):
                self.notice = AutomationsNotice(kind: .error,
                    message: Strings.automationsCleanupRetryFailed(AutomationFailureText.message(failure)),
                    cleanup: failure == .staleService ? nil : self.unverifiedCleanup(cleanup))
            default:
                self.notice = AutomationsNotice(kind: .warning,
                    message: Strings.automationsCleanupRetryUnconfirmed(Strings.automationInvalidResponse),
                    cleanup: self.unverifiedCleanup(cleanup))
            }
            self.finishMutation(refresh: true)
        }
    }

    func canRetryCleanup(_ cleanup: AutomationReplacementCleanupNotice) -> Bool {
        guard cleanup.canRetryDelete, problem == nil, let current = section(cleanup.service) else { return false }
        return current.failure == nil && current.availability == .enabled
    }

    private func unverifiedCleanup(_ cleanup: AutomationReplacementCleanupNotice) -> AutomationReplacementCleanupNotice {
        .init(service: cleanup.service, original: cleanup.original, replacement: cleanup.replacement,
              message: cleanup.message, canRetryDelete: false)
    }

    /// The Host's reconcile reply is a replacement result. Treat only `.replaced`
    /// and a confirmed original deletion as success; a refusal or unknown read
    /// keeps both IDs visible without inventing another write.
    private func applyCleanupRetryResult(_ result: OpenCodeAutomationReplacementResult,
                                         cleanup: AutomationReplacementCleanupNotice) {
        guard result.original == cleanup.original,
              result.replacement == nil || result.replacement == cleanup.replacement else {
            notice = AutomationsNotice(kind: .warning, message: Strings.automationInvalidResponse,
                                       cleanup: unverifiedCleanup(cleanup))
            return
        }
        switch result.outcome {
        case .replaced:
            notice = AutomationsNotice(kind: .info,
                message: Strings.automationsOriginalDeleted, cleanup: nil)
        case .replacementCreated(let originalDeletion):
            switch originalDeletion {
            case .succeeded:
                notice = AutomationsNotice(kind: .info,
                    message: Strings.automationsOriginalDeleted, cleanup: nil)
            case .refused(let failure):
                notice = retryCleanupNotice(
                    result, cleanup: cleanup,
                    message: AutomationFailureText.message(failure), kind: .error)
            case .uncertain:
                notice = retryCleanupNotice(
                    result, cleanup: cleanup,
                    message: Strings.automationMutationUnconfirmed, kind: .warning)
            }
        case .refused(let failure):
            // The Host refused before writing, or the replacement is no longer
            // present. Neither authorizes another DELETE of the original.
            notice = AutomationsNotice(kind: .error,
                message: Strings.automationsCleanupRetryFailed(AutomationFailureText.message(failure)),
                cleanup: nil)
        case .uncertain(let uncertainty):
            guard result.replacement != nil else {
                notice = AutomationsNotice(kind: .warning,
                    message: Strings.automationsCleanupRetryUnconfirmed(
                        Strings.automationUncertainty(uncertainty)),
                    cleanup: nil)
                return
            }
            notice = retryCleanupNotice(
                result, cleanup: cleanup,
                message: Strings.automationUncertainty(uncertainty), kind: .warning)
        }
    }

    private func retryCleanupNotice(_ result: OpenCodeAutomationReplacementResult,
                                    cleanup: AutomationReplacementCleanupNotice,
                                    message: String, kind: AutomationsNotice.Kind) -> AutomationsNotice {
        guard let replacement = result.replacement else {
            return AutomationsNotice(kind: kind, message: message, cleanup: nil)
        }
        return cleanupNotice(
            result, service: cleanup.service, replacement: replacement,
            message: message, kind: kind,
            canRetryDelete: Self.verifiedBothRows(result)
        )
    }

    func dismissNotice() {
        notice = nil
    }
}

#endif
