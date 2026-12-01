import Foundation
import MuxHavenCore

struct OpenCodeAutomationScopeValidation: Sendable {
    let directory: String?
    let failure: OpenCodeAutomationFailure?

    init(directory: String?, failure: OpenCodeAutomationFailure? = nil) {
        self.directory = directory
        self.failure = failure
    }
}

/// Host-side automation operations for one exact service generation. Every
/// destructive path rechecks the generation, and replacement never uses a
/// provider update/run route, a pre-pause, an automatic retry or a rollback.
struct OpenCodeAutomationWorkflow: Sendable {
    let service: OpenCodeAutomationService
    let transport: any OpenCodeAutomationTransport
    let isCurrent: @Sendable () async -> Bool
    let now: @Sendable () -> Date
    /// Resolves the selected creator's exact managed root and folder. The
    /// provider lets a session override a body directory, so this must be checked
    /// before POST rather than inferred from the submitted folder.
    let validateScope: @Sendable (HarnessSessionID?, String?, Bool) async -> OpenCodeAutomationScopeValidation

    init(service: OpenCodeAutomationService,
         transport: any OpenCodeAutomationTransport,
         isCurrent: @escaping @Sendable () async -> Bool,
         now: @escaping @Sendable () -> Date = { Date() },
         validateScope: @escaping @Sendable (HarnessSessionID?, String?, Bool) async -> OpenCodeAutomationScopeValidation = {
             _, directory, _ in OpenCodeAutomationScopeValidation(directory: directory)
         }) {
        self.service = service
        self.transport = transport
        self.isCurrent = isCurrent
        self.now = now
        self.validateScope = validateScope
    }

    func catalogue(scope: OpenCodeAutomationScope) async -> OpenCodeAutomationServiceSection {
        guard service.supportsAutomations else {
            return .init(service: service, availability: .unsupported(version: service.version),
                         rows: [], failure: nil)
        }
        guard await isCurrent() else {
            return .init(service: service, availability: .unknown, rows: [],
                         failure: .staleService)
        }
        let gate: OpenCodeAutomationScopedGate?
        var gateFailure: OpenCodeAutomationFailure?
        if let directory = scope.directory {
            do {
                let value = try await transport.scopedGate(directory: directory)
                gate = value
                guard await isCurrent() else {
                    return .init(service: service, availability: .unknown, rows: [],
                                 failure: .staleService)
                }
                if !value.automationsEnabled {
                    return .init(service: service, availability: .disabled,
                                 automationCommandAvailable: value.commandAvailable,
                                 rows: [], failure: nil)
                }
            } catch let error as OpenCodeAutomationTransportError {
                gate = nil
                gateFailure = error.failure ?? .unavailable
            } catch {
                gate = nil
                gateFailure = .unavailable
            }
        } else {
            gate = nil
        }
        do {
            let rows = try await transport.list(directory: scope.directory)
            guard await isCurrent() else {
                return .init(service: service, availability: .unknown, rows: [],
                             failure: .staleService)
            }
            return .init(
                service: service,
                availability: gateFailure == nil ? .enabled : .unknown,
                automationCommandAvailable: gate?.commandAvailable,
                rows: rows,
                failure: gateFailure)
        } catch let error as OpenCodeAutomationTransportError {
            let failure = error.failure ?? .unavailable
            return .init(
                service: service,
                availability: failure == .disabled ? .disabled : .unknown,
                automationCommandAvailable: gate?.commandAvailable,
                rows: [],
                failure: failure == .disabled ? gateFailure : (gateFailure ?? failure))
        } catch {
            return .init(service: service, availability: .unknown,
                         automationCommandAvailable: gate?.commandAvailable,
                         rows: [], failure: gateFailure ?? .unavailable)
        }
    }

    func item(_ reference: OpenCodeAutomationReference) async -> OpenCodeAutomationResponse {
        guard reference.service == service else { return .failure(.staleService) }
        guard await isCurrent() else { return .failure(.staleService) }
        do {
            let row = try await transport.get(reference.automationID)
            guard row.automationID == reference.automationID else { return .failure(.invalidResponse) }
            guard await isCurrent() else { return .failure(.staleService) }
            return .item(row)
        } catch let error as OpenCodeAutomationTransportError {
            return .failure(error.failure ?? .unavailable)
        } catch {
            return .failure(.unavailable)
        }
    }

