import Foundation

/// Immutable identity of the executing build, captured before serving clients.
public struct RuntimeBuildIdentity: Codable, Equatable, Sendable {
    public static let currentStatusRevision = 5
    private static let receiptByteLimit = 16_384
    // A full immutable Host input manifest is larger than a desktop receipt.
    private static let hostManifestByteLimit = 1_048_576
    public let version: String
    public let build: String
    public let sourceRevision: String?
    public let sourceDirty: Bool?
    public let statusRevision: Int
    /// Present only when this app carries its own Host input manifest. Desktop
    /// provenance and a parent bundle's nested support app are never inferred.
    public let hostBuild: HostBuildIdentity?

    public init(version: String, build: String, sourceRevision: String? = nil,
                sourceDirty: Bool? = nil, statusRevision: Int = currentStatusRevision,
                hostBuild: HostBuildIdentity? = nil) {
        self.version = version; self.build = build; self.sourceRevision = sourceRevision
        self.sourceDirty = sourceDirty; self.statusRevision = statusRevision
        self.hostBuild = hostBuild
    }

    public static let current: Self = {
        var candidate = Bundle.main.bundleURL
        while candidate.path != "/" {
            if candidate.pathExtension == "app" { return read(bundleURL: candidate) }
            candidate.deleteLastPathComponent()
        }
        return Self(version: "development", build: "unknown")
    }()

    public static func read(bundleURL: URL) -> Self {
        func data(_ name: String, limit: Int = receiptByteLimit) -> Data? {
            let url = bundleURL.appendingPathComponent("Contents/" + name)
            guard let size = try? url.resourceValues(forKeys: [.fileSizeKey, .isSymbolicLinkKey]),
                  size.isSymbolicLink != true, let count = size.fileSize, count <= limit,
                  let data = try? Data(contentsOf: url) else { return nil }
            return data
        }
        func dictionary(_ name: String, plist: Bool = false) -> [String: Any]? {
            guard let data = data(name) else { return nil }
            if plist { return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] }
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
        let info = dictionary("Info.plist", plist: true)
        let receipt = dictionary("Resources/release-source.json") ?? dictionary("Resources/runtime-build.json")
        let raw = receipt?["commit"] as? String
        let revision = raw.flatMap { value in
            value.utf8.count == 40 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } ? value : nil
        }
        // A support app carries its own Host manifest. Never search the desktop
        // parent or substitute the desktop release receipt for this identity.
        let hostBuild = data("Resources/host-build.json", limit: hostManifestByteLimit).flatMap {
            try? JSONDecoder().decode(HostBuildIdentity.self, from: $0)
        }
        func text(_ key: String) -> String {
            guard let value = info?[key] as? String, !value.isEmpty, value.utf8.count <= 128,
                  value.rangeOfCharacter(from: .controlCharacters) == nil else { return "unknown" }
            return value
        }
        return Self(version: text("CFBundleShortVersionString"), build: text("CFBundleVersion"),
                    sourceRevision: revision, sourceDirty: receipt?["dirty"] as? Bool,
                    hostBuild: hostBuild)
    }
}

