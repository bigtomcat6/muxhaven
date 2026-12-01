import Foundation

/// The request that creates one Host-owned conversation surface. It carries no transcript
/// or provider payload; the Host captures its launch environment from the account shell.
public struct OpenCodeConversationRequest: Codable, Equatable, Sendable {
    public var workingDirectory: String
    public var configuration: OpenCodeConfigurationReference?
    public var metadata: SessionMetadata?
    /// When set, the Host must create this conversation on that exact already-running
    /// OpenCode service generation. A stale or missing generation fails instead of
    /// starting or borrowing another service.
    public var pinnedServiceGeneration: UUID?

    public init(
        workingDirectory: String,
        configuration: OpenCodeConfigurationReference? = nil,
        metadata: SessionMetadata? = nil,
        pinnedServiceGeneration: UUID? = nil
    ) {
        self.workingDirectory = workingDirectory
        self.configuration = configuration
        self.metadata = metadata
        self.pinnedServiceGeneration = pinnedServiceGeneration
    }
}

/// The surface a Host-created OpenCode client lifetime presents.
public enum OpenCodeSurface: String, Codable, Equatable, Sendable {
    case tui
    case conversation
}

/// One exact stable OpenCode release named by numeric components. Parsing is a whole-string
/// match, so a prefix, prerelease/build suffix, whitespace or an incomplete triple never
/// matches. An exact-release identity requires canonical decimal components (no leading
/// zeros) so an admission list names the release that was reviewed instead of accepting
/// aliases. Verified minor lines use the launch profile's numeric patch shape in
/// `OpenCodeConversationCompatibility.Policy.supports`.
public struct OpenCodeStableRelease: Hashable, Comparable, Sendable, CustomStringConvertible {
    public let major: Int
    public let minor: Int
    public let patch: Int

    public init(_ major: Int, _ minor: Int, _ patch: Int) {
        self.major = major; self.minor = minor; self.patch = patch
    }

    public init?(_ value: String?) {
        guard let value, value.utf8.count <= 32,
              let match = value.wholeMatch(of: /([0-9]+)\.([0-9]+)\.([0-9]+)/),
              let major = Self.canonical(match.1), let minor = Self.canonical(match.2),
              let patch = Self.canonical(match.3) else { return nil }
        self.init(major, minor, patch)
    }

    public var description: String { "\(major).\(minor).\(patch)" }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }

    fileprivate static func canonical(_ digits: Substring) -> Int? {
        guard digits.count <= 9, digits == "0" || digits.first != "0",
              let value = Int(digits) else { return nil }
        return value
    }
}

/// A verified stable minor line. `Policy` membership admits a whole-string numeric release
/// in this exact major/minor: major and minor keep canonical decimal semantics while the
/// patch is any nonempty digit run, matching `OpenCodeLaunchProfile.accepts` without
/// integer conversion or overflow. It never admits a nearby minor or a suffix.
public struct OpenCodeStableMinor: Hashable, Sendable {
    public let major: Int
    public let minor: Int

    public init(_ major: Int, _ minor: Int) {
        self.major = major; self.minor = minor
    }

    /// Parses a reported release only far enough to compare its line. The patch is matched
    /// as `[0-9]+` and never converted, so a long digit run cannot overflow.
    init?(_ version: String?) {
        guard let version,
              let match = version.wholeMatch(of: /([0-9]+)\.([0-9]+)\.[0-9]+/),
              let major = OpenCodeStableRelease.canonical(match.1),
              let minor = OpenCodeStableRelease.canonical(match.2) else { return nil }
        self.init(major, minor)
    }
}

