import Foundation

/// Admission for the pinned OpenCode automation HTTP surface. Only a whole,
/// stable 2.4 release is admitted; a future minor, a prerelease/build suffix or
/// a non-numeric patch never inherits it.
public enum OpenCodeAutomationCompatibility {
    public static func supports(_ version: String?) -> Bool {
        guard let version,
              let match = version.wholeMatch(of: /([0-9]+)\.([0-9]+)\.([0-9]+)/) else { return false }
        return match.1 == "2" && match.2 == "4"
    }
}

/// One running Host-owned OpenCode service generation. Credentials and URLs are
/// deliberately absent: callers address a generation, and only the owning Host
/// resolves its private endpoint.
public struct OpenCodeAutomationService: Codable, Hashable, Sendable, Identifiable {
    public let hostID: UUID
    public let hostGeneration: UUID
    public let serviceGeneration: UUID
    public let version: String
    /// The service process's startup directory. It labels the section; it is not
    /// an automation's own `directory`.
    public let serverDirectory: String

    public init(hostID: UUID, hostGeneration: UUID, serviceGeneration: UUID,
                version: String, serverDirectory: String) {
        self.hostID = hostID
        self.hostGeneration = hostGeneration
        self.serviceGeneration = serviceGeneration
        self.version = version
        self.serverDirectory = serverDirectory
    }

    public var id: String {
        "\(hostID.uuidString):\(hostGeneration.uuidString):\(serviceGeneration.uuidString)"
    }

    public var supportsAutomations: Bool {
        OpenCodeAutomationCompatibility.supports(version)
    }
}

public struct OpenCodeAutomationHost: Codable, Hashable, Sendable {
    public let hostID: UUID
    public let hostGeneration: UUID

    public init(hostID: UUID, hostGeneration: UUID) {
        self.hostID = hostID
        self.hostGeneration = hostGeneration
    }
}

/// The exact key of one automation row on one service generation. An automation
/// ID is not unique evidence across services and never substitutes for this pair.
public struct OpenCodeAutomationReference: Codable, Hashable, Sendable, Identifiable {
    public let service: OpenCodeAutomationService
    public let automationID: String

    public init(service: OpenCodeAutomationService, automationID: String) {
        self.service = service
        self.automationID = automationID
    }

    public var id: String { "\(service.id):\(automationID)" }
    public var host: OpenCodeAutomationHost {
        OpenCodeAutomationHost(hostID: service.hostID, hostGeneration: service.hostGeneration)
    }
}

/// The upstream list is unfiltered by default. A directory scope carries only the
/// one saved folder that needs a disabled/`/automation` gate; a catalogue never
/// enumerates every saved location.
public enum OpenCodeAutomationScope: Codable, Equatable, Sendable {
    case all
    case directory(String)

    public var directory: String? {
        if case .directory(let value) = self { return value }
        return nil
    }
}

/// A bounded recursive JSON value for the provider's optional `args` and state
/// values. It is data, never an instruction to the Host.
public indirect enum OpenCodeAutomationJSON: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Decimal)
    case string(String)
    case array([Self])
    case object([String: Self])

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Decimal.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([Self].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: Self].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}

public enum OpenCodeAutomationTrigger: Codable, Equatable, Sendable {
    case at(at: String, timeZone: String?)
    case every(every: String, timeZone: String?)
    case cron(cron: String, timeZone: String?)
    case event(server: String, event: String, arguments: OpenCodeAutomationJSON?)
    case unknown(type: String)

