#if os(macOS)
import Foundation
import MuxHavenCore
import Observation

enum AutomationEditorMode: Equatable, Sendable {
    case create
    case replace
}

struct AutomationEditorContext: Equatable, Sendable {
    let mode: AutomationEditorMode
    let service: OpenCodeAutomationService
    let original: OpenCodeAutomationReference?
    let originalRow: OpenCodeAutomationRow?
    let creators: [AutomationCreatorCandidate]
    let seed: AutomationFormSeed?
    /// Nil means the catalogue did not scope `/api/command` to a folder.
    let commandAvailable: Bool?
}

enum AutomationEditorInvalidReason: Equatable, Sendable {
    case nameRequired
    case emptyAction
    case invalidInterval
    case intervalTooShort
    case invalidCron
    case timeMustBeInTheFuture
    case creatorRequired
}

struct AutomationEditorDraft: Equatable, Sendable {
    let name: String
    let trigger: OpenCodeAutomationTrigger
    let action: OpenCodeAutomationActionInput
    let creator: AutomationCreatorCandidate?
    let directory: String
    let expiresAt: Date?
}

enum AutomationEditorValidation: Equatable, Sendable {
    case valid(AutomationEditorDraft)
    case invalid(AutomationEditorInvalidReason)
}

@MainActor @Observable
final class AutomationEditorModel: Identifiable {
    let id = UUID()
    let context: AutomationEditorContext
    var name: String
    var scheduleKind: AutomationScheduleKind
    var atDate: Date
    var intervalValue: Int
    var intervalUnit: AutomationIntervalUnit
    var cronExpression: String
    var actionKind: AutomationActionKind
    var actionText: String
    var creatorID: HarnessSessionID?
    var isSubmitting = false
    /// Set only by the view's confirmation. Submission without it is never a replacement.
    var confirmingReplacement = false
    var problem: String?
    /// A submitted create was sent but not confirmed. The editor cannot submit again.
    var submissionsSuspended = false
    private let promptTarget: OpenCodeAutomationTarget?
    private let codeArguments: OpenCodeAutomationJSON?
    private let timeZone: String
    private let expiresAt: Date?

    init(context: AutomationEditorContext, now: Date = Date()) {
        self.context = context
        let seed = context.seed
        name = seed?.name ?? ""
        promptTarget = seed?.promptTarget
        codeArguments = seed?.codeArguments
        timeZone = seed?.timeZone ?? TimeZone.current.identifier
        expiresAt = seed?.expiresAt
        let fallbackDate = now.addingTimeInterval(3_600)
        switch seed?.schedule {
        case .at(let date)?:
            scheduleKind = .at
            atDate = date > now ? date : fallbackDate
            intervalValue = 1
            intervalUnit = .hours
            cronExpression = "0 * * * *"
        case .every(let value, let unit)?:
            scheduleKind = .every
            atDate = fallbackDate
            intervalValue = value
            intervalUnit = unit
            cronExpression = "0 * * * *"
        case .cron(let expression)?:
            scheduleKind = .cron
            atDate = fallbackDate
            intervalValue = 1
            intervalUnit = .hours
            cronExpression = expression
        case nil:
            scheduleKind = .every
            atDate = fallbackDate
            intervalValue = 1
            intervalUnit = .hours
            cronExpression = "0 * * * *"
        }
        switch seed?.action {
        case .prompt(let text)?:
            actionKind = .prompt
            actionText = text
        case .code(let text)?:
            actionKind = .code
            actionText = text
        case nil:
            actionKind = .prompt
            actionText = ""
        }
        creatorID = context.creators.first?.id
    }

    var isReplacement: Bool { context.mode == .replace }

    var selectedCreator: AutomationCreatorCandidate? {
        guard let creatorID else { return nil }
        return context.creators.first { $0.id == creatorID }
    }

    var validation: AutomationEditorValidation {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return .invalid(.nameRequired) }
        let trimmedAction = actionText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAction.isEmpty else { return .invalid(.emptyAction) }
        let creator = selectedCreator
        if !isReplacement, creator == nil { return .invalid(.creatorRequired) }

        let schedule: AutomationScheduleDraft
        switch scheduleKind {
        case .at:
            guard atDate > Date() else { return .invalid(.timeMustBeInTheFuture) }
            schedule = .at(atDate)
        case .every:
            guard intervalValue > 0 else { return .invalid(.invalidInterval) }
            let multiplied = intervalValue.multipliedReportingOverflow(by: intervalUnit.seconds)
            guard !multiplied.overflow, multiplied.partialValue > 0 else { return .invalid(.invalidInterval) }
            let minimum = actionKind == .code ? 15 : 60
            guard multiplied.partialValue >= minimum else { return .invalid(.intervalTooShort) }
            schedule = .every(value: intervalValue, unit: intervalUnit)
        case .cron:
            let fields = cronExpression.split(whereSeparator: \.isWhitespace)
            guard fields.count == 5 else { return .invalid(.invalidCron) }
            schedule = .cron(cronExpression.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let action: AutomationActionDraft
        switch actionKind {
        case .prompt: action = .prompt(actionText)
        case .code: action = .code(actionText)
        }
        return .valid(AutomationEditorDraft(
            name: trimmedName,
            trigger: AutomationScheduleText.trigger(schedule, timeZone: timeZone),
            action: AutomationActionText.input(action, target: promptTarget,
                                              codeArguments: codeArguments),
            creator: creator,
            directory: creator?.jump.directory ?? context.service.serverDirectory,
            expiresAt: expiresAt
        ))
    }
}
#endif