    func create(_ request: OpenCodeAutomationCreateRequest) async -> OpenCodeAutomationResponse {
        guard request.service == service else {
            return .mutation(.init(service: service, automationID: nil, row: nil,
                                   outcome: .refused(.staleService)))
        }
        if let refusal = Self.authoringRefusal(for: request.draft, creator: request.creator) {
            return .mutation(.init(service: service, automationID: nil, row: nil,
                                   outcome: .refused(refusal)))
        }
        let scope = await validateScope(request.creator, request.directory, false)
        if let failure = scope.failure {
            return .mutation(.init(service: service, automationID: nil, row: nil,
                                   outcome: .refused(failure)))
        }
        guard await isCurrent() else {
            return .mutation(.init(service: service, automationID: nil, row: nil,
                                   outcome: .refused(.staleService)))
        }
        do {
            let row = try await transport.create(.init(
                creator: request.creator, directory: scope.directory, draft: request.draft))
            guard Self.validAutomationID(row.automationID) else {
                return .mutation(.init(service: service, automationID: nil, row: nil,
                                       outcome: .uncertain(.invalidResponse)))
            }
            guard await isCurrent() else {
                return .mutation(.init(service: service, automationID: row.automationID, row: row,
                                       outcome: .uncertain(.serviceChanged)))
            }
            return .mutation(.init(service: service, automationID: row.automationID, row: row,
                                   outcome: .succeeded))
        } catch let error as OpenCodeAutomationTransportError {
            return .mutation(.init(service: service, automationID: nil, row: nil,
                                   outcome: Self.outcome(error)))
        } catch {
            return .mutation(.init(service: service, automationID: nil, row: nil,
                                   outcome: .refused(.unavailable)))
        }
    }

    func pause(_ reference: OpenCodeAutomationReference) async -> OpenCodeAutomationResponse {
        await mutate(reference, action: .pause)
    }

    func resume(_ reference: OpenCodeAutomationReference) async -> OpenCodeAutomationResponse {
        await mutate(reference, action: .resume)
    }

    func delete(_ reference: OpenCodeAutomationReference) async -> OpenCodeAutomationResponse {
        await mutate(reference, action: .delete)
    }

    private enum MutationAction { case pause, resume, delete }

    private func mutate(_ reference: OpenCodeAutomationReference,
                        action: MutationAction) async -> OpenCodeAutomationResponse {
        guard reference.service == service else {
            return .mutation(.init(service: service, automationID: reference.automationID,
                                   row: nil, outcome: .refused(.staleService)))
        }
        guard await isCurrent() else {
            return .mutation(.init(service: service, automationID: reference.automationID,
                                   row: nil, outcome: .refused(.staleService)))
        }
        do {
            switch action {
            case .delete:
                try await transport.delete(reference.automationID)
            case .pause:
                let row = try await transport.pause(reference.automationID)
                guard row.automationID == reference.automationID else {
                    return .mutation(.init(service: service, automationID: reference.automationID,
                                           row: nil, outcome: .uncertain(.invalidResponse)))
                }
                guard await isCurrent() else {
                    return .mutation(.init(service: service, automationID: reference.automationID,
                                           row: row, outcome: .uncertain(.serviceChanged)))
                }
                return .mutation(.init(service: service, automationID: reference.automationID,
                                       row: row, outcome: .succeeded))
            case .resume:
                let row = try await transport.resume(reference.automationID)
                guard row.automationID == reference.automationID else {
                    return .mutation(.init(service: service, automationID: reference.automationID,
                                           row: nil, outcome: .uncertain(.invalidResponse)))
                }
                guard await isCurrent() else {
                    return .mutation(.init(service: service, automationID: reference.automationID,
                                           row: row, outcome: .uncertain(.serviceChanged)))
                }
                return .mutation(.init(service: service, automationID: reference.automationID,
                                       row: row, outcome: .succeeded))
            }
            guard await isCurrent() else {
                return .mutation(.init(service: service, automationID: reference.automationID,
                                       row: nil, outcome: .uncertain(.serviceChanged)))
            }
            return .mutation(.init(service: service, automationID: reference.automationID,
                                   row: nil, outcome: .succeeded))
        } catch let error as OpenCodeAutomationTransportError {
            return .mutation(.init(service: service, automationID: reference.automationID,
                                   row: nil, outcome: Self.outcome(error)))
        } catch {
            return .mutation(.init(service: service, automationID: reference.automationID,
                                   row: nil, outcome: .refused(.unavailable)))
        }
    }

