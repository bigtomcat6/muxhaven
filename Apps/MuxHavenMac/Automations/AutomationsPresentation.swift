#if os(macOS)
import Foundation
import MuxHavenCore

enum AutomationsLoadResult: Equatable, Sendable {
    case catalogue(OpenCodeAutomationCatalogue)
    /// The owning Host cannot enumerate services or perform typed mutations.
    case unsupportedHost
    /// The Host transport is unavailable. Previously loaded sections stay on screen.
    case failed(String?)
}

struct AutomationCreatorCandidate: Identifiable, Equatable, Sendable {
    let id: HarnessSessionID
    let jump: OpenCodeAutomationJump

    var terminalID: TerminalSessionID { jump.terminalID }
}

/// One exact Host service generation and folder for an associated `/automation`
/// draft. The generic menu has no destination and remains service-agnostic.
struct AutomationDraftDestination: Hashable, Sendable {
    let service: OpenCodeAutomationService
    let directory: String

    static func row(_ row: OpenCodeAutomationRow,
                    in section: OpenCodeAutomationServiceSection) -> Self {
        Self(service: section.service, directory: row.directory)
    }

    @MainActor
    static func editor(_ editor: AutomationEditorModel) -> Self {
        let directory = if editor.isReplacement {
            editor.context.originalRow?.directory ?? editor.context.service.serverDirectory
        } else {
            editor.selectedCreator?.jump.directory ?? editor.context.service.serverDirectory
        }
        return Self(service: editor.context.service, directory: directory)
    }
}

extension OpenCodeAutomationStatus {
    var group: OpenCodeAutomationStatusGroup {
        switch self {
        case .active: return .active
        case .paused: return .paused
        case .done: return .done
        case .unknown: return .unknown
        }
    }
}

enum AutomationScheduleKind: CaseIterable, Hashable, Sendable {
    case at
    case every
    case cron
}

enum AutomationIntervalUnit: Int, CaseIterable, Hashable, Sendable {
    case seconds
    case minutes
    case hours
    case days

    var seconds: Int {
        switch self {
        case .seconds: return 1
        case .minutes: return 60
        case .hours: return 3_600
        case .days: return 86_400
        }
    }

    func upstreamName(for value: Int) -> String {
        let singular = value == 1
        switch self {
        case .seconds: return singular ? "second" : "seconds"
        case .minutes: return singular ? "minute" : "minutes"
        case .hours: return singular ? "hour" : "hours"
        case .days: return singular ? "day" : "days"
        }
    }
}

enum AutomationActionKind: CaseIterable, Hashable, Sendable {
    case prompt
    case code
}

enum AutomationScheduleDraft: Equatable, Sendable {
    case at(Date)
    case every(value: Int, unit: AutomationIntervalUnit)
    case cron(String)
}

enum AutomationActionDraft: Equatable, Sendable {
    case prompt(String)
    case code(String)
}

struct AutomationFormSeed: Equatable, Sendable {
    let name: String
    let schedule: AutomationScheduleDraft
    let action: AutomationActionDraft
    let promptTarget: OpenCodeAutomationTarget?
    let codeArguments: OpenCodeAutomationJSON?
    let timeZone: String
    let expiresAt: Date?
}

enum AutomationEditDisabledReason: Equatable, Sendable {
    case core(OpenCodeAutomationEditIneligibility)
    case unsupportedForm
    case unknownAvailability
    case serviceUnavailable
}

enum AutomationEditability: Equatable, Sendable {
    case enabled(AutomationFormSeed)
    case disabled(AutomationEditDisabledReason)

    var isEnabled: Bool {
        if case .enabled = self { return true }
        return false
    }

    var seed: AutomationFormSeed? {
        if case .enabled(let seed) = self { return seed }
        return nil
    }
}

enum AutomationFolderText {
    /// A compact path for a list row. Home stays as `~`; long paths keep their last two
    /// components so the repository and leaf remain recognizable.
    static func abbreviated(_ path: String) -> String {
        let abbreviated = (path as NSString).abbreviatingWithTildeInPath
        guard abbreviated.count > 52 else { return abbreviated }
        let components = abbreviated.split(separator: "/", omittingEmptySubsequences: true)
        guard components.count > 2 else { return abbreviated }
        return "…/" + components.suffix(2).joined(separator: "/")
    }
}

enum AutomationCronSummary: Equatable, Sendable {
    case everyMinute
    case everyMinutes(Int)
    case hourly(minute: Int)
    case daily(hour: Int, minute: Int)
    case weekdays(hour: Int, minute: Int)
    case weekly(day: Int, hour: Int, minute: Int)
    case monthly(day: Int, hour: Int, minute: Int)
    case raw(String)
}