public struct HostRuntimeInfo: Codable, Equatable, Sendable {
    public static let currentWorktreeRevision = 1
    public let worktreeRevision: Int?
    public var supportsWorktreeLaunch: Bool { (worktreeRevision ?? 0) >= Self.currentWorktreeRevision }
    public static let currentRepositoryRevision = 1
    public let repositoryRevision: Int?
    public var supportsRepositoryReview: Bool { (repositoryRevision ?? 0) >= Self.currentRepositoryRevision }
    /// Native 2.2.5 creation/recovery requires the launch revision that gates exact-version
    /// creation before transmission, independently of the conversation attach revision.
    /// Revision 7 admits stable native 2.4.x conversations through the verified-minor
    /// policy; revision 6 admitted the 2.4.x TUI surface. Revisions 2-5 retain their prior
    /// version-specific gates and the minimum conversation revision at launch >= 5 with
    /// conversation revision exactly 1 remains unchanged.
    public static let currentOpenCodeLaunchRevision = 7
    public static let currentOpenCodeConversationRevision = 1
    /// Conversation attach requires the launch policy that first admitted the 2.3.x
    /// trial; admitting stable 2.4.x does not raise this minimum.
    public static let minimumOpenCodeConversationLaunchRevision = 5
    public let openCodeConversationRevision: Int?
    public var supportsConversation: Bool {
        (openCodeLaunchRevision ?? 0) >= Self.minimumOpenCodeConversationLaunchRevision
            && openCodeConversationRevision == Self.currentOpenCodeConversationRevision
    }
    public static let currentHostLifecycleRevision = 1
    public let hostLifecycleRevision: Int?
    public var supportsHostLifecycle: Bool {
        (hostLifecycleRevision ?? 0) >= Self.currentHostLifecycleRevision
    }
    public static let currentRecordTransferRevision = 1
    public let recordTransferRevision: Int?
    public var supportsRecordTransfer: Bool {
        (recordTransferRevision ?? 0) >= Self.currentRecordTransferRevision
    }
    public static let currentMaintenanceRevision = 1
    public let maintenanceRevision: Int?
    /// Revision 1 is the complete contract. Unrecognized values never imply a
    /// weaker or newer form, and the existing lifecycle/transfer prerequisites
    /// remain required.
    public var supportsMaintenance: Bool {
        maintenanceRevision == Self.currentMaintenanceRevision
            && supportsHostLifecycle && supportsRecordTransfer
    }
    public static let currentSurfaceLifecycleRevision = 1
    public let surfaceLifecycleRevision: Int?
    /// Managed owners advertise the exact owner-bound End and Forget contract.
    /// An unrecognized or missing value never enables a fallback.
    public static let currentEndAndForgetRevision = 1
    public let endAndForgetRevision: Int?
    /// Revision 1 is the verified Claude snapshot restoration contract: the
    /// target accepts `.claudeCode` and launches `--resume <UUID>`. Older
    /// targets must refuse it, because their enum decoder cannot carry the
    /// requested conversation and would otherwise reopen a fresh one.
    public static let currentClaudeRecoveryRevision = 1
    public let claudeRecoveryRevision: Int?
    public var supportsClaudeRecovery: Bool {
        claudeRecoveryRevision == Self.currentClaudeRecoveryRevision
            && supportsHostLifecycle && supportsRecordTransfer
    }
    /// Exactly revision 1 is the managed Claude GUI permission contract. An
    /// absent or unrecognized revision must not show prompt detail or redeem it.
    public static let currentClaudePermissionRevision = 1
    public let claudePermissionRevision: Int?
    public var supportsClaudePermission: Bool {
        claudePermissionRevision == Self.currentClaudePermissionRevision
    }
    /// The Host advertises the dedicated peer-messaging endpoint only when its
    /// launch environment and listener share this exact wire revision.
    public static let currentAgentMessagingRevision = AgentMessagingProtocol.version
    public let agentMessagingRevision: Int?
    public var supportsAgentMessaging: Bool {
        agentMessagingRevision == Self.currentAgentMessagingRevision
    }
    /// The Host advertises the local OpenCode automation catalogue and typed
    /// mutations only when it can enumerate already-running owned services.
    /// Listing never starts a service or creates a lease.
    public static let currentOpenCodeAutomationsRevision = 1
    public let openCodeAutomationsRevision: Int?
    public var supportsOpenCodeAutomations: Bool {
        openCodeAutomationsRevision == Self.currentOpenCodeAutomationsRevision
    }
    public static let currentPinnedAutomationDraftRevision = 1
    public let pinnedAutomationDraftRevision: Int?
    public var supportsPinnedAutomationDraft: Bool {
        pinnedAutomationDraftRevision == Self.currentPinnedAutomationDraftRevision
            && supportsConversation && supportsOpenCodeAutomations
    }
    /// Managed creation/replacement/recovery requires every participating owner
    /// and target to negotiate this exact extension independently of PTY support.
    public var supportsSurfaceLifecycle: Bool {
        surfaceLifecycleRevision == Self.currentSurfaceLifecycleRevision
            && supportsConversation && supportsHostLifecycle && supportsRecordTransfer
    }
    public var supportsEndAndForget: Bool {
        endAndForgetRevision == Self.currentEndAndForgetRevision && supportsHostLifecycle
    }
    /// Exactly revision 1 is the local agent-orchestration contract. A missing
    /// or unrecognized value keeps every agent frame off the wire.
    public static let currentAgentOrchestrationRevision = 1
    public let agentOrchestrationRevision: Int?
    public var supportsAgentOrchestration: Bool {
        agentOrchestrationRevision == Self.currentAgentOrchestrationRevision
    }
    public let buildIdentity: RuntimeBuildIdentity?
    public let hostID: UUID?
    public let generation: UUID?
    public let openCodeTabAttentionRevision: Int?
    public let openCodeNativeTabsRevision: Int?
    public let openCodeLaunchRevision: Int?
    public let openCodeSharedServiceRevision: Int?
    /// Optional so older Hosts decode unchanged. Absent means device access is unsupported.
    public let deviceAccessRevision: Int?
    public var supportsDeviceAccess: Bool { (deviceAccessRevision ?? 0) >= 1 }
    /// Additive local-owner LAN status and explicit sharing authorization.
    /// Absent or unrecognized values never enable the administration frames.
    public let deviceAccessAdministrationRevision: Int?
    public var supportsDeviceAccessAdministration: Bool {
        deviceAccessAdministrationRevision == 1 && supportsDeviceAccess
    }
    public var supportsReliableStatus: Bool {
        (buildIdentity?.statusRevision ?? 0) >= RuntimeBuildIdentity.currentStatusRevision
    }