    func replace(_ request: OpenCodeAutomationReplacementRequest) async -> OpenCodeAutomationResponse {
        let original = request.original
        guard original.service == service else { return .replacement(.refused(original, .staleService)) }
        guard await isCurrent() else { return .replacement(.refused(original, .staleService)) }

        let observed: OpenCodeAutomationRow
        do {
            observed = try await transport.get(original.automationID)
        } catch let error as OpenCodeAutomationTransportError {
            let failure = error.failure ?? .unavailable
            return .replacement(.refused(original, failure,
                                         originalState: failure == .notFound ? .absent : .unknown(failure)))
        } catch {
            return .replacement(.refused(original, .unavailable, originalState: .unknown(.unavailable)))
        }
        guard observed.automationID == original.automationID else {
            return .replacement(.refused(original, .invalidResponse,
                                         originalState: .unknown(.invalidResponse)))
        }
        let eligibility = observed.replacementEligibility(now: now())
        guard eligibility == .eligible else {
            if case .ineligible(let reason) = eligibility {
                return .replacement(.refused(original, .ineligibleReplacement(reason),
                                             originalState: .present(observed)))
            }
            return .replacement(.refused(original, .ineligibleReplacement(.inactive),
                                         originalState: .present(observed)))
        }
        guard await isCurrent() else { return .replacement(.refused(original, .staleService)) }

        let draft = Self.replacementDraft(request.draft, original: observed)
        if let refusal = Self.authoringRefusal(for: draft, creator: observed.creator) {
            return .replacement(.refused(original, refusal, originalState: .present(observed)))
        }
        let scope = await validateScope(observed.creator, observed.directory, true)
        if let failure = scope.failure {
            let adjusted: OpenCodeAutomationFailure
            if case .unsupportedAuthoring(.creatorScope) = failure {
                adjusted = .ineligibleReplacement(.creatorScope)
            } else {
                adjusted = failure
            }
            return .replacement(.refused(original, adjusted, originalState: .present(observed)))
        }
        let created: OpenCodeAutomationRow
        do {
            created = try await transport.create(.init(
                creator: observed.creator, directory: scope.directory, draft: draft))
        } catch let error as OpenCodeAutomationTransportError {
            switch error {
            case .refused(let failure):
                return .replacement(.refused(original, failure, originalState: .present(observed)))
            case .uncertain(let uncertainty):
                return .replacement(.uncertain(original, uncertainty,
                                               originalState: .present(observed),
                                               replacementState: nil))
            }
        } catch {
            return .replacement(.uncertain(original, .outcomeUnknown,
                                           originalState: .present(observed), replacementState: nil))
        }

        guard Self.validAutomationID(created.automationID),
              created.automationID != original.automationID else {
            return .replacement(.uncertain(original, .invalidResponse,
                                           originalState: .present(observed),
                                           replacementState: nil))
        }
        let replacement = OpenCodeAutomationReference(service: service,
                                                      automationID: created.automationID)
        guard await isCurrent() else {
            return .replacement(.uncertain(original, .serviceChanged,
                                           originalState: .present(observed),
                                           replacement: replacement, replacementRow: created,
                                           replacementState: .present(created)))
        }

        do {
            try await transport.delete(original.automationID)
        } catch let error as OpenCodeAutomationTransportError {
            let deletion = Self.outcome(error)
            let states = await readStates(original: original, replacement: replacement)
            if case .present = states.original, case .present = states.replacement {
                return .replacement(.replacementCreated(original: original, replacement: replacement,
                                                        row: created, deletion: deletion,
                                                        originalState: states.original,
                                                        replacementState: states.replacement))
            }
            if case .absent = states.original, case .present = states.replacement {
                return .replacement(.replaced(original: original, replacement: replacement,
                                              row: created, originalState: .absent,
                                              replacementState: states.replacement))
            }
            return .replacement(.uncertain(original, Self.uncertainty(from: deletion),
                                           originalState: states.original,
                                           replacement: replacement, replacementRow: created,
                                           replacementState: states.replacement))
        } catch {
            return .replacement(.replacementCreated(
                original: original, replacement: replacement, row: created,
                deletion: .uncertain(.outcomeUnknown),
                originalState: .unknown(.unavailable), replacementState: .present(created)))
        }

        guard await isCurrent() else {
            return .replacement(.replacementCreated(
                original: original, replacement: replacement, row: created,
                deletion: .uncertain(.serviceChanged),
                originalState: .unknown(.staleService), replacementState: .present(created)))
        }
        return .replacement(.replaced(original: original, replacement: replacement,
                                      row: created, originalState: .absent,
                                      replacementState: .present(created)))
    }

