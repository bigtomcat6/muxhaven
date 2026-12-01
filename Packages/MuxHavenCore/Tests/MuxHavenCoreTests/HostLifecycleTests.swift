import Foundation
import Testing
@testable import MuxHavenCore

struct HostLifecycleTests {
    @Test func conversationStopRequiresPositiveExactPurposeBoundEvidence() throws {
        let terminal = HostedTerminalReference(host: HostReference(hostID: UUID(), generation: UUID()),
                                               terminalID: TerminalSessionID())
        let ticket = OpenCodeServiceTicket(hostGeneration: terminal.host.generation,
                                            serviceGeneration: UUID(), leaseID: UUID(),
                                            launch: OpenCodeServiceLaunch(terminalID: terminal.terminalID, bridgeID: UUID()))
        let binding = HostConversationStopIdentity(recordID: SessionRecordID(), allocationID: UUID(),
                                                    operationID: UUID(), terminal: terminal,
                                                    ticket: ticket, purpose: .replacementRelease)
        let receipt = try HostConversationStopReceipt(identity: binding, actionAdmissionClosed: true,
                                                       ownedWorkQuiesced: true, callbacksFenced: true)
        #expect(try roundTrip(receipt) == receipt)
        for flags in [(false, true, true), (true, false, true), (true, true, false)] {
            #expect(throws: HostLifecycleIssue.sourceEndUnconfirmed) {
                try HostConversationStopReceipt(identity: binding, actionAdmissionClosed: flags.0,
                                                 ownedWorkQuiesced: flags.1, callbacksFenced: flags.2)
            }
        }
        let userEnd = HostConversationStopIdentity(recordID: binding.recordID, allocationID: binding.allocationID,
                                                    operationID: binding.operationID, terminal: terminal,
                                                    ticket: ticket, purpose: .userEnd)
        #expect(throws: HostLifecycleIssue.wrongOwner) { try receipt.validate(expected: userEnd) }
        #expect(throws: HostLifecycleIssue.wrongOwner) {
            try HostMaintenanceConversationEvidence(stop: receipt, cleanup: .confirmed, issues: [])
        }
        let maintenanceIdentity = HostConversationStopIdentity(recordID: binding.recordID, allocationID: binding.allocationID,
            operationID: binding.operationID, terminal: terminal, ticket: ticket, purpose: .maintenance)
        let maintenanceStop = try HostConversationStopReceipt(identity: maintenanceIdentity, actionAdmissionClosed: true,
                                                               ownedWorkQuiesced: true, callbacksFenced: true)
        let evidence = try HostMaintenanceConversationEvidence(stop: maintenanceStop, cleanup: .confirmed, issues: [])
        let status = HostMaintenanceEffectStatus(identity: HostMaintenanceEffectIdentity(reviewID: UUID(),
            effectID: binding.operationID, recordID: binding.recordID, terminal: terminal), admission: .admitted,
            pty: .unconfirmed, cleanup: .confirmed, issues: [], evidenceRevision: 1, conversation: evidence)
        #expect(try roundTrip(status).hasConfirmedOwnedExecution)
        let wrongAttempt = HostMaintenanceEffectStatus(identity: HostMaintenanceEffectIdentity(reviewID: UUID(),
            effectID: UUID(), recordID: binding.recordID, terminal: terminal), admission: .admitted,
            pty: .unconfirmed, cleanup: .confirmed, issues: [], evidenceRevision: 1, conversation: evidence)
        #expect(!wrongAttempt.hasConfirmedOwnedExecution)
        #expect(throws: (any Error).self) { try roundTrip(wrongAttempt) }
        let foreignTicket = OpenCodeServiceTicket(hostGeneration: UUID(), serviceGeneration: ticket.serviceGeneration,
                                                   leaseID: ticket.leaseID, launch: ticket.launch)
        let foreign = HostConversationStopIdentity(recordID: binding.recordID, allocationID: binding.allocationID,
                                                    operationID: binding.operationID, terminal: terminal,
                                                    ticket: foreignTicket, purpose: .replacementRelease)
        #expect(throws: HostLifecycleIssue.wrongOwner) {
            try HostConversationStopReceipt(identity: foreign, actionAdmissionClosed: true,
                                             ownedWorkQuiesced: true, callbacksFenced: true)
        }
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(receipt)) as? [String: Any])
        object["callbacksFenced"] = false
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(HostConversationStopReceipt.self, from: JSONSerialization.data(withJSONObject: object))
        }
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(HostOwnedExecutionStopEvidence.self, from: Data("{\"projectionExited\":{}}".utf8))
        }
    }
    @Test func managedSurfaceCapabilityIsExactAndIndependent() throws {
        #expect(RuntimeBuildIdentity.currentStatusRevision == 5)
        #expect(HostRuntimeInfo.currentOpenCodeLaunchRevision == 7)
        #expect(HostRuntimeInfo.minimumOpenCodeConversationLaunchRevision == 5)
        for revision in [nil, 0, 2, -1] as [Int?] {
            #expect(!HostRuntimeInfo(buildIdentity: nil, openCodeLaunchRevision: 5,
                openCodeConversationRevision: revision, hostLifecycleRevision: 1,
                recordTransferRevision: 1, surfaceLifecycleRevision: 1).supportsSurfaceLifecycle)
        }
        #expect(!HostRuntimeInfo(buildIdentity: nil, openCodeLaunchRevision: 4,
            openCodeConversationRevision: 1).supportsConversation)
        for revision in [nil, 0, 2, -1] as [Int?] {
            let info = HostRuntimeInfo(buildIdentity: nil, openCodeLaunchRevision: 5,
                                       openCodeConversationRevision: 1, hostLifecycleRevision: 1,
                                       recordTransferRevision: 1, surfaceLifecycleRevision: revision)
            #expect(!info.supportsSurfaceLifecycle)
            #expect(info.supportsConversation)
        }
        let supported = HostRuntimeInfo(buildIdentity: nil, openCodeLaunchRevision: 5,
                                        openCodeConversationRevision: 1, hostLifecycleRevision: 1,
                                        recordTransferRevision: 1, surfaceLifecycleRevision: 1)
        #expect(try roundTrip(supported).supportsSurfaceLifecycle)
        #expect(!HostRuntimeInfo(buildIdentity: nil, surfaceLifecycleRevision: 1).supportsSurfaceLifecycle)
        let old = try JSONDecoder().decode(HostRuntimeInfo.self, from: Data("{}".utf8))
        #expect(!old.supportsSurfaceLifecycle)
    }

    @Test func conversationRestorationValidatesOrderSelectionStorageAndDecode() throws {
        var launch = OpenCodeLaunchContext(workingDirectory: "/tmp/project", home: "/tmp/home")
        launch.profile = .v2_1_4
        launch.reportedVersion = "2.2.5"
        let tabs = [HarnessSessionID("ses_b"), HarnessSessionID("ses_a")]
        let context = try HostConversationRestoration(launch: launch, configuration: nil,
                                                     tabs: tabs, selected: tabs[1])
        let restoration = HostRestoration.openCodeConversation(context)
        #expect(try roundTrip(restoration) == restoration)
        #expect(try roundTrip(context).tabs == tabs)
        #expect(throws: HostLifecycleIssue.recoveryUnavailable) {
            try HostConversationRestoration(launch: launch, configuration: nil,
                                            tabs: tabs, selected: HarnessSessionID("ses_missing"))
        }
        #expect(throws: HostLifecycleIssue.recoveryUnavailable) {
            try HostConversationRestoration(launch: launch, configuration: nil,
                                            tabs: [tabs[0], tabs[0]], selected: nil)
        }
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(context)) as? [String: Any])
        object["selected"] = ["rawValue": "ses_foreign"]
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(HostConversationRestoration.self, from: JSONSerialization.data(withJSONObject: object))
        }
        launch.bridgeID = UUID()
        #expect(throws: HostLifecycleIssue.recoveryUnavailable) {
            try HostConversationRestoration(launch: launch, configuration: nil, tabs: [], selected: nil)
        }
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(HostRestoration.self, from: Data("{\"unknownSurface\":{}}".utf8))
        }
    }
    @Test func conversationRestorationAdmitsExact227AndTheVerified24Minor() throws {
        // 2.2.5 remains the retained exact baseline; exact 2.2.7 is admitted beside it
        // after the Task B #99 static evidence review at MuxHaven commit
        // 1e0f86968af3b41960af8e06ca87eedfa887bc66. Revision 7 additionally admits the
        // reviewed stable 2.4 line. Other unreviewed 2.2 patches and 2.3 stay closed.
        for version in ["2.2.5", "2.2.7", "2.4.0", "2.4.2", "2.4.99"] {
            var admitted = OpenCodeLaunchContext(workingDirectory: "/tmp/project", home: "/tmp/home")
            admitted.profile = .v2_1_4
            admitted.reportedVersion = version
            let restoration = try HostConversationRestoration(
                launch: admitted, configuration: nil,
                tabs: [HarnessSessionID("ses_root")], selected: HarnessSessionID("ses_root"))
            #expect(restoration.launch.reportedVersion == version)
        }

        for version in ["2.2.0", "2.2.6", "2.2.99", "2.3.0", "2.3.2",
                        "2.5.0", "2.4.0-rc.1", "2.4.0+build.7"] {
            var launch = OpenCodeLaunchContext(workingDirectory: "/tmp/project", home: "/tmp/home")
            launch.profile = .v2_1_4
            launch.reportedVersion = version
            #expect(throws: HostLifecycleIssue.recoveryUnavailable) {
                try HostConversationRestoration(
                    launch: launch, configuration: nil,
                    tabs: [HarnessSessionID("ses_root")],
                    selected: HarnessSessionID("ses_root"))
            }
        }
    }

    private func roundTrip<T: Codable & Equatable>(_ value: T) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
    }

    private func key(_ character: Character = "a") throws -> HostBuildKey {
        try HostBuildKey(rawValue: String(repeating: String(character), count: 64))
    }

    @Test func referencesRoundTripAndRemainHashable() throws {
        let hostID = UUID(), generation = UUID()
        let host = HostReference(hostID: hostID, generation: generation)
        let terminal = HostedTerminalReference(host: host, terminalID: TerminalSessionID(UUID()))
        #expect(try roundTrip(host) == host)
        #expect(try roundTrip(terminal) == terminal)
        #expect(Set([host, HostReference(hostID: hostID, generation: generation)]).count == 1)
        #expect(Set([host, HostReference(hostID: hostID, generation: UUID())]).count == 2)
        #expect(Set([terminal, HostedTerminalReference(host: host, terminalID: terminal.terminalID)]).count == 1)
    }

    @Test func distributionOrdersCompareNumericallyWithinOneChannel() throws {
        let older = HostDistributionOrder(channel: "stable", major: 0, minor: 1, patch: 9, build: 9)
        let newer = HostDistributionOrder(channel: "stable", major: 0, minor: 1, patch: 10, build: 1)
        let newerBuild = HostDistributionOrder(channel: "stable", major: 0, minor: 1, patch: 10, build: 10)
        #expect(newer.isNewer(than: older))
        #expect(newerBuild.isNewer(than: newer))
        #expect(!older.isNewer(than: newer))
        #expect(!newer.isNewer(than: newer))
        #expect(!newer.isNewer(than: HostDistributionOrder(channel: "beta", major: 9, minor: 0, patch: 0, build: 0)))
        #expect(!HostDistributionOrder(channel: "beta", major: 9, minor: 0, patch: 0, build: 0).isNewer(than: newer))
        #expect(try roundTrip(newer) == newer)
    }

    @Test func runtimeDirectoryAndRouteValuesRoundTrip() throws {
        let build = try key()
        let runtime = HostRuntimeRecord(
            key: build,
            hostID: UUID(),
            namespace: HostDeploymentNamespace.production,
            bundleRelativePath: "Runtimes/\(build.rawValue)/MuxHavenHostRuntime.app",
            phase: .draining
        )
        #expect(try roundTrip(runtime) == runtime)
        #expect(HostRuntimePhase.allCases.map(\.rawValue) == ["ready", "active", "draining", "retiring", "retired"])

        let route = HostRecordRoute(
            recordID: SessionRecordID(UUID()),
            current: HostedTerminalReference(
                host: HostReference(hostID: UUID(), generation: UUID()),
                terminalID: TerminalSessionID(UUID())
            ),
            revision: UInt64.max
        )
        #expect(try roundTrip(route) == route)
        let snapshot = HostDirectorySnapshot(revision: 4, active: build, runtimes: [runtime], maintenanceID: UUID())
        #expect(try roundTrip(snapshot) == snapshot)
    }

    @Test func restorationUpgradeAndAllocationValuesRoundTrip() throws {
        let build = try key()
        let route = HostRecordRoute(
            recordID: SessionRecordID(UUID()),
            current: HostedTerminalReference(
                host: HostReference(hostID: UUID(), generation: UUID()),
                terminalID: TerminalSessionID(UUID())
            ),
            revision: 7
        )
        let launch = OpenCodeLaunchContext(workingDirectory: "/tmp/project", home: "/tmp/home")
        let context = HostRecreateContext(
            recordID: route.recordID,
            metadata: SessionMetadata(customName: "Saved", pinned: true),
            restoration: .openCode(OpenCodeResumeContext(sessionID: HarnessSessionID("ses_saved"), launch: launch)),
            sourceRevision: route.revision
        )
        #expect(try roundTrip(context) == context)
        #expect(try roundTrip(HostRestoration.shell(directory: "/tmp/project")) == .shell(directory: "/tmp/project"))
        let fresh = HostRestoration.freshHarness(
            .claudeCode,
            directory: "/tmp/project",
            configuration: OpenCodeConfigurationReference(name: "Original", path: "/tmp/project/opencode.json")
        )
        #expect(try roundTrip(fresh) == fresh)

        let claude = ClaudeCodeSession(
            sessionID: HarnessSessionID("00000000-0000-4000-8000-000000000001"),
            transcriptPath: "/tmp/project/00000000-0000-4000-8000-000000000001.jsonl",
            title: "Saved prompt", state: .idle)
        let claudeRestoration = HostRestoration.claudeCode(claude, directory: "/tmp/project")
        #expect(try roundTrip(claudeRestoration) == claudeRestoration)
        let claudeContext = HostRecreateContext(
            recordID: route.recordID, metadata: SessionMetadata(customName: "Claude"),
            restoration: claudeRestoration, sourceRevision: route.revision)
        #expect(try roundTrip(claudeContext) == claudeContext)

        let plan = HostUpgradePlan(id: UUID(), route: route, target: build, context: context)
        #expect(try roundTrip(plan) == plan)
        #expect(HostUpgradePhase.allCases.map(\.rawValue) == [
            "prepared", "endingSource", "sourceEnded", "authorizedRecovery",
            "importingTarget", "startingTarget", "committed", "failed", "cancelled",
        ])
        let target = HostedTerminalReference(
            host: HostReference(hostID: UUID(), generation: UUID()),
            terminalID: TerminalSessionID(UUID())
        )
        let status = HostUpgradeStatus(id: plan.id, phase: .importingTarget, source: route.current,
                                       target: target, issue: .capacityExceeded)
        #expect(try roundTrip(status) == status)

        let allocation = HostAllocation(id: UUID(), recordID: route.recordID, terminalID: target.terminalID,
                                        build: build, activationRevision: 9)
        #expect(try roundTrip(allocation) == allocation)
        #expect(try roundTrip(HostAllocationOutcome.started(target)) == .started(target))
        #expect(try roundTrip(HostAllocationOutcome.ended) == .ended)
        #expect(try roundTrip(HostAllocationOutcome.unknown) == .unknown)
    }

    @Test func receiptsRecoveryReviewAndAuthorizationRoundTrip() throws {
        let host = HostReference(hostID: UUID(), generation: UUID())
        let source = HostedTerminalReference(host: host, terminalID: TerminalSessionID(UUID()))
        let route = HostRecordRoute(recordID: SessionRecordID(UUID()), current: source, revision: 3)
        let context = HostRecreateContext(recordID: route.recordID, metadata: SessionMetadata(),
                                          restoration: .shell(directory: "/tmp"), sourceRevision: 3)
        let receipt = HostSourceEndReceipt(operationID: UUID(), source: source, context: context)
        #expect(try roundTrip(receipt) == receipt)
        let retirement = HostRetirementReceipt(host: host, directoryRevision: 12)
        #expect(try roundTrip(retirement) == retirement)
        let review = HostRecoveryReview(id: UUID(), route: route, context: context, observedOwner: host,
                                        reason: .interrupted)
        #expect(try roundTrip(review) == review)
        #expect(try roundTrip(HostRecreateAuthorization.ended(receipt)) == .ended(receipt))
        #expect(try roundTrip(HostRecreateAuthorization.reviewedRecovery(review)) == .reviewedRecovery(review))
    }

    @Test func lifecycleIssuesAreStableErrorsAndCodable() throws {
        let issues: [HostLifecycleIssue] = [
            .unsupported, .unavailable, .approvalRequired, .staleReview, .wrongOwner,
            .incompatibleSchema, .capacityExceeded, .sourceEndUnconfirmed,
            .targetOutcomeUnknown, .recoveryUnavailable, .invalidRuntime,
            .storageUnavailable, .cleanupIncomplete,
        ]
        #expect(Set(issues.map(\.rawValue)).count == issues.count)
        #expect(issues.map(\.rawValue) == [
            "unsupported", "unavailable", "approvalRequired", "staleReview", "wrongOwner",
            "incompatibleSchema", "capacityExceeded", "sourceEndUnconfirmed",
            "targetOutcomeUnknown", "recoveryUnavailable", "invalidRuntime",
            "storageUnavailable", "cleanupIncomplete",
        ])
        for issue in issues {
            #expect(try roundTrip(issue) == issue)
            let error: any Error = issue
            #expect(error as? HostLifecycleIssue == issue)
        }
    }

    @Test func maintenanceValuesRoundTripWithoutProjectionAuthorityDrift() throws {
        let active = try key("a")
        let target = try key("b")
        let publication = try HostMaintenancePublicationIdentity(
            build: target, namespace: HostDeploymentNamespace.production,
            bundleRelativePath: "Runtimes/\(target.rawValue)/MuxHavenHostRuntime.app",
            entries: [
                try .init(path: "Contents/Info.plist", device: 2, inode: 4,
                          linkCount: 1, mode: 0o100600, size: 9,
                          modifiedSeconds: 10, modifiedNanoseconds: 11),
                try .init(path: "", device: 1, inode: 3, linkCount: 2,
                          mode: 0o40700, size: 0,
                          modifiedSeconds: 8, modifiedNanoseconds: 7),
            ])
        #expect(publication.entries.map(\.path) == ["", "Contents/Info.plist"])
        #expect(try roundTrip(publication) == publication)
        #expect(throws: HostLifecycleIssue.invalidRuntime) {
            try HostMaintenancePublicationIdentity.Entry(
                path: "/absolute", device: 1, inode: 1, linkCount: 1,
                mode: 0o100600, size: 0, modifiedSeconds: 0, modifiedNanoseconds: 0)
        }
        #expect(throws: HostLifecycleIssue.invalidRuntime) {
            try HostMaintenancePublicationIdentity.Entry(
                path: "../escape", device: 1, inode: 1, linkCount: 1,
                mode: 0o100600, size: 0, modifiedSeconds: 0, modifiedNanoseconds: 0)
        }
        #expect(throws: HostLifecycleIssue.invalidRuntime) {
            try HostMaintenancePublicationIdentity.Entry(
                path: "negative", device: 1, inode: 1, linkCount: 1,
                mode: 0o100600, size: -1, modifiedSeconds: 0, modifiedNanoseconds: 0)
        }
        #expect(throws: HostLifecycleIssue.invalidRuntime) {
            try HostMaintenancePublicationIdentity.Entry(
                path: "nanoseconds", device: 1, inode: 1, linkCount: 1,
                mode: 0o100600, size: 0, modifiedSeconds: 0,
                modifiedNanoseconds: 1_000_000_000)
        }
        #expect(throws: HostLifecycleIssue.invalidRuntime) {
            try HostMaintenancePublicationIdentity(
                build: target, namespace: HostDeploymentNamespace.production,
                bundleRelativePath: "Runtimes/\(target.rawValue)/MuxHavenHostRuntime.app",
                entries: [publication.entries[0], publication.entries[0]])
        }

        let sourceHost = HostReference(hostID: UUID(), generation: UUID())
        let targetHost = HostReference(hostID: UUID(), generation: UUID())
        let sourceRoute = HostRecordRoute(
            recordID: SessionRecordID(UUID()),
            current: HostedTerminalReference(host: sourceHost, terminalID: TerminalSessionID(UUID())),
            revision: 1)
        let historyRoute = HostRecordRoute(
            recordID: SessionRecordID(UUID()),
            current: HostedTerminalReference(host: sourceHost, terminalID: TerminalSessionID(UUID())),
            revision: 1)
        let effectID = UUID()
        let authority = HostMaintenanceAuthority(
            active: active, selectionChannel: "stable",
            selectionOrder: HostDistributionOrder(channel: "stable", major: 1, minor: 0,
                                                  patch: 2, build: 3),
            targetHost: targetHost, publication: publication)
        let review = HostUpdateReview(
            id: UUID(), directoryRevision: 17,
            attempts: [
                HostMaintenanceReviewedAttempt(route: sourceRoute, effectID: effectID),
                HostMaintenanceReviewedAttempt(route: historyRoute, effectID: nil),
            ],
            target: target, authority: authority)
        #expect(review.terminals == [sourceRoute.current, historyRoute.current])
        #expect(try roundTrip(review) == review)

        let encoded = try JSONEncoder().encode(review)
        var object = try #require(
            JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        // `terminals` is derived. A decoder ignores a substitute supplied set
        // instead of allowing it to override the immutable attempts.
        object["terminals"] = ["not", "a", "terminal"]
        let substituted = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(HostUpdateReview.self, from: substituted)
        #expect(decoded.terminals == review.terminals)

        var attempts = try #require(object["attempts"] as? [Any])
        attempts.append(attempts[0])
        object["attempts"] = attempts
        let duplicated = try JSONSerialization.data(withJSONObject: object)
        #expect(throws: (any Error).self) {
            _ = try JSONDecoder().decode(HostUpdateReview.self, from: duplicated)
        }

        let identity = HostMaintenanceEffectIdentity(
            reviewID: review.id, effectID: effectID,
            recordID: sourceRoute.recordID, terminal: sourceRoute.current)
        let request = HostMaintenanceEndRequest(identity: identity, driverID: UUID())
        #expect(try roundTrip(request) == request)
        let ordinary = HostOrdinaryEndFact(
            recordID: historyRoute.recordID, operationID: UUID(),
            terminal: historyRoute.current)
        #expect(try roundTrip(ordinary) == ordinary)
        #expect(ordinary.terminal.host.generation
                == historyRoute.current.host.generation)
        let status = HostMaintenanceEffectStatus(
            identity: identity, admission: .admitted, pty: .ended,
            cleanup: .failed(.cleanupIncomplete),
            issues: [.cleanupIncomplete], evidenceRevision: 4)
        #expect(try roundTrip(status) == status)
        let evidence = HostMaintenanceEvidence(
            pty: .ended, cleanup: .failed(.cleanupIncomplete),
            issues: [.cleanupIncomplete])
        #expect(try roundTrip(evidence) == evidence)
    }

    @Test func unsignedRevisionsKeepTheirFullWidth() throws {
        let route = HostRecordRoute(
            recordID: SessionRecordID(UUID()),
            current: HostedTerminalReference(
                host: HostReference(hostID: UUID(), generation: UUID()),
                terminalID: TerminalSessionID(UUID())
            ),
            revision: .max
        )
        #expect(try roundTrip(route).revision == .max)
        let rental = HostRetirementReceipt(host: route.current.host, directoryRevision: .max)
        #expect(try roundTrip(rental).directoryRevision == .max)
    }
}