/// Admission for the native GUI conversation surface. The owning Host's launch revision
/// selects the policy: revision 5 keeps the historical exact-release rule, revision 6
/// freezes its exact 2.2.5/2.2.7 pair, and revision 7+ adds the verified 2.4 minor line.
/// Every whole-string numeric patch in a verified line is admitted, matching the launch
/// profile's `[0-9]+` patch shape; an unverified line stays closed, and no prefix can
/// widen it.
public enum OpenCodeConversationCompatibility {
    /// A closed admission policy. `exactVersions` retains evidence for individual releases
    /// (the historical 2.2.5 baseline); `verifiedMinors` admits every whole-string numeric
    /// patch for each listed major/minor line.
    public struct Policy: Equatable, Sendable {
        public let exactVersions: Set<OpenCodeStableRelease>
        public let verifiedMinors: Set<OpenCodeStableMinor>

        public init(exactVersions: Set<OpenCodeStableRelease> = [],
                    verifiedMinors: Set<OpenCodeStableMinor> = []) {
            self.exactVersions = exactVersions
            self.verifiedMinors = verifiedMinors
        }

        public func supports(_ version: String?) -> Bool {
            if let release = OpenCodeStableRelease(version), exactVersions.contains(release) {
                return true
            }
            guard let line = OpenCodeStableMinor(version) else { return false }
            return verifiedMinors.contains(line)
        }

        /// The explicit exact-release baseline. A verified minor admits more patches than
        /// this set can enumerate; use `supports` for the complete decision.
        public var supportedVersions: Set<String> {
            Set(exactVersions.map(\.description))
        }
    }

    /// Revision 5's frozen rule: the exact release with the original source evidence.
    /// It is never widened, even when a later revision verifies additional minor lines.
    public static let historicalPolicy = Policy(exactVersions: [OpenCodeStableRelease(2, 2, 5)])

    /// Revision 6's frozen rule. Keep 2.2.5 as the exact baseline for existing sessions.
    /// Exact 2.2.7 is admitted beside it following the Task B #99 static evidence review
    /// at MuxHaven commit 1e0f86968af3b41960af8e06ca87eedfa887bc66 and Host projection+retry
    /// 48 passing. A revision-6 Host keeps its 2.4 TUI launch surface, but its native
    /// conversation contract stays closed and is never widened by a later policy.
    static let revisionSixPolicy = Policy(exactVersions: [
        OpenCodeStableRelease(2, 2, 5),
        OpenCodeStableRelease(2, 2, 7),
    ])

    /// Revision 7's verified-minor policy. Exact 2.2.5/2.2.7 remain for sessions saved by
    /// revision 5/6 Hosts, and the whole stable 2.4 line is admitted after reviewed native
    /// conversation evidence. Unverified 2.2 patches (including 2.2.6), 2.3 and any
    /// prerelease or build-suffixed release stay closed. Add an `OpenCodeStableMinor` only
    /// after reviewed evidence, which then admits every whole-string numeric patch in it.
    public static let verifiedPolicy = Policy(
        exactVersions: [
            OpenCodeStableRelease(2, 2, 5),
            OpenCodeStableRelease(2, 2, 7),
        ],
        verifiedMinors: [OpenCodeStableMinor(2, 4)])

    /// Selects by the owning Host's advertised *launch* revision, not by this client's
    /// own version. A Host below the conversation minimum has no native GUI admission.
    /// Revision 5 never inherits a minor verified later, revision 6 keeps its exact
    /// 2.2.5/2.2.7 pair, and unknown later revisions use the closed verified policy
    /// rather than an open range.
    public static func policy(forLaunchRevision revision: Int?) -> Policy? {
        policy(forLaunchRevision: revision, verified: verifiedPolicy)
    }

    static func policy(forLaunchRevision revision: Int?, verified: Policy) -> Policy? {
        guard let revision,
              revision >= HostRuntimeInfo.minimumOpenCodeConversationLaunchRevision else { return nil }
        switch revision {
        case HostRuntimeInfo.minimumOpenCodeConversationLaunchRevision:
            return historicalPolicy
        case HostRuntimeInfo.minimumOpenCodeConversationLaunchRevision + 1:
            return revisionSixPolicy
        default:
            return verified
        }
    }

    public static func supports(_ version: String?, launchRevision: Int?) -> Bool {
        policy(forLaunchRevision: launchRevision)?.supports(version) ?? false
    }