    /// Explicit user-confirmed cleanup for a replacement whose original DELETE
    /// failed. It never creates a second replacement, never resumes/pauses and
    /// never deletes the replacement.
    func reconcile(_ request: OpenCodeAutomationReconcileRequest) async -> OpenCodeAutomationResponse {
        let original = request.original
        guard original.service == service, request.replacement.service == service,
              original.automationID != request.replacement.automationID else {
            return .replacement(.refused(original, .staleService,
                                         replacement: request.replacement))
        }
        guard await isCurrent() else {
            return .replacement(.refused(original, .staleService,
                                         replacement: request.replacement))
        }
        let states = await readStates(original: original, replacement: request.replacement)
        switch (states.original, states.replacement) {
        case (.absent, .present(let replacementRow)):
            return .replacement(.replaced(original: original, replacement: request.replacement,
                                          row: replacementRow, originalState: .absent,
                                          replacementState: states.replacement))
        case (.present, .absent):
            return .replacement(.refused(original, .replacementMissing,
                                         originalState: states.original,
                                         replacement: request.replacement,
                                         replacementState: .absent))
        case (.present, .present(let replacementRow)):
            do {
                try await transport.delete(original.automationID)
            } catch let error as OpenCodeAutomationTransportError {
                let after = await readStates(original: original, replacement: request.replacement)
                if case .absent = after.original, case .present = after.replacement {
                    return .replacement(.replaced(original: original, replacement: request.replacement,
                                                  row: replacementRow, originalState: .absent,
                                                  replacementState: after.replacement))
                }
                return .replacement(.replacementCreated(
                    original: original, replacement: request.replacement, row: replacementRow,
                    deletion: Self.outcome(error), originalState: after.original,
                    replacementState: after.replacement))
            } catch {
                return .replacement(.replacementCreated(
                    original: original, replacement: request.replacement, row: replacementRow,
                    deletion: .uncertain(.outcomeUnknown),
                    originalState: states.original, replacementState: states.replacement))
            }
            guard await isCurrent() else {
                return .replacement(.replacementCreated(
                    original: original, replacement: request.replacement, row: replacementRow,
                    deletion: .uncertain(.serviceChanged),
                    originalState: .unknown(.staleService), replacementState: states.replacement))
            }
            return .replacement(.replaced(original: original, replacement: request.replacement,
                                          row: replacementRow, originalState: .absent,
                                          replacementState: states.replacement))
        case (.absent, .absent):
            return .replacement(.refused(original, .notFound, originalState: .absent,
                                         replacement: request.replacement,
                                         replacementState: .absent))
        default:
            let replacementRow: OpenCodeAutomationRow?
            if case .present(let row) = states.replacement { replacementRow = row } else { replacementRow = nil }
            return .replacement(.uncertain(original, .outcomeUnknown,
                                           originalState: states.original,
                                           replacement: request.replacement,
                                           replacementRow: replacementRow,
                                           replacementState: states.replacement))
        }
    }

    private struct ReadStates {
        let original: OpenCodeAutomationObservedState
        let replacement: OpenCodeAutomationObservedState
    }

    private func readStates(original: OpenCodeAutomationReference,
                            replacement: OpenCodeAutomationReference) async -> ReadStates {
        guard await isCurrent() else {
            return ReadStates(original: .unknown(.staleService),
                              replacement: .unknown(.staleService))
        }
        let originalState = await readState(original)
        let replacementState = await readState(replacement)
        return ReadStates(original: originalState, replacement: replacementState)
    }

    private func readState(_ reference: OpenCodeAutomationReference) async -> OpenCodeAutomationObservedState {
        guard await isCurrent() else { return .unknown(.staleService) }
        do {
            let row = try await transport.get(reference.automationID)
            guard row.automationID == reference.automationID else { return .unknown(.invalidResponse) }
            return .present(row)
        } catch let error as OpenCodeAutomationTransportError {
            if case .refused(.notFound) = error { return .absent }
            return .unknown(error.failure ?? .unavailable)
        } catch {
            return .unknown(.unavailable)
        }
    }

