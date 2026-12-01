import Foundation

/// The supported ways to recreate one logical workbench entry on a target Host.
public enum HostRestoration: Codable, Equatable, Sendable {
    case shell(directory: String)
    case openCode(OpenCodeResumeContext)
    case openCodeConversation(HostConversationRestoration)
    case freshHarness(HarnessKind, directory: String, configuration: OpenCodeConfigurationReference?)
    /// A replacement PTY for one Host-verified Claude conversation. The snapshot
    /// is durable evidence, not permission to adopt an arbitrary session: the
    /// target requires a UUID and its own Claude recovery revision. An older
    /// Host rejects this unknown case instead of interpreting it as a fresh
    /// harness, so it can never reopen the record without the requested resume.
    case claudeCode(ClaudeCodeSession, directory: String)
}

extension HostRestoration {
    /// The verified Claude snapshot carried by a `.claudeCode` restoration.
    /// Other restorations have no Claude session to resume.
    public var claudeCodeSession: ClaudeCodeSession? {
        if case .claudeCode(let session, _) = self { return session }
        return nil
    }
}

/// Durable native-client context only. It never transports a transcript, draft,
/// endpoint credential or service lease across Hosts. Tab IDs are harness IDs,
/// not record/terminal routing identities. A nil selection is the Home route.
public struct HostConversationRestoration: Codable, Equatable, Sendable {
    public let launch: OpenCodeLaunchContext
    public let configuration: OpenCodeConfigurationReference?
    public let tabs: [HarnessSessionID]
    public let selected: HarnessSessionID?

    public init(launch: OpenCodeLaunchContext, configuration: OpenCodeConfigurationReference?,
                tabs: [HarnessSessionID], selected: HarnessSessionID?) throws {
        guard launch.isValid, launch.bridgeID == nil, launch.profile?.isV2 == true,
              OpenCodeConversationCompatibility.supports(launch.reportedVersion),
              tabs.count <= 256, Set(tabs).count == tabs.count,
              tabs.allSatisfy({ OpenCodeResumeContext(sessionID: $0, launch: launch).isValid }),
              selected.map({ tabs.contains($0) }) ?? true,
              configuration.map({ Self.safePath($0.path) && $0.name.utf8.count <= 256
                  && $0.name.rangeOfCharacter(from: .controlCharacters) == nil }) ?? true else {
            throw HostLifecycleIssue.recoveryUnavailable
        }
        self.launch = launch
        self.configuration = configuration
        self.tabs = tabs
        self.selected = selected
    }

    private static func safePath(_ value: String) -> Bool {
        value.hasPrefix("/") && !value.utf8.contains(0) && value.utf8.count <= 8_192
    }

    private enum CodingKeys: String, CodingKey { case launch, configuration, tabs, selected }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(launch: c.decode(OpenCodeLaunchContext.self, forKey: .launch),
                      configuration: c.decodeIfPresent(OpenCodeConfigurationReference.self, forKey: .configuration),
                      tabs: c.decode([HarnessSessionID].self, forKey: .tabs),
                      selected: c.decodeIfPresent(HarnessSessionID.self, forKey: .selected))
    }
}

/// Typed record context transferred to the target; never terminal output or a
/// complete process environment.
public struct HostRecreateContext: Codable, Equatable, Sendable {
    public let recordID: SessionRecordID
    public let metadata: SessionMetadata
    public let restoration: HostRestoration
    public let sourceRevision: UInt64

    public init(recordID: SessionRecordID, metadata: SessionMetadata,
                restoration: HostRestoration, sourceRevision: UInt64) {
        self.recordID = recordID
        self.metadata = metadata
        self.restoration = restoration
        self.sourceRevision = sourceRevision
    }
}

public enum HostUpgradePhase: String, Codable, CaseIterable, Sendable {
    case prepared
    case endingSource
    case sourceEnded
    case authorizedRecovery
    case importingTarget
    case startingTarget
    case committed
    case failed
    case cancelled
}

public struct HostUpgradePlan: Codable, Equatable, Sendable {
    public let id: UUID
    public let route: HostRecordRoute
    public let target: HostBuildKey
    public let context: HostRecreateContext

    public init(id: UUID, route: HostRecordRoute, target: HostBuildKey, context: HostRecreateContext) {
        self.id = id
        self.route = route
        self.target = target
        self.context = context
    }
}

public struct HostUpgradeStatus: Codable, Equatable, Sendable {
    public let id: UUID
    public let phase: HostUpgradePhase
    public let source: HostedTerminalReference
    public let target: HostedTerminalReference?
    public let issue: HostLifecycleIssue?

    public init(id: UUID, phase: HostUpgradePhase, source: HostedTerminalReference,
                target: HostedTerminalReference?, issue: HostLifecycleIssue?) {
        self.id = id
        self.phase = phase
        self.source = source
        self.target = target
        self.issue = issue
    }
}

/// A user-reviewed recovery of confirmed interrupted history. It is not an
/// acknowledgment that the source ended normally and never comes from mere
/// unreachability or a changed generation.
public struct HostRecoveryReview: Codable, Equatable, Sendable {
    public let id: UUID
    public let route: HostRecordRoute
    public let context: HostRecreateContext
    public let observedOwner: HostReference
    public let reason: SessionRetentionReason

    public init(id: UUID, route: HostRecordRoute, context: HostRecreateContext,
                observedOwner: HostReference, reason: SessionRetentionReason) {
        self.id = id
        self.route = route
        self.context = context
        self.observedOwner = observedOwner
        self.reason = reason
    }
}

public enum HostRecreateAuthorization: Codable, Equatable, Sendable {
    case ended(HostSourceEndReceipt)
    case reviewedRecovery(HostRecoveryReview)
}