    /// Admission for this build. Use `supports(_:launchRevision:)` when the owning Host
    /// may be older; a global version check is not authority for another Host's records.
    public static func supports(_ version: String?) -> Bool {
        verifiedPolicy.supports(version)
    }

    public static var supportedVersions: Set<String> {
        verifiedPolicy.supportedVersions
    }
}

extension HostRuntimeInfo {
    /// Per-record GUI admission from the owning Host's advertised policy. The saved
    /// release must be exact-baseline or inside a verified minor line; `supportsConversation`
    /// alone does not prove the record's native event contract.
    public func admitsNativeConversation(_ version: String?) -> Bool {
        supportsConversation
            && OpenCodeConversationCompatibility.supports(version, launchRevision: openCodeLaunchRevision)
    }
}

public struct DiffLine: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Equatable, Sendable {
        case added, removed, context, header
    }

    public var kind: Kind
    public var text: String

    public init(kind: Kind, text: String) {
        self.kind = kind
        self.text = text
    }
}

public struct OpenCodeConversationNotice: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Equatable, Sendable {
        case error, retry, compaction, freeLimit, info, agentSwitched, modelSwitched, moved
    }

    public var kind: Kind
    public var text: String
    public var retry: OpenCodeRetryNotice?
    public var resetAt: Date?
    /// Distinct files named by a synthetic message's `metadata.instruction.paths`.
    /// System `instructionSources` keys are never substituted for these paths.
    public var instructionPaths: [String]?

    public init(
        kind: Kind,
        text: String,
        retry: OpenCodeRetryNotice? = nil,
        resetAt: Date? = nil,
        instructionPaths: [String]? = nil
    ) {
        self.kind = kind
        self.text = text
        self.retry = retry
        self.resetAt = resetAt
        self.instructionPaths = instructionPaths
    }
}

public struct OpenCodeRetryNotice: Codable, Equatable, Sendable {
    public let attempt: Int
    public let at: Date

    public init(attempt: Int, at: Date) {
        self.attempt = attempt
        self.at = at
    }
}

public enum OpenCodeToolDisplay: String, Codable, Equatable, Sendable {
    case shell, glob, read, grep, webfetch, websearch, write, edit, subagent, execute, patch,
         todowrite, question, skill, generic
}

public struct OpenCodeToolSummary: Codable, Equatable, Sendable {
    public enum State: String, Codable, Equatable, Sendable {
        case streaming, running, completed, failed, denied
    }

    public let toolID: String
    public let name: String
    public let display: OpenCodeToolDisplay
    public var summary: String
    public var state: State

    public init(
        toolID: String,
        name: String,
        display: OpenCodeToolDisplay,
        summary: String,
        state: State
    ) {
        self.toolID = toolID
        self.name = name
        self.display = display
        self.summary = summary
        self.state = state
    }
}

public struct OpenCodeSubagentRow: Codable, Equatable, Sendable {
    public enum State: String, Codable, Equatable, Sendable {
        case streaming, running, completed, failed, denied
    }

    public let toolID: String
    public let sessionID: HarnessSessionID?
    public let agent: String?
    public let description: String?
    public let model: String?
    public let continued: Bool
    public let background: Bool
    public var state: State

    public init(
        toolID: String,
        sessionID: HarnessSessionID?,
        agent: String?,
        description: String?,
        model: String?,
        continued: Bool,
        background: Bool,
        state: State
    ) {
        self.toolID = toolID
        self.sessionID = sessionID
        self.agent = agent
        self.description = description
        self.model = model
        self.continued = continued
        self.background = background
        self.state = state
    }
}

public struct OpenCodeBackgroundCompletion: Codable, Equatable, Sendable {
    public enum Source: String, Codable, Equatable, Sendable {
        case subagent, shell
    }

    public enum State: Codable, Equatable, Sendable {
        case completed, failed, cancelled, other(String)
    }

    public let source: Source
    public let agent: String?
    public let state: State
    public let description: String
    public let childSessionID: HarnessSessionID?