enum AutomationCron {
    /// Recognizes common five-field cron forms only. Anything else keeps its literal
    /// expression rather than guessing a schedule.
    static func summary(_ expression: String) -> AutomationCronSummary {
        let fields = expression.split(whereSeparator: \.isWhitespace).map(String.init)
        guard fields.count == 5 else { return .raw(expression) }
        let minute = fields[0], hour = fields[1], day = fields[2], month = fields[3], weekday = fields[4]

        if minute == "*", hour == "*", day == "*", month == "*", weekday == "*" {
            return .everyMinute
        }
        if let step = stepValue(minute), step > 0, hour == "*", day == "*", month == "*", weekday == "*" {
            return .everyMinutes(step)
        }
        guard month == "*" else { return .raw(expression) }
        guard let minuteValue = integer(minute), (0...59).contains(minuteValue) else { return .raw(expression) }
        if hour == "*", day == "*", weekday == "*" {
            return .hourly(minute: minuteValue)
        }
        guard let hourValue = integer(hour), (0...23).contains(hourValue) else { return .raw(expression) }
        if day == "*", weekday == "*" {
            return .daily(hour: hourValue, minute: minuteValue)
        }
        if day == "*", weekday == "1-5" {
            return .weekdays(hour: hourValue, minute: minuteValue)
        }
        if day == "*", let weekdayValue = integer(weekday), (0...7).contains(weekdayValue) {
            return .weekly(day: weekdayValue, hour: hourValue, minute: minuteValue)
        }
        if weekday == "*", let dayValue = integer(day), (1...31).contains(dayValue) {
            return .monthly(day: dayValue, hour: hourValue, minute: minuteValue)
        }
        return .raw(expression)
    }

    private static func integer(_ field: String) -> Int? {
        guard !field.isEmpty, field.allSatisfy(\.isNumber), field.count <= 4 else { return nil }
        return Int(field)
    }

    private static func stepValue(_ field: String) -> Int? {
        guard field.hasPrefix("*/") else { return nil }
        return integer(String(field.dropFirst(2)))
    }
}

enum AutomationScheduleText {
    static func summary(_ trigger: OpenCodeAutomationTrigger) -> String {
        switch trigger {
        case .at(let value, _):
            guard let date = parseDate(value) else { return value }
            return Strings.automationOnceOn(date.formatted(date: .abbreviated, time: .shortened))
        case .every(let value, _):
            return Strings.automationEvery(value)
        case .cron(let expression, _):
            return cronText(AutomationCron.summary(expression))
        case .event(_, let event, _):
            return Strings.automationOnEvent(event)
        case .unknown(let type):
            return Strings.automationUnknownTrigger(type)
        }
    }

    static func detail(_ trigger: OpenCodeAutomationTrigger) -> String {
        let base: String
        let zone: String?
        switch trigger {
        case .at(let value, let timeZone):
            base = parseDate(value).map {
                Strings.automationOnceOn($0.formatted(date: .complete, time: .shortened))
            } ?? value
            zone = timeZone
        case .every(let value, let timeZone):
            base = Strings.automationEvery(value)
            zone = timeZone
        case .cron(let expression, let timeZone):
            let summarized = cronText(AutomationCron.summary(expression))
            base = summarized == expression ? expression : summarized + " (" + expression + ")"
            zone = timeZone
        case .event(let server, let event, _):
            base = server.isEmpty
                ? Strings.automationOnEvent(event)
                : Strings.automationOnServerEvent(server, event)
            zone = nil
        case .unknown(let type):
            base = Strings.automationUnknownTrigger(type)
            zone = nil
        }
        guard let zone, !zone.isEmpty else { return base }
        return base + " · " + zone
    }

    static func cronText(_ summary: AutomationCronSummary) -> String {
        switch summary {
        case .everyMinute: return Strings.automationEveryMinute
        case .everyMinutes(let minutes): return Strings.automationEveryMinutes(minutes)
        case .hourly(let minute): return Strings.automationHourlyAtMinute(minute)
        case .daily(let hour, let minute): return Strings.automationDailyAt(clock(hour, minute))
        case .weekdays(let hour, let minute): return Strings.automationWeekdaysAt(clock(hour, minute))
        case .weekly(let day, let hour, let minute):
            return Strings.automationWeeklyOn(weekdayName(day), clock(hour, minute))
        case .monthly(let day, let hour, let minute):
            return Strings.automationMonthlyOn(day, clock(hour, minute))
        case .raw(let expression):
            let trimmed = expression.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? Strings.automationUnknownSchedule : trimmed
        }
    }