    private enum CodingKeys: String, CodingKey {
        case type, at, every, cron, server, event, args
        case timeZone = "tz"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        let timeZone = try container.decodeIfPresent(String.self, forKey: .timeZone)
        switch type {
        case "at":
            guard let at = try container.decodeIfPresent(String.self, forKey: .at) else {
                throw DecodingError.dataCorruptedError(forKey: .at, in: container,
                                                       debugDescription: "Missing automation time")
            }
            self = .at(at: at, timeZone: timeZone)
        case "every":
            guard let every = try container.decodeIfPresent(String.self, forKey: .every) else {
                throw DecodingError.dataCorruptedError(forKey: .every, in: container,
                                                       debugDescription: "Missing automation interval")
            }
            self = .every(every: every, timeZone: timeZone)
        case "cron":
            guard let cron = try container.decodeIfPresent(String.self, forKey: .cron) else {
                throw DecodingError.dataCorruptedError(forKey: .cron, in: container,
                                                       debugDescription: "Missing automation cron")
            }
            self = .cron(cron: cron, timeZone: timeZone)
        case "event":
            guard let server = try container.decodeIfPresent(String.self, forKey: .server),
                  let event = try container.decodeIfPresent(String.self, forKey: .event) else {
                throw DecodingError.dataCorruptedError(forKey: .event, in: container,
                                                       debugDescription: "Missing automation event")
            }
            self = .event(server: server, event: event,
                          arguments: try container.decodeIfPresent(OpenCodeAutomationJSON.self, forKey: .args))
        default:
            self = .unknown(type: type)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .at(let at, let timeZone):
            try container.encode("at", forKey: .type)
            try container.encode(at, forKey: .at)
            try container.encodeIfPresent(timeZone, forKey: .timeZone)
        case .every(let every, let timeZone):
            try container.encode("every", forKey: .type)
            try container.encode(every, forKey: .every)
            try container.encodeIfPresent(timeZone, forKey: .timeZone)
        case .cron(let cron, let timeZone):
            try container.encode("cron", forKey: .type)
            try container.encode(cron, forKey: .cron)
            try container.encodeIfPresent(timeZone, forKey: .timeZone)
        case .event(let server, let event, let arguments):
            try container.encode("event", forKey: .type)
            try container.encode(server, forKey: .server)
            try container.encode(event, forKey: .event)
            try container.encodeIfPresent(arguments, forKey: .args)
        case .unknown(let type):
            try container.encode(type, forKey: .type)
        }
    }
}

public enum OpenCodeAutomationTarget: Codable, Equatable, Sendable {
    case session(HarnessSessionID)
    case subagent(String)
    case unknown

    private enum CodingKeys: String, CodingKey { case session, subagent }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let raw = try? container.decodeIfPresent(String.self, forKey: .session) {
            self = .session(HarnessSessionID(raw))
        } else if let wrapped = try container.decodeIfPresent(HarnessSessionID.self, forKey: .session) {
            self = .session(wrapped)
        } else if let subagent = try container.decodeIfPresent(String.self, forKey: .subagent) {
            self = .subagent(subagent)
        } else {
            self = .unknown
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .session(let session): try container.encode(session.rawValue, forKey: .session)
        case .subagent(let subagent): try container.encode(subagent, forKey: .subagent)
        case .unknown: break
        }
    }

    public var session: HarnessSessionID? {
        if case .session(let session) = self { return session }
        return nil
    }
}

public enum OpenCodeAutomationAction: Codable, Equatable, Sendable {
    case prompt(text: String, target: OpenCodeAutomationTarget)
    case code(source: String, arguments: OpenCodeAutomationJSON?)
    case shell(command: String)
    case unknown(type: String)

    private enum CodingKeys: String, CodingKey {
        case type, prompt, to, code, args, command
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "prompt":
            let text = try container.decode(String.self, forKey: .prompt)
            let target = try container.decodeIfPresent(OpenCodeAutomationTarget.self, forKey: .to) ?? .unknown
            self = .prompt(text: text, target: target)
        case "code":
            self = .code(source: try container.decode(String.self, forKey: .code),
                         arguments: try container.decodeIfPresent(OpenCodeAutomationJSON.self, forKey: .args))
        case "shell":
            self = .shell(command: try container.decode(String.self, forKey: .command))
        default:
            self = .unknown(type: type)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .prompt(let text, let target):
            try container.encode("prompt", forKey: .type)
            try container.encode(text, forKey: .prompt)
            try container.encode(target, forKey: .to)
        case .code(let source, let arguments):
            try container.encode("code", forKey: .type)
            try container.encode(source, forKey: .code)
            try container.encodeIfPresent(arguments, forKey: .args)
        case .shell(let command):
            try container.encode("shell", forKey: .type)
            try container.encode(command, forKey: .command)
        case .unknown(let type):
            try container.encode(type, forKey: .type)
        }
    }

    public var recipient: HarnessSessionID? {
        guard case .prompt(_, let target) = self else { return nil }
        return target.session
    }
}