    public init(
        source: Source,
        agent: String?,
        state: State,
        description: String,
        childSessionID: HarnessSessionID?
    ) {
        self.source = source
        self.agent = agent
        self.state = state
        self.description = description
        self.childSessionID = childSessionID
    }
}

/// A typed content reference returned by a tool. A file URI is a reference, not
/// permission to read it, and no universal truncation or diff mapping is inferred.
public enum OpenCodeToolContent: Codable, Equatable, Sendable {
    case text(String)
    case file(uri: String, mime: String, name: String?)
}

public enum OpenCodeContentCompleteness: Codable, Equatable, Sendable {
    case unknown
}

public struct OpenCodeToolFileDiff: Codable, Equatable, Sendable {
    public let path: String
    public let additions: Int
    public let deletions: Int
    public let lines: [DiffLine]

    public init(path: String, additions: Int, deletions: Int, lines: [DiffLine]) {
        self.path = path
        self.additions = additions
        self.deletions = deletions
        self.lines = lines
    }
}

/// Detail read from the containing message for one exact tool ID. Diffs are limited
/// to the evidenced `edit` and `patch` metadata.files producers.
public struct OpenCodeToolDetail: Codable, Equatable, Sendable {
    public var input: String
    public var content: [OpenCodeToolContent]
    public var error: String?
    public var files: [OpenCodeToolFileDiff]?
    public var locallyLimited: Bool
    public var providerCompleteness: OpenCodeContentCompleteness

    public init(
        input: String = "",
        content: [OpenCodeToolContent] = [],
        error: String? = nil,
        files: [OpenCodeToolFileDiff]? = nil,
        locallyLimited: Bool = false,
        providerCompleteness: OpenCodeContentCompleteness = .unknown
    ) {
        self.input = input
        self.content = content
        self.error = error
        self.files = files
        self.locallyLimited = locallyLimited
        self.providerCompleteness = providerCompleteness
    }
}

/// One projected timeline row. `id` is "<messageID>:<ordinal>" so paging and text
/// deltas keep stable anchors. Copy never selects a reply from these row kinds.
public struct OpenCodeConversationEntry: Identifiable, Codable, Equatable, Sendable {
    public enum Kind: Codable, Equatable, Sendable {
        case user(text: String, canRevert: Bool)
        case text(String)
        case reasoning(String)
        case tool(OpenCodeToolSummary)
        case subagent(OpenCodeSubagentRow)
        case completion(OpenCodeBackgroundCompletion)
        case notice(OpenCodeConversationNotice)
        case unknown
    }

    public let id: String
    public let messageID: String
    public var kind: Kind
    public var created: Date?
    /// Reasoning part completion only when the provider sent `time.completed`.
    /// Assistant/message completion is not substituted here.
    public var reasoningCompleted: Date?

    public init(
        id: String,
        messageID: String,
        kind: Kind,
        created: Date? = nil,
        reasoningCompleted: Date? = nil
    ) {
        self.id = id
        self.messageID = messageID
        self.kind = kind
        self.created = created
        self.reasoningCompleted = reasoningCompleted
    }
}

public enum OpenCodeMessageKind: String, Codable, Equatable, Sendable {
    case agentSwitched, modelSwitched, locationSwitched, user, synthetic, system, skill, shell,
         assistant, compaction, idle, unknown
}

/// Explicit compaction state for a message fact. A running or failed compaction is
/// never copyable, and an empty completed summary is skipped.
public enum OpenCodeCompactionFact: Codable, Equatable, Sendable {
    case running(summary: String)
    case completed(summary: String, native: Bool)
    case failed(error: String)
    case cancelled
}

public struct OpenCodeCompactionTokens: Codable, Equatable, Sendable {
    public let input: Int
    public let output: Int

    public init(input: Int, output: Int) {
        self.input = input
        self.output = output
    }
}