    static func draftSummary(_ draft: AutomationScheduleDraft) -> String {
        switch draft {
        case .at(let date):
            return Strings.automationOnceOn(date.formatted(date: .abbreviated, time: .shortened))
        case .every(let value, let unit):
            return Strings.automationEvery("\(value) \(unit.upstreamName(for: value))")
        case .cron(let expression):
            return cronText(AutomationCron.summary(expression))
        }
    }

    static func trigger(_ draft: AutomationScheduleDraft, timeZone: String) -> OpenCodeAutomationTrigger {
        switch draft {
        case .at(let date):
            return .at(at: date.ISO8601Format(), timeZone: timeZone)
        case .every(let value, let unit):
            return .every(every: "\(value) \(unit.upstreamName(for: value))", timeZone: timeZone)
        case .cron(let expression):
            return .cron(cron: expression, timeZone: timeZone)
        }
    }

    static func seed(from trigger: OpenCodeAutomationTrigger) -> AutomationScheduleDraft? {
        switch trigger {
        case .at(let value, _):
            guard let date = parseDate(value) else { return nil }
            return .at(date)
        case .every(let value, _):
            return intervalSeed(value)
        case .cron(let expression, _):
            return .cron(expression)
        case .event, .unknown:
            return nil
        }
    }

    private static func intervalSeed(_ value: String) -> AutomationScheduleDraft? {
        let parts = value.split(whereSeparator: \.isWhitespace).map(String.init)
        guard parts.count == 2, let amount = Int(parts[0]), amount > 0 else { return nil }
        let unit: AutomationIntervalUnit
        switch parts[1].lowercased() {
        case "second", "seconds": unit = .seconds
        case "minute", "minutes": unit = .minutes
        case "hour", "hours": unit = .hours
        case "day", "days": unit = .days
        default: return nil
        }
        return .every(value: amount, unit: unit)
    }

    private static func parseDate(_ value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: value)
    }

    private static func clock(_ hour: Int, _ minute: Int) -> String {
        String(format: "%02d:%02d", hour, minute)
    }

    private static func weekdayName(_ day: Int) -> String {
        // 0 and 7 both mean Sunday. Calendar stands alone, so the name follows the system
        // locale rather than this app's base language.
        let normalized = day == 7 ? 0 : max(0, min(6, day))
        let calendar = Calendar(identifier: .gregorian)
        let symbols = calendar.standaloneWeekdaySymbols
        guard normalized < symbols.count else { return String(day) }
        return symbols[normalized]
    }
}

enum AutomationActionText {
    static func summary(_ action: OpenCodeAutomationAction) -> String {
        switch action {
        case .prompt(let text, _):
            return Strings.automationPromptSummary(oneLine(text))
        case .code(let source, _):
            return Strings.automationCodeSummary(oneLine(source))
        case .shell(let command):
            return Strings.automationShellSummary(oneLine(command))
        case .unknown(let type):
            return Strings.automationUnknownActionType(type)
        }
    }

    static func detail(_ action: OpenCodeAutomationAction) -> String {
        switch action {
        case .prompt(let text, _): return text
        case .code(let source, _): return source
        case .shell(let command): return command
        case .unknown(let type): return Strings.automationUnknownActionType(type)
        }
    }

    static func kind(_ action: OpenCodeAutomationAction) -> String {
        switch action {
        case .prompt: return Strings.automationPrompt
        case .code: return Strings.automationCodeMode
        case .shell: return Strings.automationShell
        case .unknown: return Strings.automationUnknownAction
        }
    }

    static func seed(from action: OpenCodeAutomationAction)
        -> (draft: AutomationActionDraft, target: OpenCodeAutomationTarget?, codeArguments: OpenCodeAutomationJSON?)? {
        switch action {
        case .prompt(let text, let target):
            return (.prompt(text), target, nil)
        case .code(let source, let arguments):
            return (.code(source), nil, arguments)
        case .shell:
            return nil
        case .unknown:
            return nil
        }
    }

    static func input(_ draft: AutomationActionDraft,
                      target: OpenCodeAutomationTarget?,
                      codeArguments: OpenCodeAutomationJSON?) -> OpenCodeAutomationActionInput {
        switch draft {
        case .prompt(let text): return .prompt(text: text, target: target)
        case .code(let source): return .code(source: source, arguments: codeArguments)
        }
    }

    private static func oneLine(_ text: String) -> String {
        let first = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let trimmed = first.trimmingCharacters(in: .whitespaces)
        return trimmed.count <= 120 ? trimmed : String(trimmed.prefix(120)) + "…"
    }
}