/// The editable input for a prompt action. A missing target defaults to the
/// creating session upstream; the Host never invents a different recipient.
public enum OpenCodeAutomationActionInput: Codable, Equatable, Sendable {
    case prompt(text: String, target: OpenCodeAutomationTarget?)
    case code(source: String, arguments: OpenCodeAutomationJSON?)
    case shell(command: String)

    private enum CodingKeys: String, CodingKey {
        case type, prompt, to, code, args, command
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .type) {
        case "prompt":
            self = .prompt(text: try container.decode(String.self, forKey: .prompt),
                           target: try container.decodeIfPresent(OpenCodeAutomationTarget.self, forKey: .to))
        case "code":
            self = .code(source: try container.decode(String.self, forKey: .code),
                         arguments: try container.decodeIfPresent(OpenCodeAutomationJSON.self, forKey: .args))
        case "shell":
            self = .shell(command: try container.decode(String.self, forKey: .command))
        default:
            throw DecodingError.dataCorruptedError(forKey: .type, in: container,
                                                   debugDescription: "Unsupported automation action")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .prompt(let text, let target):
            try container.encode("prompt", forKey: .type)
            try container.encode(text, forKey: .prompt)
            try container.encodeIfPresent(target, forKey: .to)
        case .code(let source, let arguments):
            try container.encode("code", forKey: .type)
            try container.encode(source, forKey: .code)
            try container.encodeIfPresent(arguments, forKey: .args)
        case .shell(let command):
            try container.encode("shell", forKey: .type)
            try container.encode(command, forKey: .command)
        }
    }
}

public enum OpenCodeAutomationStatus: Codable, Equatable, Sendable {
    case active, paused, done, unknown(String)