/// Ordered message-level facts retained even when a message has no visible entries.
/// Assistant completion is a step fact and never closes a whole reply by itself.
public struct OpenCodeMessageFact: Codable, Equatable, Sendable {
    public let id: String
    public let kind: OpenCodeMessageKind
    public let created: Date
    public let assistantCompleted: Date?
    public let compaction: OpenCodeCompactionFact?
    public let assistantStreamed: Date?
    public let generatedTokens: Int?
    public let compactionTokens: OpenCodeCompactionTokens?

    public init(
        id: String,
        kind: OpenCodeMessageKind,
        created: Date,
        assistantCompleted: Date? = nil,
        compaction: OpenCodeCompactionFact? = nil,
        assistantStreamed: Date? = nil,
        generatedTokens: Int? = nil,
        compactionTokens: OpenCodeCompactionTokens? = nil
    ) {
        self.id = id
        self.kind = kind
        self.created = created
        self.assistantCompleted = assistantCompleted
        self.compaction = compaction
        self.assistantStreamed = assistantStreamed
        self.generatedTokens = generatedTokens
        self.compactionTokens = compactionTokens
    }
}

public struct OpenCodeTurnLine: Codable, Equatable, Sendable {
    public let agent: String?
    public let providerID: String?
    public let modelID: String?
    public let variant: String?
    public let tokensPerSecond: Double?

    public init(
        agent: String?,
        providerID: String?,
        modelID: String?,
        variant: String?,
        tokensPerSecond: Double?
    ) {
        self.agent = agent
        self.providerID = providerID
        self.modelID = modelID
        self.variant = variant
        self.tokensPerSecond = tokensPerSecond
    }
}

/// The running turn's shared line and the input time from which the App ticks.
public struct OpenCodeRunningTurn: Codable, Equatable, Sendable {
    public let line: OpenCodeTurnLine
    public let startedAt: Date?

    public init(line: OpenCodeTurnLine, startedAt: Date?) {
        self.line = line
        self.startedAt = startedAt
    }
}

/// A finished reply boundary derived from an authoritative idle message, with the
/// last visible entry before it as the visual anchor.
public struct OpenCodeReplyFooter: Codable, Equatable, Sendable {
    public let boundaryMessageID: String
    public let lastEntryID: String
    public let nextMessageID: String?
    public let finished: Date
    public let line: OpenCodeTurnLine
    public let duration: TimeInterval?
    public let interrupted: Bool

    public init(
        boundaryMessageID: String,
        lastEntryID: String,
        nextMessageID: String? = nil,
        finished: Date,
        line: OpenCodeTurnLine,
        duration: TimeInterval?,
        interrupted: Bool
    ) {
        self.boundaryMessageID = boundaryMessageID
        self.lastEntryID = lastEntryID
        self.nextMessageID = nextMessageID
        self.finished = finished
        self.line = line
        self.duration = duration
        self.interrupted = interrupted
    }
}

public struct OpenCodePendingPermission: Codable, Equatable, Sendable {
    public let id: String
    public let sessionID: HarnessSessionID
    public let title: String
    public let body: String
    public let allowAlways: Bool
    public let toolID: String?

    public init(
        id: String,
        sessionID: HarnessSessionID,
        title: String,
        body: String,
        allowAlways: Bool,
        toolID: String? = nil
    ) {
        self.id = id
        self.sessionID = sessionID
        self.title = title
        self.body = body
        self.allowAlways = allowAlways
        self.toolID = toolID
    }
}

public struct OpenCodeFormOption: Codable, Equatable, Sendable {
    public let value: String
    public let label: String
    public let description: String?

    public init(value: String, label: String, description: String? = nil) {
        self.value = value
        self.label = label
        self.description = description
    }
}

public enum OpenCodeFormValue: Codable, Equatable, Sendable {
    case text(String)
    case choices([String])
    case bool(Bool)
}

/// A native-form field. The supported subset is unconstrained service-owned string,
/// boolean and multiselect fields; numeric values are never coerced into text.
public struct OpenCodeFormField: Codable, Equatable, Sendable {
    public enum FieldType: String, Codable, Equatable, Sendable {
        case string, boolean, multiselect
    }