enum AutomationRowPresentation {
    static func editability(for row: OpenCodeAutomationRow,
                            section: OpenCodeAutomationServiceSection,
                            now: Date = Date()) -> AutomationEditability {
        guard section.availability == .enabled, section.failure == nil else {
            return .disabled(section.availability == .unknown ? .unknownAvailability : .serviceUnavailable)
        }
        switch row.replacementEligibility(now: now) {
        case .ineligible(let reason):
            return .disabled(.core(reason))
        case .eligible:
            guard let schedule = AutomationScheduleText.seed(from: row.trigger),
                  let action = AutomationActionText.seed(from: row.action) else {
                return .disabled(.unsupportedForm)
            }
            return .enabled(AutomationFormSeed(
                name: row.name, schedule: schedule, action: action.draft,
                promptTarget: action.target, codeArguments: action.codeArguments,
                timeZone: row.timeZone, expiresAt: row.expiresAt
            ))
        }
    }

    /// The Host's exact service-scoped managed-session candidates. This is the only
    /// source for authoring a creator; row jumps remain display/navigation evidence only.
    static func creatorCandidates(in section: OpenCodeAutomationServiceSection) -> [AutomationCreatorCandidate] {
        var seen = Set<HarnessSessionID>()
        return section.creators.compactMap { jump in
            guard jump.serviceGeneration == section.service.serviceGeneration,
                  seen.insert(jump.session).inserted else { return nil }
            return AutomationCreatorCandidate(id: jump.session, jump: jump)
        }
    }
}

enum AutomationServiceText {
    static func title(_ service: OpenCodeAutomationService) -> String {
        AutomationFolderText.abbreviated(service.serverDirectory)
    }

    static func detail(_ service: OpenCodeAutomationService) -> String {
        Strings.automationOpenCodeVersion(service.version)
    }
}

enum AutomationOutcomeText {
    static func text(_ outcome: OpenCodeAutomationOutcome) -> String {
        switch outcome {
        case .fired: return Strings.automationOutcomeFired
        case .late: return Strings.automationOutcomeLate
        case .skipped: return Strings.automationOutcomeSkipped
        case .disabled: return Strings.automationOutcomeDisabled
        case .failed: return Strings.automationOutcomeFailed
        case .expired: return Strings.automationOutcomeExpired
        case .unknown(let value):
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? Strings.automationOutcomeUnknown : trimmed
        }
    }

    static func symbol(_ outcome: OpenCodeAutomationOutcome) -> String {
        switch outcome {
        case .fired: return "bolt.circle"
        case .late: return "clock.badge.exclamationmark"
        case .skipped: return "forward.circle"
        case .disabled: return "pause.circle"
        case .failed: return "xmark.circle"
        case .expired: return "calendar.badge.exclamationmark"
        case .unknown: return "questionmark.circle"
        }
    }

    static func tint(_ outcome: OpenCodeAutomationOutcome) -> AutomationOutcomeTint {
        switch outcome {
        case .fired: return .neutral
        case .failed, .expired: return .negative
        case .late, .unknown: return .warning
        case .skipped, .disabled: return .neutral
        }
    }

    enum AutomationOutcomeTint: Equatable, Sendable {
        case positive
        case negative
        case warning
        case neutral
    }
}

extension AutomationFolderGate {
    /// A scoped folder result is separate from the shared service section's state.
    var authoringMessage: String? {
        switch self {
        case .enabled, .checking:
            return nil
        case .disabled:
            return Strings.automationServiceDisabled
        case .unknown(let failure):
            return failure.map(AutomationFailureText.message)
                ?? Strings.automationServiceAvailabilityUnknown
        }
    }
}

enum AutomationFailureText {
    static func message(_ failure: OpenCodeAutomationFailure) -> String {
        switch failure {
        case .unsupportedHost:
            return Strings.automationsHostUnsupported
        case .unsupportedService(let version):
            return Strings.automationServiceVersionUnsupported(version)
        case .unsupportedEndpoint:
            return Strings.automationEndpointUnsupported
        case .staleService:
            return Strings.automationStaleService
        case .notFound:
            return Strings.automationNotFound
        case .disabled:
            return Strings.automationServiceDisabled
        case .unauthorized:
            return Strings.automationUnauthorized
        case .forbidden(let message):
            return Strings.automationForbidden(message)
        case .invalidRequest(let message):
            return Strings.automationInvalidRequest(message)
        case .unsupportedAuthoring(let issue):
            return Strings.automationAuthoringIssue(issue)
        case .ineligibleReplacement(let reason):
            return Strings.automationEditDisabled(.core(reason))
        case .replacementMissing:
            return Strings.automationNotFound
        case .unavailable:
            return Strings.automationServiceUnavailable
        case .invalidResponse:
            return Strings.automationInvalidResponse
        case .httpStatus(let code):
            return Strings.automationHTTPStatus(code)
        case .cancelled:
            return Strings.automationCancelled
        }
    }
}
#endif