    private static func authoringRefusal(for draft: OpenCodeAutomationDraft,
                                         creator: HarnessSessionID?) -> OpenCodeAutomationFailure? {
        if case .event = draft.trigger { return .unsupportedAuthoring(.eventWatch) }
        if case .unknown = draft.trigger { return .unsupportedAuthoring(.unknownTrigger) }
        if case .shell = draft.action { return .unsupportedAuthoring(.shellAction) }
        guard !draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .unsupportedAuthoring(.invalidName)
        }
        switch draft.action {
        case .code:
            if creator == nil { return .unsupportedAuthoring(.creatorScope) }
        case .prompt(_, .subagent), .prompt(_, .none):
            if creator == nil { return .unsupportedAuthoring(.creatorScope) }
        case .prompt, .shell:
            break
        }
        return nil
    }

    private static func replacementDraft(_ draft: OpenCodeAutomationDraft,
                                         original: OpenCodeAutomationRow) -> OpenCodeAutomationDraft {
        var draft = draft
        if case .prompt = draft.action, case .prompt(_, let originalTarget) = original.action {
            switch draft.action {
            case .prompt(let text, .none):
                // Keep the original recipient unless the editor explicitly chose
                // another one. The provider otherwise defaults a missing target to
                // the creator, which can silently retarget the schedule.
                if case .unknown = originalTarget {
                    break
                } else {
                    draft.action = .prompt(text: text, target: originalTarget)
                }
            default:
                break
            }
        }
        return draft
    }

    private static func outcome(_ error: OpenCodeAutomationTransportError)
        -> OpenCodeAutomationMutationOutcome {
        switch error {
        case .refused(let failure): .refused(failure)
        case .uncertain(let uncertainty): .uncertain(uncertainty)
        }
    }

    private static func uncertainty(from outcome: OpenCodeAutomationMutationOutcome)
        -> OpenCodeAutomationUncertainty {
        switch outcome {
        case .uncertain(let uncertainty): uncertainty
        case .refused, .succeeded: .cleanupUnconfirmed
        }
    }

    private static func validAutomationID(_ id: String) -> Bool {
        id.hasPrefix("aut_") && id.utf8.count <= 512 && !id.contains("/") && !id.utf8.contains(0)
    }
}

private extension OpenCodeAutomationReplacementResult {
    static func refused(_ original: OpenCodeAutomationReference,
                        _ failure: OpenCodeAutomationFailure,
                        originalState: OpenCodeAutomationObservedState = .unknown(.unavailable),
                        replacement: OpenCodeAutomationReference? = nil,
                        replacementState: OpenCodeAutomationObservedState? = nil) -> Self {
        .init(original: original, replacement: replacement, replacementRow: nil,
              outcome: .refused(failure), originalState: originalState,
              replacementState: replacementState)
    }

    static func uncertain(_ original: OpenCodeAutomationReference,
                          _ uncertainty: OpenCodeAutomationUncertainty,
                          originalState: OpenCodeAutomationObservedState,
                          replacement: OpenCodeAutomationReference? = nil,
                          replacementRow: OpenCodeAutomationRow? = nil,
                          replacementState: OpenCodeAutomationObservedState? = nil) -> Self {
        .init(original: original, replacement: replacement,
              replacementRow: replacementRow, outcome: .uncertain(uncertainty),
              originalState: originalState, replacementState: replacementState)
    }

    static func replaced(original: OpenCodeAutomationReference,
                         replacement: OpenCodeAutomationReference,
                         row: OpenCodeAutomationRow?,
                         originalState: OpenCodeAutomationObservedState,
                         replacementState: OpenCodeAutomationObservedState) -> Self {
        .init(original: original, replacement: replacement, replacementRow: row,
              outcome: .replaced, originalState: originalState,
              replacementState: replacementState)
    }

    static func replacementCreated(original: OpenCodeAutomationReference,
                                   replacement: OpenCodeAutomationReference,
                                   row: OpenCodeAutomationRow,
                                   deletion: OpenCodeAutomationMutationOutcome,
                                   originalState: OpenCodeAutomationObservedState,
                                   replacementState: OpenCodeAutomationObservedState) -> Self {
        .init(original: original, replacement: replacement, replacementRow: row,
              outcome: .replacementCreated(originalDeletion: deletion),
              originalState: originalState, replacementState: replacementState)
    }
}