    public let key: String
    public let title: String?
    public let description: String?
    public let type: FieldType
    public let options: [OpenCodeFormOption]?
    public let required: Bool
    public let defaultValue: OpenCodeFormValue?

    public init(
        key: String,
        title: String? = nil,
        description: String? = nil,
        type: FieldType,
        options: [OpenCodeFormOption]? = nil,
        required: Bool = false,
        defaultValue: OpenCodeFormValue? = nil
    ) {
        self.key = key
        self.title = title
        self.description = description
        self.type = type
        self.options = options
        self.required = required
        self.defaultValue = defaultValue
    }
}

/// Ownership of a pending form. A global request is never attributed to the selected
/// session, and an unknown owner string is preserved without coercion.
public enum OpenCodeFormOwner: Codable, Equatable, Sendable {
    case session(HarnessSessionID)
    case global
    case unknown(String)
}

/// A whole-form support decision. Unsupported requests retain their identity and an
/// explanation for the TUI fallback; they are never partially submitted or cancelled.
public enum OpenCodeFormPresentation: Codable, Equatable, Sendable {
    case supported([OpenCodeFormField])
    case unsupported(reason: String)
}

public struct OpenCodePendingForm: Codable, Equatable, Sendable {
    public let id: String
    public let owner: OpenCodeFormOwner
    public let title: String
    public let presentation: OpenCodeFormPresentation

    public init(id: String, owner: OpenCodeFormOwner, title: String, presentation: OpenCodeFormPresentation) {
        self.id = id
        self.owner = owner
        self.title = title
        self.presentation = presentation
    }
}

public enum OpenCodeLocationOwner: Codable, Equatable, Sendable {
    case home
    case session(HarnessSessionID)
}

/// The explicit effective directory for location-dependent reads and actions. State
/// holds nil until this is resolved; it never substitutes a server default.
public struct OpenCodeLocationContext: Codable, Equatable, Sendable {
    public let owner: OpenCodeLocationOwner
    public let directory: String

    public init(owner: OpenCodeLocationOwner, directory: String) {
        self.owner = owner
        self.directory = directory
    }
}

public struct OpenCodeQueuedPrompt: Codable, Equatable, Sendable {
    public let id: String
    public let text: String

    public init(id: String, text: String) {
        self.id = id
        self.text = text
    }
}

public struct OpenCodePromptFile: Codable, Equatable, Sendable {
    public let uri: String
    public let name: String?
    public let description: String?
    public let mention: String?

    public init(uri: String, name: String? = nil, description: String? = nil, mention: String? = nil) {
        self.uri = uri
        self.name = name
        self.description = description
        self.mention = mention
    }
}

public enum OpenCodePermissionDecision: String, Codable, Equatable, Sendable {
    case once, always, reject
}

public struct OpenCodeChildSession: Codable, Equatable, Sendable {
    public let id: HarnessSessionID
    public let title: String
    public let running: Bool

    public init(id: HarnessSessionID, title: String, running: Bool) {
        self.id = id
        self.title = title
        self.running = running
    }
}

public struct OpenCodeAgentOption: Codable, Equatable, Sendable {
    public let name: String
    public let colour: UInt32?

    public init(name: String, colour: UInt32? = nil) {
        self.name = name
        self.colour = colour
    }
}

public struct OpenCodeModelOption: Codable, Equatable, Sendable {
    public let providerID: String
    public let providerName: String
    public let id: String
    public let name: String
    public let variants: [String]

    public init(providerID: String, providerName: String, id: String, name: String, variants: [String]) {
        self.providerID = providerID
        self.providerName = providerName
        self.id = id
        self.name = name
        self.variants = variants
    }
}

public struct OpenCodeCommandOption: Codable, Equatable, Sendable {
    public let name: String
    public let description: String?

    public init(name: String, description: String? = nil) {
        self.name = name
        self.description = description
    }
}

public struct OpenCodeConversationOptions: Codable, Equatable, Sendable {
    public var agents: [OpenCodeAgentOption]
    public var models: [OpenCodeModelOption]
    public var commands: [OpenCodeCommandOption]