    public init(rawValue: String) {
        switch rawValue {
        case "active": self = .active
        case "paused": self = .paused
        case "done": self = .done
        default: self = .unknown(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .active: "active"
        case .paused: "paused"
        case .done: "done"
        case .unknown(let value): value
        }
    }

    public init(from decoder: any Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public enum OpenCodeAutomationOutcome: Codable, Equatable, Sendable {
    case fired, late, skipped, disabled, failed, expired, unknown(String)

    public init(rawValue: String) {
        switch rawValue {
        case "fired": self = .fired
        case "late": self = .late
        case "skipped": self = .skipped
        case "disabled": self = .disabled
        case "failed": self = .failed
        case "expired": self = .expired
        default: self = .unknown(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .fired: "fired"
        case .late: "late"
        case .skipped: "skipped"
        case .disabled: "disabled"
        case .failed: "failed"
        case .expired: "expired"
        case .unknown(let value): value
        }
    }

    public init(from decoder: any Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// A confirmed exact managed session to which the main window can navigate.
/// `serviceGeneration` and `directory` are part of the identity: a matching
/// session ID alone never proves the automation and the terminal share a root.
public struct OpenCodeAutomationJump: Codable, Equatable, Hashable, Sendable {
    public let serviceGeneration: UUID
    public let terminalID: TerminalSessionID
    public let session: HarnessSessionID
    public let directory: String

    public init(serviceGeneration: UUID, terminalID: TerminalSessionID,
                session: HarnessSessionID, directory: String) {
        self.serviceGeneration = serviceGeneration
        self.terminalID = terminalID
        self.session = session
        self.directory = directory
    }
}

public enum OpenCodeAutomationEditIneligibility: String, Codable, Equatable, Sendable {
    case inactive
    case shellAction
    case eventTrigger
    case unknownTrigger
    case unknownAction
    case missingCreator
    case creatorScope
    case missingTarget
    case invalidDirectory
    case expired
}

public enum OpenCodeAutomationEditEligibility: Codable, Equatable, Sendable {
    case eligible
    case ineligible(OpenCodeAutomationEditIneligibility)

    public var isEligible: Bool { self == .eligible }
}

/// One provider automation row plus Host-derived, exact managed jump evidence.
/// Lifecycle status and last outcome stay separate; a missing outcome is not a
/// success.
public struct OpenCodeAutomationRow: Codable, Equatable, Sendable, Identifiable {
    public let automationID: String
    public var name: String
    public var projectID: String
    public var creator: HarnessSessionID?
    public var directory: String
    public var trigger: OpenCodeAutomationTrigger
    public var timeZone: String
    public var action: OpenCodeAutomationAction
    public var expiresAt: Date?
    public var status: OpenCodeAutomationStatus
    public var nextDueAt: Date?
    public var runCount: Int
    public var lastRunAt: Date?
    public var lastOutcome: OpenCodeAutomationOutcome?
    public var lastOutput: String?
    public var createdAt: Date
    public var updatedAt: Date
    /// The exact live root that created the row, when that session is managed by
    /// this same service generation and directory.
    public var creatorJump: OpenCodeAutomationJump?
    /// The exact live prompt recipient, when it is a managed session rather than
    /// a subagent.
    public var recipientJump: OpenCodeAutomationJump?

    public var id: String { automationID }

    public init(
        automationID: String,
        name: String,
        projectID: String,
        creator: HarnessSessionID?,
        directory: String,
        trigger: OpenCodeAutomationTrigger,
        timeZone: String,
        action: OpenCodeAutomationAction,
        expiresAt: Date?,
        status: OpenCodeAutomationStatus,
        nextDueAt: Date?,
        runCount: Int,
        lastRunAt: Date?,
        lastOutcome: OpenCodeAutomationOutcome?,
        lastOutput: String?,
        createdAt: Date,
        updatedAt: Date,
        creatorJump: OpenCodeAutomationJump? = nil,
        recipientJump: OpenCodeAutomationJump? = nil
    ) {
        self.automationID = automationID
        self.name = name
        self.projectID = projectID
        self.creator = creator
        self.directory = directory
        self.trigger = trigger
        self.timeZone = timeZone
        self.action = action
        self.expiresAt = expiresAt
        self.status = status
        self.nextDueAt = nextDueAt
        self.runCount = runCount
        self.lastRunAt = lastRunAt
        self.lastOutcome = lastOutcome
        self.lastOutput = lastOutput
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.creatorJump = creatorJump
        self.recipientJump = recipientJump
    }

    public var recipient: HarnessSessionID? {
        action.recipient
    }

    /// Active, known, non-shell and non-MCP rows may be replaced. Paused and Done
    /// rows are never silently reactivated, and shell never gains a fresh
    /// unattended authorization through this workflow.
    public func replacementEligibility(now: Date = Date()) -> OpenCodeAutomationEditEligibility {
        guard status == .active else { return .ineligible(.inactive) }
        guard directory.hasPrefix("/"), !directory.utf8.contains(0), directory.utf8.count <= 8_192 else {
            return .ineligible(.invalidDirectory)
        }
        if let expiresAt, expiresAt <= now { return .ineligible(.expired) }
        switch trigger {
        case .event: return .ineligible(.eventTrigger)
        case .unknown: return .ineligible(.unknownTrigger)
        case .at, .every, .cron: break
        }
        switch action {
        case .shell: return .ineligible(.shellAction)
        case .unknown: return .ineligible(.unknownAction)
        case .prompt(_, let target):
            switch target {
            case .session: return .eligible
            case .subagent:
                return creator == nil ? .ineligible(.missingCreator) : .eligible
            case .unknown:
                return .ineligible(.missingTarget)
            }
        case .code:
            return creator == nil ? .ineligible(.missingCreator) : .eligible
        }
    }

    /// Shell output is the only action whose first line has a defined exit
    /// prefix. Every other shape remains raw output with no inferred exit.
    public var shellOutput: OpenCodeAutomationShellOutput? {
        guard case .shell = action, let lastOutput else { return nil }
        var firstLine = lastOutput
        var remainder = ""
        // Swift treats CRLF as one Character, so search by the newline property
        // rather than a lone "\n" scalar.
        if let newline = lastOutput.firstIndex(where: { $0.isNewline }) {
            firstLine = String(lastOutput[..<newline])
            remainder = String(lastOutput[lastOutput.index(after: newline)...])
        }
        if firstLine == "Exit code: unknown" {
            return OpenCodeAutomationShellOutput(exit: .unknown, output: remainder)
        }
        if let match = firstLine.wholeMatch(of: /Exit code: ([+-]?[0-9]{1,18})/),
           let code = Int(match.1) {
            return OpenCodeAutomationShellOutput(exit: .code(code), output: remainder)
        }
        return OpenCodeAutomationShellOutput(exit: .unavailable, output: lastOutput)
    }
}

public enum OpenCodeAutomationShellExit: Codable, Equatable, Sendable {
    case code(Int)
    case unknown
    /// No exact `Exit code:` first line was present.
    case unavailable
}

public struct OpenCodeAutomationShellOutput: Codable, Equatable, Sendable {
    public let exit: OpenCodeAutomationShellExit
    /// Everything after the exit line, or the complete raw output when no exact
    /// exit line was present.
    public let output: String

    public init(exit: OpenCodeAutomationShellExit, output: String) {
        self.exit = exit
        self.output = output
    }
}

public struct OpenCodeAutomationDraft: Codable, Equatable, Sendable {
    public var name: String
    public var trigger: OpenCodeAutomationTrigger
    public var action: OpenCodeAutomationActionInput
    public var expiresAt: Date?

    public init(name: String, trigger: OpenCodeAutomationTrigger,
                action: OpenCodeAutomationActionInput, expiresAt: Date? = nil) {
        self.name = name
        self.trigger = trigger
        self.action = action
        self.expiresAt = expiresAt
    }
}

public struct OpenCodeAutomationCreateRequest: Codable, Equatable, Sendable {
    public let service: OpenCodeAutomationService
    public var draft: OpenCodeAutomationDraft
    public var creator: HarnessSessionID?
    public var directory: String?

    public init(service: OpenCodeAutomationService, draft: OpenCodeAutomationDraft,
                creator: HarnessSessionID? = nil, directory: String? = nil) {
        self.service = service
        self.draft = draft
        self.creator = creator
        self.directory = directory
    }
}

public struct OpenCodeAutomationReplacementRequest: Codable, Equatable, Sendable {
    public let original: OpenCodeAutomationReference
    public var draft: OpenCodeAutomationDraft

    public init(original: OpenCodeAutomationReference, draft: OpenCodeAutomationDraft) {
        self.original = original
        self.draft = draft
    }
}

/// An explicit, user-confirmed cleanup of a replacement whose original DELETE
/// failed or was not confirmed. It may only read the two exact IDs and DELETE the
/// original; it never creates another automation.
public struct OpenCodeAutomationReconcileRequest: Codable, Equatable, Sendable {
    public let original: OpenCodeAutomationReference
    public let replacement: OpenCodeAutomationReference

    public init(original: OpenCodeAutomationReference, replacement: OpenCodeAutomationReference) {
        self.original = original
        self.replacement = replacement
    }
}

public enum OpenCodeAutomationAuthoringIssue: String, Codable, Equatable, Sendable {
    case eventWatch
    case shellAction
    case unknownTrigger
    case unknownAction
    case invalidDirectory
    case invalidName
    case creatorScope
}

public enum OpenCodeAutomationFailure: Error, Codable, Equatable, Sendable {
    case unsupportedHost
    case unsupportedService(String)
    case unsupportedEndpoint
    case staleService
    case notFound
    case disabled
    case unauthorized
    case forbidden(String)
    case invalidRequest(String)
    case unsupportedAuthoring(OpenCodeAutomationAuthoringIssue)
    case ineligibleReplacement(OpenCodeAutomationEditIneligibility)
    case replacementMissing
    case unavailable
    case invalidResponse
    case httpStatus(Int)
    case cancelled
}

public enum OpenCodeAutomationUncertainty: String, Codable, Equatable, Sendable {
    case outcomeUnknown
    case serviceChanged
    case invalidResponse
    case cleanupUnconfirmed
}

public enum OpenCodeAutomationMutationOutcome: Codable, Equatable, Sendable {
    case succeeded
    case refused(OpenCodeAutomationFailure)
    case uncertain(OpenCodeAutomationUncertainty)
}

public struct OpenCodeAutomationMutationResult: Codable, Equatable, Sendable {
    public let service: OpenCodeAutomationService
    public let automationID: String?
    public let row: OpenCodeAutomationRow?
    public let outcome: OpenCodeAutomationMutationOutcome

    public init(service: OpenCodeAutomationService, automationID: String?,
                row: OpenCodeAutomationRow?, outcome: OpenCodeAutomationMutationOutcome) {
        self.service = service
        self.automationID = automationID
        self.row = row
        self.outcome = outcome
    }

    public var reference: OpenCodeAutomationReference? {
        automationID.map { OpenCodeAutomationReference(service: service, automationID: $0) }
    }
}

public enum OpenCodeAutomationObservedState: Codable, Equatable, Sendable {
    case present(OpenCodeAutomationRow)
    case absent
    case unknown(OpenCodeAutomationFailure)
}

public enum OpenCodeAutomationReplacementOutcome: Codable, Equatable, Sendable {
    case replaced
    case refused(OpenCodeAutomationFailure)
    /// The replacement exists, but deleting the original was refused or remains
    /// uncertain. Both exact IDs are reported; nothing is re-armed or retried.
    case replacementCreated(originalDeletion: OpenCodeAutomationMutationOutcome)
    case uncertain(OpenCodeAutomationUncertainty)
}

public struct OpenCodeAutomationReplacementResult: Codable, Equatable, Sendable {
    public let original: OpenCodeAutomationReference
    public let replacement: OpenCodeAutomationReference?
    public let replacementRow: OpenCodeAutomationRow?
    public let outcome: OpenCodeAutomationReplacementOutcome
    public let originalState: OpenCodeAutomationObservedState
    public let replacementState: OpenCodeAutomationObservedState?

    public init(original: OpenCodeAutomationReference,
                replacement: OpenCodeAutomationReference?,
                replacementRow: OpenCodeAutomationRow?,
                outcome: OpenCodeAutomationReplacementOutcome,
                originalState: OpenCodeAutomationObservedState,
                replacementState: OpenCodeAutomationObservedState?) {
        self.original = original
        self.replacement = replacement
        self.replacementRow = replacementRow
        self.outcome = outcome
        self.originalState = originalState
        self.replacementState = replacementState
    }
}

public enum OpenCodeAutomationAvailability: Codable, Equatable, Sendable {
    case enabled
    case disabled
    case unsupported(version: String)
    case unknown
}

public enum OpenCodeAutomationStatusGroup: String, Codable, CaseIterable, Sendable {
    case active, paused, done, unknown
}

public struct OpenCodeAutomationGroup: Codable, Equatable, Sendable {
    public let status: OpenCodeAutomationStatusGroup
    public let rows: [OpenCodeAutomationRow]

    public init(status: OpenCodeAutomationStatusGroup, rows: [OpenCodeAutomationRow]) {
        self.status = status
        self.rows = rows
    }
}

public struct OpenCodeAutomationServiceSection: Codable, Equatable, Sendable, Identifiable {
    public let service: OpenCodeAutomationService
    public let availability: OpenCodeAutomationAvailability
    /// Present only for a directory-scoped catalogue whose `/api/command` read
    /// succeeded. It never enables native authoring of an MCP event watch.
    public let automationCommandAvailable: Bool?
    public let rows: [OpenCodeAutomationRow]
    /// A per-service read failure is retained beside the service; one failed
    /// service never removes another service's section.
    public let failure: OpenCodeAutomationFailure?
    /// Host-proven live managed roots for authoring a new automation. These are
    /// service-scoped creator choices, not row display evidence.
    public let creators: [OpenCodeAutomationJump]

    public init(service: OpenCodeAutomationService,
                availability: OpenCodeAutomationAvailability,
                automationCommandAvailable: Bool? = nil,
                rows: [OpenCodeAutomationRow],
                failure: OpenCodeAutomationFailure? = nil,
                creators: [OpenCodeAutomationJump] = []) {
        self.service = service
        self.availability = availability
        self.automationCommandAvailable = automationCommandAvailable
        self.rows = rows
        self.failure = failure
        self.creators = creators
    }

    public var id: UUID { service.serviceGeneration }

    /// Active, Paused, Done plus explicit unknown statuses. Rows keep the
    /// provider's oldest-first order inside each group.
    public var groups: [OpenCodeAutomationGroup] {
        OpenCodeAutomationStatusGroup.allCases.compactMap { status in
            let matching = rows.filter {
                switch (status, $0.status) {
                case (.active, .active), (.paused, .paused), (.done, .done):
                    true
                case (.unknown, .unknown):
                    true
                default:
                    false
                }
            }
            return matching.isEmpty ? nil : OpenCodeAutomationGroup(status: status, rows: matching)
        }
    }
}

public struct OpenCodeAutomationHostStatus: Codable, Equatable, Sendable, Identifiable {
    public let host: OpenCodeAutomationHost
    public let supported: Bool
    public let failure: OpenCodeAutomationFailure?

    public init(host: OpenCodeAutomationHost, supported: Bool,
                failure: OpenCodeAutomationFailure? = nil) {
        self.host = host
        self.supported = supported
        self.failure = failure
    }

    public var id: UUID { host.hostGeneration }
}

public struct OpenCodeAutomationCatalogue: Codable, Equatable, Sendable {
    public let scope: OpenCodeAutomationScope
    public let hosts: [OpenCodeAutomationHostStatus]
    public let services: [OpenCodeAutomationServiceSection]
    public let observedAt: Date

    public init(scope: OpenCodeAutomationScope, hosts: [OpenCodeAutomationHostStatus],
                services: [OpenCodeAutomationServiceSection], observedAt: Date) {
        self.scope = scope
        self.hosts = hosts
        self.services = services
        self.observedAt = observedAt
    }

    public static func empty(scope: OpenCodeAutomationScope = .all) -> Self {
        Self(scope: scope, hosts: [], services: [], observedAt: Date())
    }
}

public enum OpenCodeAutomationRequest: Codable, Equatable, Sendable {
    case catalogue(OpenCodeAutomationScope)
    case item(OpenCodeAutomationReference)
    case create(OpenCodeAutomationCreateRequest)
    case pause(OpenCodeAutomationReference)
    case resume(OpenCodeAutomationReference)
    case delete(OpenCodeAutomationReference)
    case replace(OpenCodeAutomationReplacementRequest)
    case reconcile(OpenCodeAutomationReconcileRequest)

    public var service: OpenCodeAutomationService? {
        switch self {
        case .catalogue: nil
        case .item(let reference), .pause(let reference), .resume(let reference),
             .delete(let reference):
            reference.service
        case .create(let request): request.service
        case .replace(let request): request.original.service
        case .reconcile(let request): request.original.service
        }
    }

    public var isMutation: Bool {
        switch self {
        case .catalogue, .item: false
        default: true
        }
    }

    /// A catalogue performs one bounded gate plus list read per running service;
    /// replacement and its explicit cleanup issue several provider requests.
    /// Ordinary single-request operations keep the shared 30-second RPC deadline.
    public var requiresExtendedDeadline: Bool {
        switch self {
        case .catalogue, .replace, .reconcile: true
        default: false
        }
    }
}

public enum OpenCodeAutomationResponse: Codable, Equatable, Sendable {
    case catalogue(OpenCodeAutomationCatalogue)
    case item(OpenCodeAutomationRow)
    case mutation(OpenCodeAutomationMutationResult)
    case replacement(OpenCodeAutomationReplacementResult)
    case failure(OpenCodeAutomationFailure)
}