    public init(buildIdentity: RuntimeBuildIdentity?, hostID: UUID? = nil, generation: UUID? = nil, openCodeLaunchRevision: Int? = nil,
                openCodeTabAttentionRevision: Int? = nil, openCodeNativeTabsRevision: Int? = nil, openCodeSharedServiceRevision: Int? = nil,
                repositoryRevision: Int? = nil, worktreeRevision: Int? = nil,
                openCodeConversationRevision: Int? = nil,
                hostLifecycleRevision: Int? = nil, recordTransferRevision: Int? = nil,
                maintenanceRevision: Int? = nil, surfaceLifecycleRevision: Int? = nil,
                endAndForgetRevision: Int? = nil, claudeRecoveryRevision: Int? = nil,
                claudePermissionRevision: Int? = nil,
                agentOrchestrationRevision: Int? = nil,
                agentMessagingRevision: Int? = nil,
                openCodeAutomationsRevision: Int? = nil,
                pinnedAutomationDraftRevision: Int? = nil,
                deviceAccessRevision: Int? = nil,
                deviceAccessAdministrationRevision: Int? = nil) {
        self.openCodeTabAttentionRevision = openCodeTabAttentionRevision; self.openCodeNativeTabsRevision = openCodeNativeTabsRevision
        self.worktreeRevision = worktreeRevision; self.repositoryRevision = repositoryRevision
        self.openCodeConversationRevision = openCodeConversationRevision
        self.buildIdentity = buildIdentity; self.hostID = hostID; self.generation = generation; self.openCodeLaunchRevision = openCodeLaunchRevision
        self.openCodeSharedServiceRevision = openCodeSharedServiceRevision
        self.hostLifecycleRevision = hostLifecycleRevision
        self.recordTransferRevision = recordTransferRevision
        self.maintenanceRevision = maintenanceRevision
        self.surfaceLifecycleRevision = surfaceLifecycleRevision
        self.endAndForgetRevision = endAndForgetRevision
        self.claudeRecoveryRevision = claudeRecoveryRevision
        self.claudePermissionRevision = claudePermissionRevision
        self.agentOrchestrationRevision = agentOrchestrationRevision
        self.agentMessagingRevision = agentMessagingRevision
        self.openCodeAutomationsRevision = openCodeAutomationsRevision
        self.pinnedAutomationDraftRevision = pinnedAutomationDraftRevision
        self.deviceAccessRevision = deviceAccessRevision
        self.deviceAccessAdministrationRevision = deviceAccessAdministrationRevision
    }
}