    public init(
        agents: [OpenCodeAgentOption] = [],
        models: [OpenCodeModelOption] = [],
        commands: [OpenCodeCommandOption] = []
    ) {
        self.agents = agents
        self.models = models
        self.commands = commands
    }
}

public struct OpenCodeBottomState: Codable, Equatable, Sendable {
    public var agent: String
    public var agentColor: UInt32?
    public var model: String
    public var provider: String
    public var variant: String?
    public var running: Bool
    public var backgroundHint: Bool
    public var subagents: [OpenCodeChildSession]
    public var shells: Int
    public var contextTokens: Int?
    public var contextPercent: Int?
    public var cost: Double?
    public var location: String
    public var queued: [OpenCodeQueuedPrompt]
    public var permission: OpenCodePendingPermission?
    public var form: OpenCodePendingForm?

    public init(
        agent: String = "",
        agentColor: UInt32? = nil,
        model: String = "",
        provider: String = "",
        variant: String? = nil,
        running: Bool = false,
        backgroundHint: Bool = false,
        subagents: [OpenCodeChildSession] = [],
        shells: Int = 0,
        contextTokens: Int? = nil,
        contextPercent: Int? = nil,
        cost: Double? = nil,
        location: String = "",
        queued: [OpenCodeQueuedPrompt] = [],
        permission: OpenCodePendingPermission? = nil,
        form: OpenCodePendingForm? = nil
    ) {
        self.agent = agent
        self.agentColor = agentColor
        self.model = model
        self.provider = provider
        self.variant = variant
        self.running = running
        self.backgroundHint = backgroundHint
        self.subagents = subagents
        self.shells = shells
        self.contextTokens = contextTokens
        self.contextPercent = contextPercent
        self.cost = cost
        self.location = location
        self.queued = queued
        self.permission = permission
        self.form = form
    }
}

/// Why the displayed transcript may differ from the provider. These disclose local recovery
/// state only; they are never turn results, and transport loss stays in `gap`.
public enum OpenCodeConversationSyncReason: String, Codable, CaseIterable, Sendable {
    case recovering, readFailed, locallyOmitted, ephemeralTextUnavailable
}

public struct OpenCodeConversationState: Codable, Equatable, Sendable {
    public var sessionID: HarnessSessionID?
    public var entries: [OpenCodeConversationEntry]
    public var messages: [OpenCodeMessageFact]
    public var replyFooters: [OpenCodeReplyFooter]
    /// Resolved explicit location; nil while unresolved, never a server default.
    public var location: OpenCodeLocationContext?
    public var hasOlder: Bool
    public var revertedAt: String?
    public var bottom: OpenCodeBottomState
    public var gap: Bool
    /// Set while the timeline shows a child session; nil shows the root.
    public var parent: HarnessSessionID?
    public var options: OpenCodeConversationOptions
    /// Set from a turn's first input until its idle marker.
    public var currentTurn: OpenCodeRunningTurn?
    public var pendingCompactionID: String?
    /// Host-issued token a `.refresh` must echo; a selection change invalidates it.
    public var selectionGeneration: UInt64
    public var syncReasons: [OpenCodeConversationSyncReason]
    /// A generic omission could not retain its slot identity, so reply copy
    /// cannot prove which turn is latest and refuses rather than using an
    /// earlier answer.
    public var genericOmissionBlocksCopy: Bool

    public init(
        sessionID: HarnessSessionID? = nil,
        entries: [OpenCodeConversationEntry] = [],
        messages: [OpenCodeMessageFact] = [],
        replyFooters: [OpenCodeReplyFooter] = [],
        location: OpenCodeLocationContext? = nil,
        hasOlder: Bool = false,
        revertedAt: String? = nil,
        bottom: OpenCodeBottomState = OpenCodeBottomState(),
        gap: Bool = false,
        parent: HarnessSessionID? = nil,
        options: OpenCodeConversationOptions = OpenCodeConversationOptions(),
        currentTurn: OpenCodeRunningTurn? = nil,
        pendingCompactionID: String? = nil,
        selectionGeneration: UInt64 = 0,
        syncReasons: [OpenCodeConversationSyncReason] = [],
        genericOmissionBlocksCopy: Bool = false
    ) {
        self.selectionGeneration = selectionGeneration
        self.syncReasons = syncReasons
        self.genericOmissionBlocksCopy = genericOmissionBlocksCopy
        self.sessionID = sessionID
        self.entries = entries
        self.messages = messages
        self.replyFooters = replyFooters
        self.location = location
        self.hasOlder = hasOlder
        self.revertedAt = revertedAt
        self.bottom = bottom
        self.gap = gap
        self.parent = parent
        self.options = options
        self.currentTurn = currentTurn
        self.pendingCompactionID = pendingCompactionID
    }

    /// Copy rule shared with OpenCode's `messages.copy`. Ordered message facts, not row
    /// kinds or `bottom.running`, choose the last assistant or completed nonempty
    /// compaction at or before `messageID`. Only messages strictly before `revertedAt`
    /// participate, so the revert boundary itself is excluded. A footer passes its idle
    /// `boundaryMessageID`, which lets an assistant with no visible parts be selected.
    ///
    /// Returns nil when no eligible message exists or an explicit boundary is not
    /// resident. A selected assistant with no text returns an empty string rather than
    /// searching further back.
    public func replyText(through messageID: String?) -> String? {
        guard !genericOmissionBlocksCopy else { return nil }
        let boundary: Int
        if let messageID {
            guard let index = messages.firstIndex(where: { $0.id == messageID }) else { return nil }
            boundary = index
        } else {
            guard let index = messages.indices.last else { return nil }
            boundary = index
        }

        var upperBound = boundary + 1
        if let revertedAt {
            // A nonresident revert point cannot be ordered against the loaded window;
            // copy nothing rather than expose text the timeline may be hiding.
            guard let revert = messages.firstIndex(where: { $0.id == revertedAt }) else { return nil }
            upperBound = min(upperBound, revert)
        }

        for message in messages[..<upperBound].reversed() {
            switch message.kind {
            case .assistant:
                return assistantText(for: message.id)
            case .compaction:
                guard case .completed(let summary, _) = message.compaction else { continue }
                let text = summary.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                return text
            default:
                continue
            }
        }
        return nil
    }

    private func assistantText(for messageID: String) -> String {
        let parts = entries.compactMap { entry -> String? in
            guard entry.messageID == messageID, case .text(let text) = entry.kind else { return nil }
            return text
        }
        return parts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public enum OpenCodeConversationUpdate: Codable, Equatable, Sendable {
    case snapshot(sequence: UInt64, OpenCodeConversationState)
    /// Full ordered facts and footers replace the previous arrays atomically.
    case entries(
        sequence: UInt64,
        upserts: [OpenCodeConversationEntry],
        removed: [String],
        messages: [OpenCodeMessageFact],
        replyFooters: [OpenCodeReplyFooter]
    )
    case textDelta(sequence: UInt64, entryID: String, delta: String)
    case bottom(sequence: UInt64, OpenCodeBottomState)
}

public enum OpenCodeConversationAction: Codable, Equatable, Sendable {
    case send(text: String, files: [OpenCodePromptFile], requestID: UUID)
    case interrupt, background, compact
    case replyPermission(id: String, decision: OpenCodePermissionDecision, message: String?)
    case replyForm(id: String, values: [String: OpenCodeFormValue]), cancelForm(id: String)
    case revert(messageID: String), clearRevert
    case fork(before: String?)
    case selectAgent(String), selectModel(providerID: String, modelID: String, variant: String?),
         runCommand(name: String, arguments: String)
    case cancelQueued(id: String), steerQueued(id: String)
    case showSession(HarnessSessionID?)  // A child session; nil returns to its root.
    /// A local presentation action handled by the client, never sent to the provider.
    case refresh(sessionID: HarnessSessionID, selectionGeneration: UInt64)
}
