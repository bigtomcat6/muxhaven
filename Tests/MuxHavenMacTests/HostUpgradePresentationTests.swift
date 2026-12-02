#if os(macOS)
import AppKit
import Foundation
import MuxHavenCore
import Testing
@testable import MuxHavenHost
@testable import MuxHavenMac

@MainActor
struct HostUpgradePresentationTests {
    init() { _ = NSApplication.shared }

    @Test func sourceReviewTracksRestorationContextRatherThanActivityTime() {
        let terminal = retainedConversation()
        var update = terminal
        update.lastActivityAt = Date(timeIntervalSince1970: 100)
        #expect(terminal.matchesHostReviewContext(update))
        update.openCodeConversationSelected = HarnessSessionID("session-a")
        #expect(!terminal.matchesHostReviewContext(update))
        update = terminal
        update.openCodeConversationTabs?.reverse()
        #expect(!terminal.matchesHostReviewContext(update))
        update = terminal
        update.recordID = SessionRecordID()
        #expect(!terminal.matchesHostReviewContext(update))
    }

    @Test func nativeUpgradeLeavesRestorationToTheOwningHost() throws {
        var source = retainedConversation()
        source.openCodeResume = nil // Home need not have a selected conversation.
        #expect(try AppModel.restorationForHostUpgrade(source, explicit: nil) == nil)
        let explicit = HostRestoration.shell(directory: "/explicit")
        #expect(try AppModel.restorationForHostUpgrade(source, explicit: explicit) == explicit)
        source.surface = nil
        #expect(throws: (any Error).self) {
            try AppModel.restorationForHostUpgrade(source, explicit: nil)
        }
    }

    @Test func reviewDistinguishesNativeTabsFromPTYRestoration() throws {
        var launch = OpenCodeLaunchContext(workingDirectory: "/project", home: "/private-home")
        launch.profile = .v2_1_4
        launch.reportedVersion = "2.2.5"
        let tabs = [HarnessSessionID("ses_second"), HarnessSessionID("ses_first")]
        let native = try HostConversationRestoration(launch: launch, configuration: nil,
                                                    tabs: tabs, selected: tabs[1])
        let restoration = HostRestoration.openCodeConversation(native)
        let tui = HostRestoration.openCode(OpenCodeResumeContext(sessionID: tabs[1], launch: launch))
        #expect(Strings.hostRestorationKind(restoration) != Strings.hostRestorationKind(tui))
        #expect(Strings.hostRestorationDirectory(restoration) == "/project")
        #expect(Strings.upgradeEndWarning(surface: .conversation) != Strings.upgradeEndsProcesses)
        #expect(Strings.upgradeEndWarning(surface: nil) == Strings.upgradeEndsProcesses)
        #expect(Strings.hostRestorationSelected(native) == "ses_first")
        let home = try HostConversationRestoration(launch: launch, configuration: nil,
                                                  tabs: tabs, selected: nil)
        #expect(Strings.hostRestorationSelected(home) == Strings.home)
        #expect(native.tabs == tabs)
    }

    @Test(arguments: [nil, 0, 1, 2] as [Int?])
    func capabilitySummaryAdvertisesOnlyExactSurfaceLifecycle(revision: Int?) {
        let summary = Strings.capabilitySummary(conversationRuntime(revision: revision))
        #expect(summary.contains(Strings.capabilitySurfaceLifecycle) == (revision == 1))
    }

    @Test func unknownLiveUpgradeActionIsInformationalAndNeverPreparesOrEnds() async {
        let terminal = TerminalSession(
            title: "Unverified owner", workingDirectory: "/tmp", harness: .shell,
            process: .running, recordID: SessionRecordID())
        let host = RecordingRuntimeHost(info: nil, rows: [terminal])
        let model = AppModel(host: host, isDemo: false)
        model.apply([terminal])

        model.explainHostUpgrade(terminal)

        #expect(model.hostUpgradeNotice?.text == Strings.hostUpgradeOwnershipUnknown)
        #expect(model.hostUpgradeNotice?.terminalID == terminal.id)
        #expect(model.hostUpgradePresentation == nil)
        #expect(model.hostUpgradeProgress == nil)
        #expect(await host.terminateCalls == 0)
        #expect(await host.recoverCalls == 0)

        // Repeated clicks are harmless and do not create a plan or effect.
        model.explainHostUpgrade(terminal)
        #expect(model.hostUpgradeNotice?.text == Strings.hostUpgradeOwnershipUnknown)
        #expect(model.hostUpgradePresentation == nil)
        #expect(await host.terminateCalls == 0)
    }

    @Test func informationalClickDoesNotConnectManagedPeers() async throws {
        try await withUpgradeFixture { fixture in
            var source = try await fixture.createSource()
            source.metadata = nil // Don't enqueue unrelated group initialization in the App.
            try await fixture.activateTarget()
            let model = fixture.model()
            model.apply([source])
            await model.refreshRuntimeInfo()
            // Preserve the earlier owner evidence without connecting the facade
            // to the source, as when a drifting connection needs a fresh probe.
            model.terminalRuntimeInfo[source.id] = await fixture.sourcePeer.runtimeInfo()
            #expect(model.canOfferHostUpgrade(source))
            #expect(fixture.sourceConnectCount == 0)

            model.explainHostUpgrade(source)

            // The facade connector is where production can enter reconciliation,
            // service start and guarded retirement, even for runtime summaries.
            #expect(fixture.sourceConnectCount == 0)
            #expect(await fixture.sourcePeer.endCallCount == 0)
            #expect(model.hostUpgradeNotice?.text == Strings.hostUpgradeContinuesRunning)
        }
    }

    @Test func unavailableUpgradeIsUnknownEvenIfTheRowHasRecoveryHistory() {
        var terminal = retainedConversation()
        terminal.process = .unavailable
        let model = AppModel(host: RecordingRuntimeHost(info: nil), isDemo: false)
        model.apply([terminal])

        model.explainHostUpgrade(terminal)

        #expect(model.hostUpgradeNotice?.text == Strings.hostUpgradeOwnershipUnknown)
    }

    @Test func endedUpgradeActionPointsToRecoveryInsteadOfRecreating() async {
        let terminal = retainedConversation()
        let host = RecordingRuntimeHost(info: nil, rows: [terminal])
        let model = AppModel(host: host, isDemo: false)
        model.apply([terminal])

        model.explainHostUpgrade(terminal)

        #expect(model.hostUpgradeNotice?.text == Strings.hostUpgradeUseRecovery)
        #expect(model.hostUpgradePresentation == nil)
        #expect(model.hostUpgradeProgress == nil)
        #expect(await host.terminateCalls == 0)
        #expect(await host.recoverCalls == 0)
    }

    @Test func endedUpgradeActionDoesNotInventRecoverability() {
        var terminal = retainedConversation()
        terminal.retentionReason = nil
        let host = RecordingRuntimeHost(info: nil, rows: [terminal])
        let model = AppModel(host: host, isDemo: false)
        model.apply([terminal])

        model.explainHostUpgrade(terminal)

        #expect(model.hostUpgradeNotice?.text == Strings.hostUpgradeEnded)
        #expect(model.hostUpgradeNotice?.text != Strings.hostUpgradeUseRecovery)
    }

    @Test func legacyWaitingUpgradeActionDoesNotPromiseTheNewestRuntime() async {
        let terminal = TerminalSession(
            title: "Live legacy", workingDirectory: "/tmp", harness: .shell,
            process: .running, recordID: SessionRecordID())
        let legacy = HostRuntimeInfo(buildIdentity: nil, generation: UUID())
        let host = RecordingRuntimeHost(info: legacy, rows: [terminal])
        let model = AppModel(host: host, isDemo: false)
        model.apply([terminal])
        model.hostAdoptionPresentation = .legacyWaiting(
            namespace: "org.muxhaven.local.app",
            socket: URL(fileURLWithPath: "/private/tmp/mh-socket"),
            catalogue: URL(fileURLWithPath: "/private/tmp/mh-catalogue"))

        await model.refreshRuntimeInfo()
        await model.refreshTerminalRuntimeInfo(for: terminal.id)
        model.explainHostUpgrade(terminal)

        #expect(model.hostUpgradeNotice?.text == Strings.hostUpgradeLegacyContinuesRunning)
        #expect(model.hostUpgradePresentation == nil)
        #expect(await host.terminateCalls == 0)
    }

    @Test func legacyWaitingNeverPromisesAnEndedTerminalKeepsRunning() {
        var terminal = retainedConversation()
        terminal.retentionReason = .interrupted
        let host = RecordingRuntimeHost(info: nil, rows: [terminal])
        let model = AppModel(host: host, isDemo: false)
        model.apply([terminal])
        model.hostAdoptionPresentation = .legacyWaiting(
            namespace: "org.muxhaven.local.app",
            socket: URL(fileURLWithPath: "/private/tmp/mh-socket"),
            catalogue: URL(fileURLWithPath: "/private/tmp/mh-catalogue"))

        model.explainHostUpgrade(terminal)

        // The ended row wins over the legacy selection: it points at its own
        // eligible recovery and never claims the old service keeps it running.
        #expect(model.hostUpgradeNotice?.text == Strings.hostUpgradeUseRecovery)
        #expect(model.hostUpgradeNotice?.text != Strings.hostUpgradeLegacyContinuesRunning)
    }

    @Test func upgradeOfferRequiresKnownOwnerAndSelectedReceiver() async throws {
        try await withUpgradeFixture { fixture in
            let source = try await fixture.createSource()
            let model = fixture.model()
            model.apply(await fixture.facade.sessions())

            // No owner read has established which Host owns this terminal.
            #expect(!model.canOfferHostUpgrade(source))

            await model.refreshRuntimeInfo()
            await model.refreshTerminalRuntimeInfo(for: source.id)
            // Source is still the selected owner; the action would be noise.
            #expect(!model.canOfferHostUpgrade(source))

            try await fixture.activateTarget()
            await model.refreshRuntimeInfo()
            await model.refreshTerminalRuntimeInfo(for: source.id)
            // The positively different owner is now draining behind the target.
            #expect(model.canOfferHostUpgrade(source))

            model.explainHostUpgrade(source)
            #expect(model.hostUpgradeNotice?.text == Strings.hostUpgradeContinuesRunning)

            // Connectivity evidence can be lost between menu construction and
            // click, without the loaded terminal row having caught up yet.
            model.terminalRuntimeInfo[source.id] = nil
            #expect(!model.canOfferHostUpgrade(source))
            model.explainHostUpgrade(source)
            #expect(model.hostUpgradeNotice?.text == Strings.hostUpgradeOwnershipUnknown)

            // The same record can now name a different lifetime. Even on Home
            // the prior informational feedback must not outlive that row.
            let replacement = TerminalSession(title: "Replacement", workingDirectory: "/tmp",
                                              harness: .shell, recordID: source.recordID)
            // Step-2 selection now exposes the connected catalogue's revision.
            // Deliver the new lifetime through that same local presentation
            // contract at a newer revision so the freshness guard accepts it.
            let latest = try #require(await fixture.facade.sessionCatalogue())
            model.applyCatalogue(SessionCatalogue(
                sessions: [replacement], retired: latest.retired,
                revision: try #require(latest.revision) + 1))
            #expect(model.hostUpgradeNotice == nil)
            model.explainHostUpgrade(source)
            #expect(model.hostUpgradeNotice?.text == Strings.hostUpgradeOwnershipUnknown)
            #expect(model.hostUpgradeNotice?.terminalID == source.id)
        }
    }

    @Test func retainedPreparedReservationIsVisibleAndReleasesOnlyItsOwnFence() async throws {
        try await withUpgradeFixture { fixture in
            let source = try await fixture.createSource()
            let recordID = try #require(source.recordID)
            try await fixture.activateTarget()
            let plan = try await fixture.coordinator.prepare(
                recordID: recordID, restoration: .shell(directory: "/tmp"))
            try await fixture.directory.reserveUpgrade(plan)
            let model = fixture.model()
            #expect(model.sessions.isEmpty)

            await model.refreshHostUpgradeDiagnostics()
            let retained = try #require(model.hostRetainedUpgrades.first {
                $0.operationID == plan.id
            })
            #expect(retained.recordID == recordID)
            #expect(retained.terminalID == source.id)
            #expect(retained.phase == .prepared)
            #expect(retained.canRelease)

            // The same record cannot own a second operation while the prepared
            // reservation is retained; this is the guard ordinary recovery hits.
            let second = try await fixture.coordinator.prepare(
                recordID: recordID, restoration: .shell(directory: "/tmp"))
            await #expect(throws: HostLifecycleIssue.wrongOwner) {
                try await fixture.directory.reserveUpgrade(second)
            }

            await model.releaseRetainedHostUpgrade(plan.id)

            #expect(model.hostRetainedUpgrades.isEmpty)
            #expect(try await fixture.directory.upgrade(plan.id)?.phase == .cancelled)
            #expect(await fixture.sourcePeer.endCallCount == 0)
            // The exact pre-effect release clears the ownership fence without
            // ending, starting or moving the terminal.
            try await fixture.directory.reserveUpgrade(second)
            #expect(try await fixture.directory.upgrade(second.id)?.phase == .prepared)
            let live = await fixture.sourceHost.sessions()
            #expect(live.first { $0.id == source.id }?.process.isLive == true)
        }
    }

    @Test func retainedOperationThatAdvancedStaysFenced() async throws {
        try await withUpgradeFixture { fixture in
            let source = try await fixture.createSource()
            let recordID = try #require(source.recordID)
            try await fixture.activateTarget()
            let plan = try await fixture.coordinator.prepare(
                recordID: recordID, restoration: .shell(directory: "/tmp"))
            try await fixture.directory.reserveUpgrade(plan)
            let model = fixture.model()
            await model.refreshHostUpgradeDiagnostics()
            #expect(model.hostRetainedUpgrades.first {
                $0.operationID == plan.id
            }?.canRelease == true)

            // Another executor advances the exact operation after the UI read.
            // Releasing must use the existing CAS and leave the later phase
            // untouched instead of broadening cancellation.
            try await fixture.directory.advance(
                HostUpgradeStatus(id: plan.id, phase: .endingSource,
                                  source: plan.route.current, target: nil, issue: nil),
                expected: .prepared)

            await model.releaseRetainedHostUpgrade(plan.id)

            #expect(model.hostRetainedUpgradeProblem == Strings.hostRetainedUpgradeNotPreEffect)
            #expect(model.hostRetainedUpgrades.first {
                $0.operationID == plan.id
            }?.phase == .endingSource)
            #expect(model.hostRetainedUpgrades.first {
                $0.operationID == plan.id
            }?.canRelease == false)
            #expect(try await fixture.directory.upgrade(plan.id)?.phase == .endingSource)
            #expect(await fixture.sourcePeer.endCallCount == 0)
        }
    }

    @Test func unavailableUpgradeOwnerIsNotMisreportedAsOldCapability() async {
        let terminal = retainedConversation()
        let host = RecordingRuntimeHost(info: conversationRuntime(revision: 1),
                                        ownerInfo: nil, rows: [terminal])
        let model = AppModel(host: host, isDemo: false)
        model.apply([terminal])
        await model.reviewHostUpgrade(terminal)
        #expect(model.hostUpgradeProblem == Strings.hostLifecycleIssue(.unavailable))
        #expect(model.hostUpgradePresentation == nil)
        #expect(await host.terminateCalls == 0)
    }

    @Test(arguments: [nil, 0, 2] as [Int?])
    func nativeUpgradeRefusesOldOwnerBeforePreparing(revision: Int?) async {
        let terminal = retainedConversation()
        let host = RecordingRuntimeHost(info: conversationRuntime(revision: 1),
            ownerInfo: conversationRuntime(revision: revision), rows: [terminal])
        let model = AppModel(host: host, isDemo: false)
        model.apply([terminal])
        await model.reviewHostUpgrade(terminal)
        #expect(model.hostUpgradeProblem == Strings.hostUpgradeSurfaceCapabilityMissing)
        #expect(model.hostUpgradePresentation == nil)
        #expect(await host.terminateCalls == 0)
    }

    @Test func nativeRecoveryPreflightsBeforeHistoryReview() async {
        let terminal = retainedConversation()
        let host = RecordingRuntimeHost(info: conversationRuntime(revision: 1),
            ownerInfo: conversationRuntime(revision: nil), rows: [terminal])
        let model = AppModel(host: host, isDemo: false)
        model.apply([terminal])
        let flow = RecoveryFormModel(
            propose: { _, _ in
                Issue.record("Unsupported owner must refuse before history/provider lookup")
                throw HostLifecycleIssue.recoveryUnavailable
            }, preflight: { try await model.preflightRecovery(terminal) },
            recover: { _, _, _ in Issue.record("Unsupported owner must not recover") })
        let target = OpenCodeResumeContext(sessionID: HarnessSessionID("ses_explicit"),
            launch: .init(workingDirectory: "/tmp", home: "/tmp"))
        await flow.restore(target: target, configuration: nil)
        #expect(flow.problem == Strings.hostLifecycleIssue(.unsupported))
        #expect(!flow.busy)
        #expect(flow.proposal == nil)
    }

    @Test(arguments: [nil, 0, 2] as [Int?])
    func nativeUpgradeRefusesOldReceiverBeforePreparing(revision: Int?) async {
        let terminal = retainedConversation()
        let host = RecordingRuntimeHost(info: conversationRuntime(revision: revision),
            ownerInfo: conversationRuntime(revision: 1), rows: [terminal])
        let model = AppModel(host: host, isDemo: false)
        model.apply([terminal])
        await model.reviewHostUpgrade(terminal)
        #expect(model.hostUpgradeProblem == Strings.hostUpgradeSurfaceTargetUnavailable)
        #expect(model.hostUpgradePresentation == nil)
        #expect(await host.terminateCalls == 0)
    }

    @Test func recoveryRefusesChangedRecordRouteBeforeReview() async {
        let source = retainedConversation()
        var replacement = retainedConversation()
        replacement.recordID = source.recordID
        let host = RecordingRuntimeHost(info: conversationRuntime(revision: 1), rows: [replacement])
        let model = AppModel(host: host, isDemo: false)
        model.apply([replacement])
        var rejection: (any Error)?
        do { try await model.preflightRecovery(source) } catch { rejection = error }
        #expect((rejection as? TerminalHostError) == .launchFailed(HostLifecycleIssue.staleReview.rawValue))
        #expect(model.session(replacement.id)?.recordID == source.recordID)
        #expect(await host.recoverCalls == 0)
    }

    @Test func recoveryKeepsExplicitTargetAndConfigurationInsteadOfSavedSelection() async {
        let explicit = OpenCodeResumeContext(sessionID: HarnessSessionID("ses_explicit"),
            launch: .init(workingDirectory: "/explicit", home: "/private-home"),
            evidence: .explicitSelection)
        let configuration = OpenCodeConfigurationReference(name: "Chosen", path: "/private/chosen.json")
        var received: OpenCodeResumeContext?
        let flow = RecoveryFormModel(resolve: { target, _ in target }, recover: { target, config, fresh in
            received = target
            #expect(config == configuration)
            #expect(!fresh)
        })
        await flow.restore(target: explicit, configuration: configuration)
        #expect(received?.sessionID == HarnessSessionID("ses_explicit"))
        #expect(received?.launch.workingDirectory == "/explicit")
        #expect(received?.configuration == configuration)
        #expect(flow.problem == nil)
    }

    @Test func savedNativeTabsDoNotRequireInventedHarnessTarget() async {
        var recovered = false
        let flow = RecoveryFormModel(propose: { _, _ in
            Issue.record("Saved tabs are reviewed by the owning Host, not a synthetic selected ID")
            throw HostLifecycleIssue.recoveryUnavailable
        }, recover: { target, _, fresh in
            recovered = true
            #expect(target == nil)
            #expect(!fresh)
        })
        await flow.restore(target: nil, configuration: nil)
        #expect(recovered)
        #expect(flow.problem == nil)
    }

    @Test func recoverySurfacesLifecycleAndTransportFailures() {
        let issues: [HostLifecycleIssue] = [.wrongOwner, .staleReview, .incompatibleSchema,
                                          .sourceEndUnconfirmed, .cleanupIncomplete, .unavailable]
        for issue in issues {
            #expect(RecoveryFormModel.message(for: TerminalHostError.launchFailed(issue.rawValue))
                    == Strings.hostLifecycleIssue(issue))
            #expect(RecoveryFormModel.message(for: issue) == Strings.hostLifecycleIssue(issue))
        }
        #expect(RecoveryFormModel.message(for: TerminalHostError.notRunning)
                == Strings.hostLifecycleIssue(.unavailable))
    }

    @Test func upgradeProgressDoesNotInventUnconfirmedFailure() {
        #expect(Strings.hostUpgradePhase(.prepared) != Strings.hostLifecycleIssue(.targetOutcomeUnknown))
        #expect(Strings.hostUpgradePhase(.sourceEnded) != Strings.hostUpgradePhase(.endingSource))
        #expect(Strings.hostUpgradePhase(.startingTarget) != Strings.hostUpgradePhase(.committed))
    }

    @Test func sessionStatusUsesOwnerRatherThanNewWorkStatusRevision() async {
        let source = retainedConversation()
        let info = HostRuntimeInfo(buildIdentity: RuntimeBuildIdentity(
            version: "new", build: "1", statusRevision: RuntimeBuildIdentity.currentStatusRevision))
        let model = AppModel(host: RecordingRuntimeHost(info: info), isDemo: false)
        await model.refreshRuntimeInfo()
        model.apply([source])
        #expect(model.sessionHostStatusLimitation(source) == Strings.hostLifecycleIssue(.unavailable))
        model.terminalRuntimeInfo[source.id] = HostRuntimeInfo(buildIdentity: RuntimeBuildIdentity(
            version: "old", build: "1", statusRevision: 3))
        #expect(model.sessionHostStatusLimitation(source) == Strings.hostStatusDetailLimitation(statusRevision: 3))
    }

    @Test func deferredRetirementDoesNotPresentAHealthyCheck() throws {
        let model = AppModel(host: RecordingRuntimeHost(info: nil), isDemo: false)
        let key = try HostBuildKey(rawValue: String(repeating: "e", count: 64))
        model.hostReconciliationReport = HostLifecycleReconciliation(
            update: nil, retirements: [.deferred(key, .sourceEndUnconfirmed)], issues: [])
        #expect(!model.hostRuntimeSettings.lastCheckHealthy)
        #expect(model.hostRuntimeSettings.deferredRetirements.first?.1 == .sourceEndUnconfirmed)
    }

    @Test func desktopOnlyReleaseShowsNoHostUpdate() async throws {
        _ = NSApplication.shared
        let hostKey = try HostBuildKey(rawValue: String(repeating: "a", count: 64))
        let hostBuild = HostBuildIdentity(key: hostKey, inputsSchema: 1)
        let appIdentity = RuntimeBuildIdentity(
            version: "1.1.0",
            build: "200",
            sourceRevision: String(repeating: "c", count: 40),
            hostBuild: hostBuild
        )
        let hostIdentity = RuntimeBuildIdentity(
            version: "1.0.0",
            build: "100",
            sourceRevision: String(repeating: "b", count: 40),
            hostBuild: hostBuild
        )
        let runtimeInfo = HostRuntimeInfo(
            buildIdentity: hostIdentity,
            openCodeLaunchRevision: 5,
            openCodeTabAttentionRevision: 1,
            openCodeNativeTabsRevision: 1,
            openCodeSharedServiceRevision: 1,
            repositoryRevision: 1,
            worktreeRevision: 1,
            hostLifecycleRevision: 1,
            recordTransferRevision: 1,
            maintenanceRevision: 1
        )
        let model = AppModel(
            host: DesktopOnlyUpdateHost(runtimeInfo: runtimeInfo),
            isDemo: false,
            captureBuildIdentity: { appIdentity }
        )

        await model.refreshRuntimeInfo()

        #expect(model.hostRuntimeInfo == runtimeInfo)
        #expect(model.hostBuildDiffersFromApp == false)
    }

    @Test func settingsListsActiveAndDrainingOwners() async throws {
        _ = NSApplication.shared
        let fixture = try await RuntimeDirectoryFixture()
        defer { fixture.close() }
        let model = AppModel(host: fixture.facade, isDemo: false,
                             captureBuildIdentity: { Self.appIdentity })

        await model.refreshHostRuntimes()

        let settings = model.hostRuntimeSettings
        #expect(settings.selected?.runtime.key == fixture.activeKey)
        #expect(settings.active.map(\.runtime.key) == [fixture.activeKey])
        #expect(settings.draining.map(\.runtime.key) == [fixture.drainingKey])
        #expect(settings.active.first?.liveCount == 1)
        #expect(settings.draining.first?.liveCount == 1)
        #expect(settings.active.first?.problem == nil)
        #expect(settings.draining.first?.problem == nil)
    }

    @Test func unrelatedUnavailableOwnerKeepsSelectedCapabilities() async throws {
        _ = NSApplication.shared
        let fixture = try await RuntimeDirectoryFixture(drainingProblem: "Draining Host unavailable")
        defer { fixture.close() }
        let model = AppModel(host: fixture.facade, isDemo: false,
                             captureBuildIdentity: { Self.appIdentity })
        model.apply(await fixture.facade.sessions())

        await model.refreshHostRuntimes()
        await model.refreshRuntimeInfo(for: fixture.activeTerminalID)

        #expect(model.hostRuntimeSettings.draining.first?.problem == "Draining Host unavailable")
        #expect(model.hostRuntimeSettings.selected?.runtime.key == fixture.activeKey)
        #expect(model.terminalRuntimeInfo[fixture.activeTerminalID]?.supportsRecordTransfer == true)
        #expect(model.hostRuntimeSettings.newWorkProblem == nil)
    }

    @Test func selectedTerminalCapabilitiesComeFromItsOwnRuntimeInfo() async throws {
        _ = NSApplication.shared
        let fixture = try await RuntimeDirectoryFixture(drainingSupportsTransfer: false)
        defer { fixture.close() }
        let model = AppModel(host: fixture.facade, isDemo: false,
                             captureBuildIdentity: { Self.appIdentity })
        // Use the row the owner actually publishes. A synthetic row with the
        // same ID but a different record identity would be replaced by the
        // authoritative catalogue during review and read as a changed source.
        let draining = fixture.drainingSession
        model.apply([draining])

        await model.reviewHostUpgrade(draining)

        #expect(model.hostRuntimeSettings.selected?.runtime.key == fixture.activeKey)
        #expect(model.terminalRuntimeInfo[draining.id]?.hostID == fixture.drainingInfo.hostID)
        #expect(model.terminalRuntimeInfo[draining.id]?.supportsRecordTransfer == false)
        #expect(model.hostUpgradeProblem == Strings.hostUpgradeCapabilityMissing)
        #expect(model.hostUpgradePresentation == nil)
    }

    @Test func conversationCapabilitiesResolveThroughTheActualDrainingOwner() async throws {
        let fixture = try await RuntimeDirectoryFixture(activeSurfaceRevision: nil, drainingSurfaceRevision: 1)
        defer { fixture.close() }
        let model = AppModel(host: fixture.facade, isDemo: false)
        model.apply(await fixture.facade.sessions())
        model.route = .session(fixture.drainingTerminalID)
        await model.refreshRuntimeInfo()

        #expect(model.hostRuntimeInfo?.supportsSurfaceLifecycle == false)
        #expect(model.terminalRuntimeInfo[fixture.drainingTerminalID]?.hostID == fixture.drainingInfo.hostID)
        #expect(model.terminalRuntimeInfo[fixture.drainingTerminalID]?.supportsSurfaceLifecycle == true)
        model.route = .session(fixture.activeTerminalID)
        await model.refreshRuntimeInfo()
        #expect(model.terminalRuntimeInfo[fixture.activeTerminalID]?.supportsSurfaceLifecycle == false)
    }

    @Test(arguments: [nil, 0, 2] as [Int?], [false, true])
    func conversationRecoveryRefusesEitherUnadvertisingParticipant(revision: Int?, targetRefuses: Bool) async throws {
        let supported = conversationRuntime(revision: 1)
        let unsupported = conversationRuntime(revision: revision)
        let terminal = retainedConversation()
        let host = RecordingRuntimeHost(info: targetRefuses ? unsupported : supported,
            ownerInfo: targetRefuses ? supported : unsupported, rows: [terminal])
        let model = AppModel(host: host, isDemo: false)
        model.apply([terminal])

        var rejection: (any Error)?
        do { try await model.recover(terminal, configuration: nil, target: nil) }
        catch { rejection = error }
        #expect((rejection as? TerminalHostError) == .launchFailed(HostLifecycleIssue.unsupported.rawValue))
        #expect(await host.recoverCalls == 0)
        #expect(await host.terminateCalls == 0)
        #expect(model.session(terminal.id) == terminal)
        #expect(model.recoveringRecords.isEmpty)
    }

    @Test(arguments: [false, true])
    func conversationRecoveryRefusesUnavailableParticipant(targetUnavailable: Bool) async throws {
        let supported = conversationRuntime(revision: 1)
        let terminal = retainedConversation()
        let host = RecordingRuntimeHost(info: targetUnavailable ? nil : supported,
            ownerInfo: targetUnavailable ? supported : nil, rows: [terminal])
        let model = AppModel(host: host, isDemo: false)
        model.apply([terminal])

        var rejection: (any Error)?
        do { try await model.recover(terminal, configuration: nil, target: nil) }
        catch { rejection = error }
        #expect((rejection as? TerminalHostError) == .launchFailed(HostLifecycleIssue.unavailable.rawValue))
        #expect(await host.recoverCalls == 0)
        #expect(await host.terminateCalls == 0)
    }

    @Test func conversationRecoveryDispatchPreservesProcesslessIdentity() async throws {
        let terminal = retainedConversation()
        let host = RecordingRuntimeHost(info: conversationRuntime(revision: 1), rows: [terminal])
        let model = AppModel(host: host, isDemo: false)
        model.apply([terminal])
        do { try await model.recover(terminal, configuration: nil, target: nil) }
        catch { #expect((error as? TerminalHostError) == .notRunning) }
        #expect(await host.recoverCalls == 1)
        #expect(await host.terminateCalls == 0)
        #expect(model.session(terminal.id)?.surface == .conversation)
        #expect(model.session(terminal.id)?.recordID == terminal.recordID)
        #expect(model.session(terminal.id)?.openCodeConversationTabs == terminal.openCodeConversationTabs)
        #expect(model.session(terminal.id)?.openCodeConversationSelected == terminal.openCodeConversationSelected)
    }

    private func retainedConversation() -> TerminalSession {
        var terminal = TerminalSession(title: "Retained GUI", workingDirectory: "/tmp",
            harness: .opencode, process: .exited(code: 0), recordID: SessionRecordID())
        terminal.surface = .conversation
        terminal.openCodeConversationTabs = [HarnessSessionID("session-a"), HarnessSessionID("session-b")]
        terminal.openCodeConversationSelected = HarnessSessionID("session-b")
        terminal.retentionReason = .interrupted
        return terminal
    }

    private func conversationRuntime(revision: Int?) -> HostRuntimeInfo {
        HostRuntimeInfo(buildIdentity: nil, hostID: UUID(), generation: UUID(),
            openCodeLaunchRevision: 5, openCodeConversationRevision: 1,
            hostLifecycleRevision: 1, recordTransferRevision: 1, surfaceLifecycleRevision: revision)
    }

    @Test func settingsPresentationKeepsPersistedPartialUpdateAcrossRestart() async throws {
        _ = NSApplication.shared
        let target = try HostBuildKey(rawValue: String(repeating: "f", count: 64))
        let unresolved = HostUpdateIssue(owner: nil, build: target, terminal: nil,
                                         issue: .unavailable)
        let partial = HostUpdateResult(
            reviewID: UUID(), target: target, ended: [], retired: [],
            targetActivated: false, unresolved: [unresolved])
        let explicit = HostUpdateResult(
            reviewID: UUID(), target: target, ended: [], retired: [],
            targetActivated: true, unresolved: [])
        let model = AppModel(
            host: DemoTerminalHost(seedDirectory: URL(fileURLWithPath: "/tmp")),
            isDemo: true,
            captureBuildIdentity: { Self.appIdentity })

        // A live explicit result wins over a durable report and is not cleared by
        // a null report.
        model.hostUpdateResult = explicit
        model.hostReconciliationReport = HostLifecycleReconciliation(
            update: partial, retirements: [], issues: [])
        #expect(model.hostRuntimeSettings.update == explicit)
        model.hostReconciliationReport = HostLifecycleReconciliation(
            update: nil, retirements: [], issues: [])
        #expect(model.hostRuntimeSettings.update == explicit)

        // A fresh model after restart has only the durable reconciliation report.
        model.hostUpdateResult = nil
        model.hostReconciliationReport = HostLifecycleReconciliation(
            update: partial, retirements: [], issues: [])
        #expect(model.hostRuntimeSettings.update == partial)
        #expect(model.hostRuntimeSettings.update?.targetActivated == false)
        #expect(model.hostRuntimeSettings.update?.unresolved == [unresolved])
    }

    @Test func unsupportedRecoveryIsExplainedBeforeEnd() async throws {
        _ = NSApplication.shared
        let fixture = try await RuntimeDirectoryFixture(drainingSupportsTransfer: true)
        defer { fixture.close() }
        let host = RecordingRuntimeHost(info: fixture.drainingInfo)
        let model = AppModel(host: host, isDemo: false,
                             captureBuildIdentity: { Self.appIdentity })
        let codex = TerminalSession(
            id: TerminalSessionID(), title: "Codex task", workingDirectory: "/tmp",
            harness: .codexCLI, process: .running,
            createdAt: Date(timeIntervalSince1970: 2), recordID: SessionRecordID(),
            metadata: SessionMetadata(group: .directory(path: "/tmp"), pinned: false))
        model.apply([codex])

        await model.reviewHostUpgrade(codex)

        #expect(model.hostUpgradeProblem == Strings.hostUpgradeConversationUnavailable)
        let alternatives = model.hostUpgradeAlternatives
        #expect(alternatives.contains(.shell(directory: "/tmp")))
        #expect(alternatives.contains {
            if case .freshHarness(.codexCLI, "/tmp", nil) = $0 { return true }
            return false
        })
        #expect(await host.terminateCalls == 0)
    }

    @Test func openCodeTargetCorrectionIsExplainedBeforeEnd() async throws {
        _ = NSApplication.shared
        let hostKey = try HostBuildKey(rawValue: String(repeating: "d", count: 64))
        let info = HostRuntimeInfo(
            buildIdentity: RuntimeBuildIdentity(
                version: "1.0", build: "1",
                hostBuild: HostBuildIdentity(key: hostKey, inputsSchema: 1)),
            openCodeLaunchRevision: 5, openCodeTabAttentionRevision: 1,
            openCodeNativeTabsRevision: 1, openCodeSharedServiceRevision: 1,
            repositoryRevision: 1, worktreeRevision: 1,
            hostLifecycleRevision: 1, recordTransferRevision: 1,
            maintenanceRevision: 1)
        let host = RecordingRuntimeHost(info: info)
        let model = AppModel(host: host, isDemo: false,
                             captureBuildIdentity: { Self.appIdentity })
        let openCode = TerminalSession(
            id: TerminalSessionID(), title: "OpenCode task", workingDirectory: "/tmp",
            harness: .opencode, process: .running,
            createdAt: Date(timeIntervalSince1970: 3), recordID: SessionRecordID(),
            metadata: SessionMetadata(group: .directory(path: "/tmp"), pinned: false))
        model.apply([openCode])

        await model.reviewHostUpgrade(openCode)

        #expect(model.hostUpgradeProblem == Strings.hostUpgradeOpenCodeTargetUnavailable)
        let alternatives = model.hostUpgradeAlternatives
        #expect(alternatives.contains(
            .freshHarness(.opencode, directory: "/tmp", configuration: nil)))
        #expect(alternatives.contains(.shell(directory: "/tmp")))
        #expect(await host.terminateCalls == 0)
    }

    @Test(arguments: [HarnessKind.claudeCode, HarnessKind.codexCLI])
    func legacyHostRejectsFreshOriginalHarnessBeforeRecover(harness: HarnessKind) async throws {
        _ = NSApplication.shared
        let recordID = SessionRecordID()
        var terminal = TerminalSession(
            id: TerminalSessionID(), title: "Retained \(harness.rawValue)",
            workingDirectory: "/tmp", harness: harness, process: .exited(code: 0),
            createdAt: Date(timeIntervalSince1970: 10), recordID: recordID,
            metadata: SessionMetadata(group: .directory(path: "/tmp"), pinned: false))
        terminal.recoveryHarness = harness
        // An old legacy Host advertises neither lifecycle nor record transfer.
        let host = RecordingRuntimeHost(info: HostRuntimeInfo(buildIdentity: nil),
                                        rows: [terminal])
        let model = AppModel(host: host, isDemo: false,
                             captureBuildIdentity: { Self.appIdentity })
        model.apply([terminal])

        var rejection: (any Error)?
        do {
            try await model.recover(terminal, configuration: nil, target: nil,
                                    newConversation: true)
        } catch {
            rejection = error
        }

        let error = try #require(rejection)
        #expect(await host.recoverCalls == 0)
        #expect(model.sessions.map(\.id) == [terminal.id])
        #expect(RecoveryFormModel.message(for: error)
                == Strings.hostLifecycleIssue(.unsupported))
    }

    @Test func legacyHostStillAllowsExplicitTargetAndCapableFreshHarness() async throws {
        _ = NSApplication.shared
        let explicitTarget = OpenCodeResumeContext(
            sessionID: HarnessSessionID("ses-fresh"),
            launch: .init(workingDirectory: "/tmp", home: "/tmp"),
            evidence: .explicitSelection)
        let openCode = TerminalSession(
            id: TerminalSessionID(), title: "OpenCode", workingDirectory: "/tmp",
            harness: .opencode, process: .exited(code: 0),
            createdAt: Date(timeIntervalSince1970: 11), recordID: SessionRecordID(),
            metadata: SessionMetadata(group: .directory(path: "/tmp"), pinned: false))
        let legacy = RecordingRuntimeHost(info: HostRuntimeInfo(buildIdentity: nil),
                                          rows: [openCode])
        let legacyModel = AppModel(host: legacy, isDemo: false,
                                   captureBuildIdentity: { Self.appIdentity })
        legacyModel.apply([openCode])

        await #expect(throws: (any Error).self) {
            try await legacyModel.recover(openCode, configuration: nil,
                                          target: explicitTarget, newConversation: true)
        }
        #expect(await legacy.recoverCalls == 1)

        let shell = TerminalSession(
            id: TerminalSessionID(), title: "Shell", workingDirectory: "/tmp",
            harness: .shell, process: .exited(code: 0),
            createdAt: Date(timeIntervalSince1970: 12), recordID: SessionRecordID(),
            metadata: SessionMetadata(group: .directory(path: "/tmp"), pinned: false))
        let legacyShell = RecordingRuntimeHost(info: HostRuntimeInfo(buildIdentity: nil),
                                               rows: [shell])
        let shellModel = AppModel(host: legacyShell, isDemo: false,
                                  captureBuildIdentity: { Self.appIdentity })
        shellModel.apply([shell])
        await #expect(throws: (any Error).self) {
            try await shellModel.recover(shell, configuration: nil, target: nil)
        }
        #expect(await legacyShell.recoverCalls == 1)

        var codex = TerminalSession(
            id: TerminalSessionID(), title: "Codex", workingDirectory: "/tmp",
            harness: .codexCLI, process: .exited(code: 0),
            createdAt: Date(timeIntervalSince1970: 13), recordID: SessionRecordID(),
            metadata: SessionMetadata(group: .directory(path: "/tmp"), pinned: false))
        codex.recoveryHarness = .codexCLI
        let capableInfo = HostRuntimeInfo(
            buildIdentity: nil, hostLifecycleRevision: 1, recordTransferRevision: 1)
        let capable = RecordingRuntimeHost(info: capableInfo, rows: [codex])
        let capableModel = AppModel(host: capable, isDemo: false,
                                    captureBuildIdentity: { Self.appIdentity })
        capableModel.apply([codex])
        await #expect(throws: (any Error).self) {
            try await capableModel.recover(codex, configuration: nil, target: nil,
                                           newConversation: true)
        }
        #expect(await capable.recoverCalls == 1)
    }

    /// The coordinator's fresh-harness preflight must use the injected lookup, so
    /// a controlled private fixture decides whether the harness exists. This
    /// regression fails if preflight still consults the process login
    /// environment instead.
    @Test func freshHarnessPreflightConsultsInjectedLookup() async throws {
        _ = NSApplication.shared
        let lookupRoot = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("mh-lookup-" + String(UUID().uuidString.prefix(8)),
                                    isDirectory: true)
        try FileManager.default.createDirectory(at: lookupRoot, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: lookupRoot) }
        let privateExecutable = lookupRoot.appendingPathComponent("codex-fixture")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: privateExecutable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700],
                                              ofItemAtPath: privateExecutable.path)
        // Deliberately unresolvable: the global login environment has no such
        // private path, so only the injected lookup can authorize this recovery.
        let lookup = HarnessLookupRecorder(resolved: privateExecutable)

        try await withUpgradeFixture(fakeHarness: .codexCLI, harnessLookup: lookup) { fixture in
            let harness = HarnessKind.codexCLI
            let source = try await fixture.createSource(harness: harness)
            let recordID = try #require(source.recordID)
            try await fixture.sourceHost.terminate(source.id)
            try await fixture.activateTarget()
            try await fixture.retireSource()
            let model = fixture.model()
            model.apply(await fixture.facade.sessions())
            let visible = try #require(model.sessions.first { $0.recordID == recordID })

            try await model.recover(visible, configuration: nil, target: nil,
                                    newConversation: true)

            #expect(lookup.snapshot().contains { $0.0 == harness && $0.1 == visible.workingDirectory },
                    "fresh-harness preflight did not consult the injected lookup")
            let restored = try #require(model.sessions.first { $0.recordID == recordID })
            #expect(restored.harness == harness)
            #expect(restored.process.isLive)
            try await fixture.facade.terminate(restored.id)
        }
    }

    /// The original attempt was owned by a now-retired managed source. Its
    /// record is still durable and ended, and the current active receiver
    /// advertises the lifecycle/transfer contract. A fresh Codex recovery must be
    /// authorized by the receiver's own runtime info and land on the active Host;
    /// the retired source is never reconnected or started again.
    ///
    /// The fixture injects a controlled private harness lookup, so this test does
    /// not depend on a globally installed provider; the fixture still launches
    /// its own private fake harness, so no provider conversation is started.
    @Test func retiredOriginalHarnessRecoversFreshOnCapableActiveHost() async throws {
        _ = NSApplication.shared
        let lookupRoot = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("mh-lookup-" + String(UUID().uuidString.prefix(8)),
                                    isDirectory: true)
        try FileManager.default.createDirectory(at: lookupRoot, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: lookupRoot) }
        let privateExecutable = lookupRoot.appendingPathComponent("codex-fixture")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: privateExecutable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700],
                                              ofItemAtPath: privateExecutable.path)
        let lookup = HarnessLookupRecorder(resolved: privateExecutable)
        try await withUpgradeFixture(fakeHarness: .codexCLI, harnessLookup: lookup) { fixture in
            let harness = HarnessKind.codexCLI
            let source = try await fixture.createSource(harness: harness)
            let recordID = try #require(source.recordID)
            try await fixture.sourceHost.terminate(source.id)
            try await fixture.activateTarget()
            try await fixture.retireSource()
            let model = fixture.model()
            model.apply(await fixture.facade.sessions())
            let visible = try #require(model.sessions.first { $0.recordID == recordID })
            #expect(visible.harness == harness)
            #expect(visible.process.isLive == false)
            let sourceConnectsBefore = fixture.sourceConnectCount

            try await model.recover(visible, configuration: nil, target: nil,
                                    newConversation: true)

            #expect(fixture.sourceConnectCount == sourceConnectsBefore,
                    "a retired source must not be reconnected")
            #expect(await fixture.sourcePeer.endCallCount == 0)
            let restored = try #require(model.sessions.first { $0.recordID == recordID })
            #expect(restored.id != source.id)
            #expect(restored.harness == harness)
            #expect(restored.harness != .opencode)
            #expect(restored.process.isLive)
            #expect(await fixture.targetPeer.importCallCount == 1)
            let targetSessions = await fixture.targetHost.sessions()
            #expect(targetSessions.count == 1)
            #expect(targetSessions.first?.id == restored.id)
            #expect(targetSessions.first?.recordID == recordID)
            // The replacement is fixture-owned; end it before teardown.
            try await fixture.facade.terminate(restored.id)
        }
    }

    /// A receiver with no runtime info cannot prove the lifecycle/transfer
    /// contract. A fresh original-harness request must be refused before any
    /// peer recovery, and the typed reason is unavailability, not unsupported.
    @Test(arguments: [HarnessKind.claudeCode, HarnessKind.codexCLI])
    func unavailableReceiverRejectsFreshOriginalHarness(harness: HarnessKind) async throws {
        _ = NSApplication.shared
        let recordID = SessionRecordID()
        var terminal = TerminalSession(
            id: TerminalSessionID(), title: "Retained \(harness.rawValue)",
            workingDirectory: "/tmp", harness: harness, process: .exited(code: 0),
            createdAt: Date(timeIntervalSince1970: 10), recordID: recordID,
            metadata: SessionMetadata(group: .directory(path: "/tmp"), pinned: false))
        terminal.recoveryHarness = harness
        let host = RecordingRuntimeHost(info: nil, rows: [terminal])
        let model = AppModel(host: host, isDemo: false,
                             captureBuildIdentity: { Self.appIdentity })
        model.apply([terminal])

        var rejection: (any Error)?
        do {
            try await model.recover(terminal, configuration: nil, target: nil,
                                    newConversation: true)
        } catch {
            rejection = error
        }

        let error = try #require(rejection)
        #expect(await host.recoverCalls == 0)
        #expect(model.sessions.map(\.id) == [terminal.id])
        guard case TerminalHostError.launchFailed(let reason) = error else {
            Issue.record("unexpected rejection: \(error)")
            return
        }
        #expect(reason == HostLifecycleIssue.unavailable.rawValue)
        #expect(RecoveryFormModel.message(for: error)
                == Strings.hostLifecycleIssue(.unavailable))
    }

    @Test func legacyFirstAdoptionWaitingKeepsOriginalSourceEndpoint() async throws {
        _ = NSApplication.shared
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("mh-adopt-" + String(UUID().uuidString.prefix(8)),
                                    isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let legacyBase = root.appendingPathComponent("LegacyRuntime")
        let legacyCatalogue = root.appendingPathComponent("LegacyCatalogue")
        try FileManager.default.createDirectory(at: legacyBase, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: legacyCatalogue, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let paths = try HostServicePaths(namespace: HostDeploymentNamespace.production,
                                         base: legacyBase)
        let ownership = try HostServiceOwnership(paths: paths)
        let directory = try HostDirectoryStore(directory: root.appendingPathComponent("Directory"))
        let controller = HostLifecycleController(
            directory: directory,
            adoption: LegacyHostAdoption(directory: directory,
                                         registrationEvidence: { .notRegistered }),
            legacyPaths: paths, legacyCatalogue: legacyCatalogue,
            baseDirectory: root, targetProvider: { throw TerminalHostError.notRunning },
            legacyEnsure: {}, managedEnsure: { _, _ in })
        defer { withExtendedLifetime(ownership) {} }
        let model = AppModel(host: DesktopOnlyUpdateHost(runtimeInfo: nil), isDemo: false,
                             captureBuildIdentity: { Self.appIdentity },
                             hostLifecycle: controller)

        await model.refreshHostRuntimes()

        #expect(model.hostRuntimeSettings.adoption == .legacyWaiting(
            namespace: HostDeploymentNamespace.production,
            socket: paths.socket, catalogue: legacyCatalogue))
        #expect(model.hostRuntimeSettings.selected == nil)
        #expect(await controller.lastReconciliation() == nil)
    }

    @Test func selectionChangeReplacesLegacyEvidenceWithoutOpeningSettings() async throws {
        let fixture = try await CandidateActivationFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let model = AppModel(host: DesktopOnlyUpdateHost(runtimeInfo: nil), isDemo: false,
                             hostLifecycle: fixture.controller)
        await model.start()
        do {
            let initialDeadline = ContinuousClock.now + .seconds(2)
            while model.hostAdoptionPresentation == .unavailable, ContinuousClock.now < initialDeadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            guard case .legacyWaiting = model.hostAdoptionPresentation else {
                Issue.record("The initial legacy selection was not observed")
                try await model.prepareToQuit(ending: nil)
                return
            }
            #expect(try await fixture.controller.adoptLegacyAfterSafeStop() == .adopted)
            try await fixture.activateSource()
            #expect(await fixture.controller.activateBundledCandidate() == .activated(fixture.targetKey))

            let adoptedDeadline = ContinuousClock.now + .seconds(2)
            while model.hostAdoptionPresentation != .adopted, ContinuousClock.now < adoptedDeadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(model.hostAdoptionPresentation == .adopted)
            #expect(model.hostUpgradeReceiverID == fixture.targetPeer.info.hostID)
        } catch {
            try await model.prepareToQuit(ending: nil)
            throw error
        }
        try await model.prepareToQuit(ending: nil)
    }

    @Test func normalConnectionActivatesNewerCandidateAndKeepsOldRoutesUsable() async throws {
        _ = NSApplication.shared
        let fixture = try await CandidateActivationFixture()
        do {
            let facade = MultiplexedTerminalHost(
                directory: fixture.directory, catalogueBase: fixture.root,
                connect: { record in
                    if record.key == fixture.sourceKey { return fixture.sourcePeer }
                    if record.key == fixture.targetKey { return fixture.targetPeer }
                    throw TerminalHostError.notRunning
                })

            #expect(try await fixture.directory.legacyAdoption() == nil)
            #expect(try await fixture.controller.adoptLegacyAfterSafeStop() == .adopted)
            try await fixture.activateSource()
            let adoptionState = await fixture.controller.adoptionState()
            #expect(adoptionState == .adopted, "\(adoptionState)")
            try await BackgroundHostService.ensureRunning(using: fixture.controller)

            let snapshot = try await fixture.directory.snapshot()
            #expect(snapshot.active == fixture.targetKey)
            #expect(snapshot.runtimes.first { $0.key == fixture.sourceKey }?.phase == .draining)
            #expect(fixture.managedKeys == [fixture.targetKey])
            let targetGeneration = await fixture.targetPeer.runtimeInfo()?.generation
            let activeRevision = try await fixture.directory.snapshot().revision

            let created = try await facade.create(TerminalLaunchSpec(
                executable: "/bin/sleep", arguments: ["20"], workingDirectory: "/tmp",
                title: "new on target", harness: .shell))
            #expect(await fixture.targetPeer.createdIDs.contains(created.id))
            #expect(await fixture.sourcePeer.sessions().contains { $0.id == fixture.sourceTerminal.id })
            try await facade.sendInput([0x0a], to: fixture.sourceTerminal.id)
            #expect(await fixture.sourcePeer.inputCount == 1)

            // A desktop release that keeps the same Host key does not start or
            // prompt for the already-selected runtime.
            try await BackgroundHostService.ensureRunning(using: fixture.controller)
            #expect(try await fixture.directory.snapshot().active == fixture.targetKey)
            #expect(try await fixture.directory.snapshot().revision == activeRevision)
            #expect(await fixture.targetPeer.runtimeInfo()?.generation == targetGeneration)
            #expect(await facade.newWorkProblem() == nil)
        } catch {
            throw error
        }
    }

    @Test func failedCandidatePreservesActiveHostAndRequiresExplicitNewWorkChoice() async throws {
        _ = NSApplication.shared
        let fixture = try await CandidateActivationFixture(failManagedEnsure: true)
        let facade = MultiplexedTerminalHost(
            directory: fixture.directory, catalogueBase: fixture.root,
            connect: { record in
                if record.key == fixture.sourceKey { return fixture.sourcePeer }
                if record.key == fixture.targetKey { return fixture.targetPeer }
                throw TerminalHostError.notRunning
            })
        #expect(try await fixture.controller.adoptLegacyAfterSafeStop() == .adopted)
        try await fixture.activateSource()
        let model = AppModel(
            host: facade, isDemo: false,
            captureBuildIdentity: { HostUpgradePresentationTests.appIdentity },
            hostLifecycle: fixture.controller)

        await model.refreshHostRuntimes()

        #expect(try await fixture.directory.snapshot().active == fixture.sourceKey)
        #expect(try await fixture.directory.snapshot().runtimes
            .first { $0.key == fixture.targetKey }?.phase == .ready)
        let blocked = try #require(model.hostRuntimeSettings.newWorkProblem)
        #expect(!blocked.isEmpty)
        await #expect(throws: (any Error).self) {
            _ = try await facade.create(TerminalLaunchSpec(
                executable: "/bin/sleep", arguments: ["20"], workingDirectory: "/tmp",
                title: "blocked", harness: .shell))
        }
        #expect(await fixture.targetPeer.createdIDs.isEmpty)

        await model.acceptSelectedHostForNewWork()
        #expect(model.hostRuntimeSettings.newWorkProblem == nil)
        let created = try await facade.create(TerminalLaunchSpec(
            executable: "/bin/sleep", arguments: ["20"], workingDirectory: "/tmp",
            title: "after explicit choice", harness: .shell))
        #expect(await fixture.sourcePeer.createdIDs.contains(created.id))
        #expect(await fixture.targetPeer.createdIDs.isEmpty)
    }

    @Test func missingDistributionOrderRequiresExplicitCandidateChoice() async throws {
        _ = NSApplication.shared
        let fixture = try await CandidateActivationFixture(distributionOrder: nil)
        let facade = MultiplexedTerminalHost(
            directory: fixture.directory, catalogueBase: fixture.root,
            connect: { record in
                if record.key == fixture.sourceKey { return fixture.sourcePeer }
                if record.key == fixture.targetKey { return fixture.targetPeer }
                throw TerminalHostError.notRunning
            })
        #expect(try await fixture.controller.adoptLegacyAfterSafeStop() == .adopted)
        try await fixture.activateSource()
        let model = AppModel(
            host: facade, isDemo: false,
            captureBuildIdentity: { HostUpgradePresentationTests.appIdentity },
            hostLifecycle: fixture.controller)

        await model.refreshHostRuntimes()

        #expect(try await fixture.directory.snapshot().active == fixture.sourceKey)
        #expect(model.hostRuntimeSettings.candidates.map(\.runtime.key) == [fixture.targetKey])
        #expect(model.hostRuntimeSettings.newWorkProblem != nil)

        await model.activateCurrentHostCandidate()

        #expect(try await fixture.directory.snapshot().active == fixture.targetKey)
        #expect(model.hostRuntimeSettings.newWorkProblem == nil)
        #expect(fixture.managedKeys == [fixture.targetKey])
    }

    @Test func exactSourceTargetAndRestorationAreShownBeforeEnding() async throws {
        try await withUpgradeFixture { fixture in
            let source = try await fixture.createSource(
                directory: "/tmp",
                metadata: SessionMetadata(group: .directory(path: "/tmp"),
                                          customName: "Keep me", pinned: true))
            try await fixture.activateTarget()
            let model = fixture.model()
            model.apply(await fixture.facade.sessions())
            model.open(source.id)

            await model.reviewHostUpgrade(source)

            let review = try #require(model.hostUpgradeReview)
            #expect(review.plan.route.current.terminalID == source.id)
            #expect(review.plan.target == fixture.targetKey)
            #expect(review.plan.context.restoration == .shell(directory: "/tmp"))
            #expect(review.plan.context.metadata.customName == "Keep me")
            #expect(review.plan.context.metadata.pinned == true)
            #expect(review.source.displayName == "Keep me")
            let liveSource = await fixture.sourceHost.sessions()
            #expect(liveSource.first { $0.id == source.id }?.process.isLive == true)
            #expect(await fixture.targetHost.sessions().isEmpty)
        }
    }

    @Test func cancelBeforeSourceEndKeepsOriginalTerminal() async throws {
        try await withUpgradeFixture { fixture in
            let source = try await fixture.createSource()
            try await fixture.activateTarget()
            let model = fixture.model()
            model.apply(await fixture.facade.sessions())
            await model.reviewHostUpgrade(source)
            let review = try #require(model.hostUpgradeReview)

            await model.cancelHostUpgrade()

            // A preflight review has no durable reservation yet. Cancelling it is a
            // local dismissal: no source end, replacement or cancelled journal row.
            #expect(model.hostUpgradePresentation == nil)
            #expect(model.hostUpgradeProblem == nil)
            #expect(model.hostUpgradeProgress == nil)
            let storedStatus = try await fixture.directory.upgrade(review.plan.id)
            #expect(storedStatus == nil)
            let liveSource = await fixture.sourceHost.sessions()
            #expect(liveSource.first { $0.id == source.id }?.process.isLive == true)
            #expect(await fixture.targetHost.sessions().isEmpty)
        }
    }

    @Test func upgradeKeepsSidebarSelectionOrderAndMetadata() async throws {
        try await withUpgradeFixture { fixture in
            let group = GroupKey.directory(path: "/tmp")
            let source = try await fixture.createSource(
                metadata: SessionMetadata(group: group, customName: "Upgrade me", pinned: true))
            _ = try await fixture.sourceHost.create(TerminalLaunchSpec(
                executable: "/bin/sleep", arguments: ["20"], workingDirectory: "/tmp",
                title: "Sibling", harness: .shell))
            try await fixture.activateTarget()
            let model = fixture.model()
            model.apply(await fixture.facade.sessions())
            let sourceRecord = try #require(source.recordID)
            model.open(source.id)
            let previousOrder = model.preferences.sessionOrder

            await model.reviewHostUpgrade(source)
            let review = try #require(model.hostUpgradeReview)
            await model.confirmHostUpgrade(review.plan)

            #expect(model.sessions.filter { $0.recordID == sourceRecord }.count == 1)
            let replacement = try #require(model.sessions.first { $0.recordID == sourceRecord })
            #expect(replacement.id != source.id)
            #expect(model.route == .session(replacement.id))
            #expect(model.store.entries[replacement.id]?.customName == "Upgrade me")
            #expect(model.store.entries[replacement.id]?.group == group)
            #expect(model.store.entries[replacement.id]?.pinned == true)
            #expect(model.preferences.sessionOrder == previousOrder)
            #expect(model.store.entries[source.id] == nil)
        }
    }

    @Test func lateReviewCannotEndNewAttempt() async throws {
        _ = NSApplication.shared
        try await withUpgradeFixture { fixture in
            let source = try await fixture.createSource()
            try await fixture.activateTarget()
            let model = fixture.model()
            model.apply(await fixture.facade.sessions())
            await model.reviewHostUpgrade(source)
            let review = try #require(model.hostUpgradeReview)
            let replacement = TerminalSession(
                id: TerminalSessionID(), title: "New attempt", workingDirectory: "/tmp",
                harness: .shell, process: .running, createdAt: Date(),
                recordID: try #require(source.recordID), metadata: source.metadata)
            // The review already published a revisioned catalogue. Feed the new
            // attempt through that same local presentation contract at a newer
            // revision so the intended freshness guard accepts it.
            let latest = try #require(await fixture.facade.sessionCatalogue())
            let revision = try #require(latest.revision)
            model.applyCatalogue(SessionCatalogue(
                sessions: [replacement], retired: latest.retired,
                revision: revision + 1))
            #expect(model.sessions.first { $0.recordID == source.recordID }?.id
                    == replacement.id)

            await model.confirmHostUpgrade(review.plan)

            #expect(model.hostUpgradeProblem == Strings.hostUpgradeSourceChanged)
            let liveSource = await fixture.sourceHost.sessions()
            #expect(liveSource.first { $0.id == source.id }?.process.isLive == true)
            #expect(await fixture.targetHost.sessions().isEmpty)
            let sourceEnd = try await fixture.directory.sourceEnd(operationID: review.plan.id)
            #expect(sourceEnd == nil)
        }
    }

    @Test func retainedReviewDoesNotBorrowSuccessorIdentity() async throws {
        try await withUpgradeFixture { fixture in
            let prepared = try await fixture.prepareSourceEndedUpgrade()
            let successor = try await fixture.persistSuccessorAttempt(
                recordID: prepared.recordID)
            let model = fixture.model()
            model.apply(await fixture.facade.sessions())
            #expect(model.session(successor.id)?.recordID == prepared.recordID)
            await model.reviewHostUpgrade(successor)
            #expect(model.hostUpgradeReview == nil)
            #expect(model.hostUpgradeProgress?.operationID == prepared.plan.id)
            #expect(model.hostUpgradeProblem == Strings.hostUpgradePendingReconciliation)
            #expect(await fixture.targetPeer.importCallCount == 0)
            #expect(model.session(successor.id)?.recordID == prepared.recordID)
        }
    }

    @Test(arguments: [nil, 2] as [Int?])
    func nativeConfirmationRechecksReceiverBeforeReserving(revision: Int?) async throws {
        try await withUpgradeFixture { fixture in
            let terminal = retainedConversation()
            let owner = conversationRuntime(revision: 1)
            let receiver = HostRuntimeInfo(buildIdentity: RuntimeBuildIdentity(version: "test", build: "1",
                hostBuild: HostBuildIdentity(key: fixture.targetKey, inputsSchema: 1)),
                hostID: UUID(), generation: UUID(), openCodeLaunchRevision: 5,
                openCodeConversationRevision: 1, hostLifecycleRevision: 1,
                recordTransferRevision: 1, surfaceLifecycleRevision: revision)
            let host = RecordingRuntimeHost(info: receiver, ownerInfo: owner, rows: [terminal])
            let model = AppModel(host: host, isDemo: false, hostUpgrades: fixture.coordinator)
            model.apply([terminal])
            var launch = OpenCodeLaunchContext(workingDirectory: "/tmp", home: "/tmp")
            launch.profile = .v2_1_4
            launch.reportedVersion = "2.2.5"
            let restoration = try HostConversationRestoration(launch: launch, configuration: nil,
                tabs: [HarnessSessionID("ses_saved")], selected: nil)
            let record = try #require(terminal.recordID)
            let route = HostRecordRoute(recordID: record, current: HostedTerminalReference(
                host: HostReference(hostID: try #require(owner.hostID), generation: try #require(owner.generation)),
                terminalID: terminal.id), revision: 1)
            let plan = HostUpgradePlan(id: UUID(), route: route, target: fixture.targetKey,
                context: HostRecreateContext(recordID: record,
                    metadata: SessionMetadata(group: .directory(path: "/tmp")),
                    restoration: .openCodeConversation(restoration), sourceRevision: 1))
            model.hostUpgradePresentation = .review(HostUpgradeReviewPresentation(plan: plan,
                source: HostUpgradeSource(session: terminal, displayName: "Native", info: owner), target: nil))
            await model.confirmHostUpgrade(plan)
            #expect(model.hostUpgradeProblem == Strings.hostLifecycleIssue(.unsupported))
            #expect(try await fixture.directory.upgrade(plan.id) == nil)
            #expect(await host.terminateCalls == 0)
            #expect(model.session(terminal.id)?.recordID == record)
        }
    }

    @Test func failedRecreateRetryQueriesExistingOperationWithoutSecondSpawn() async throws {
        try await withUpgradeFixture(failFirstTargetImport: true) { fixture in
            let running = try await fixture.createSource()
            // Isolate the import failure from live PTY teardown. The upgrade
            // still requires the source owner's receipt for this exact attempt.
            try await fixture.sourceHost.terminateForQuit([running.id])
            try await fixture.activateTarget()
            let model = fixture.model()
            model.apply(await fixture.facade.sessions())
            let source = try #require(model.session(running.id))
            try #require(!source.process.isLive)
            await model.reviewHostUpgrade(source)
            let review = try #require(model.hostUpgradeReview)

            await model.confirmHostUpgrade(review.plan)
            let failed = try #require(model.hostUpgradeProgress)
            #expect(failed.operationID == review.plan.id)
            try #require(failed.phase == .failed)
            #expect(failed.canRetry)
            try #require(try await fixture.directory.upgrade(review.plan.id)?.phase == .failed)
            let receipt = try #require(try await fixture.directory.sourceEnd(operationID: review.plan.id))
            #expect(receipt.source.terminalID == source.id)
            try #require(await fixture.targetPeer.importCallCount == 1)
            #expect(await fixture.targetHost.sessions().isEmpty)

            await model.retryHostUpgrade()

            #expect(model.hostUpgradeProgress?.operationID == review.plan.id)
            #expect(model.hostUpgradeProgress?.phase == .committed)
            #expect(await fixture.targetPeer.importCallCount == 2)
            #expect(await fixture.sourcePeer.endCallCount == 1)
            #expect(await fixture.targetHost.sessions().count == 1)
            #expect(await fixture.targetHost.upgradeSubmissionCountsForTesting().importSpawn == 1)
            let replacement = try #require(await fixture.targetHost.sessions().first)
            #expect(replacement.id != source.id)
            #expect(model.sessions.first { $0.recordID == source.recordID }?.id == replacement.id)
        }
    }

    @Test func reopenedFailedUpgradeQueriesSameOperationAndRetriesOnce() async throws {
        _ = NSApplication.shared
        try await withUpgradeFixture(failFirstTargetImport: true) { fixture in
            let source = try await fixture.createSource()
            try await fixture.activateTarget()
            let first = fixture.model()
            first.apply(await fixture.facade.sessions())
            await first.reviewHostUpgrade(source)
            let review = try #require(first.hostUpgradeReview)

            await first.confirmHostUpgrade(review.plan)
            let failed = try #require(first.hostUpgradeProgress)
            #expect(failed.operationID == review.plan.id)
            #expect(failed.phase == .failed)
            #expect(await fixture.targetPeer.importCallCount == 1)

            // Closing the failed sheet loses only the presentation handle. A new
            // model and coordinator over the same durable directory must resolve
            // the exact retained operation instead of preparing a second UUID.
            first.dismissHostUpgrade()
            let secondCoordinator = HostRecordUpgradeCoordinator(
                directory: fixture.directory, peers: fixture.facade,
                catalogueBase: fixture.base)
            let second = AppModel(
                host: fixture.facade, isDemo: false,
                captureBuildIdentity: { HostUpgradePresentationTests.appIdentity },
                hostUpgrades: secondCoordinator)
            second.apply(await fixture.facade.sessions())

            await second.reviewHostUpgrade(source)

            #expect(second.hostUpgradeReview?.plan.id == review.plan.id)
            #expect(second.hostUpgradeProgress?.operationID == review.plan.id)
            #expect(second.hostUpgradeProgress?.phase == .failed)
            #expect(await fixture.targetPeer.importCallCount == 1)
            #expect(try await fixture.directory.upgrade(review.plan.id)?.phase == .failed)

            await second.retryHostUpgrade()

            #expect(second.hostUpgradeProgress?.operationID == review.plan.id)
            #expect(second.hostUpgradeProgress?.phase == .committed)
            #expect(await fixture.targetPeer.importCallCount == 2)
            #expect(await fixture.sourcePeer.endCallCount == 1)
        }
    }

    /// A GUI restart can reopen a retained operation that already recorded the
    /// source end but never imported its target. Reopening that review is
    /// read-only. Only the user's explicit continue action may resume the same
    /// operation, and it must do so exactly once. This uses the actual model,
    /// coordinator, directory and target Host; the peer wrapper only counts the
    /// external effects.
    @Test func pendingRetainedUpgradeResumesOnlyOnExplicitContinue() async throws {
        _ = NSApplication.shared
        try await withUpgradeFixture { fixture in
            let source = try await fixture.createSource()
            let recordID = try #require(source.recordID)
            try await fixture.activateTarget()
            let plan = try await fixture.coordinator.prepare(
                recordID: recordID, restoration: .shell(directory: "/tmp"))
            try await fixture.directory.reserveUpgrade(plan)
            try await fixture.directory.advance(
                HostUpgradeStatus(id: plan.id, phase: .endingSource,
                                  source: plan.route.current, target: nil, issue: nil),
                expected: .prepared)
            _ = try await fixture.directory.admitSourceEnd(plan)
            let receipt = try await fixture.sourcePeer.endForUpgrade(plan)
            #expect(receipt.operationID == plan.id)
            try await fixture.directory.advance(
                HostUpgradeStatus(id: plan.id, phase: .sourceEnded,
                                  source: plan.route.current, target: nil, issue: nil),
                expected: .endingSource)

            // A new GUI model and coordinator recover only the presentation.
            let coordinator = HostRecordUpgradeCoordinator(
                directory: fixture.directory, peers: fixture.facade,
                catalogueBase: fixture.base)
            let reopened = AppModel(
                host: fixture.facade, isDemo: false,
                captureBuildIdentity: { HostUpgradePresentationTests.appIdentity },
                hostUpgrades: coordinator)
            reopened.apply(await fixture.facade.sessions())

            await reopened.reviewHostUpgrade(source)

            #expect(reopened.hostUpgradeReview?.plan.id == plan.id)
            #expect(reopened.hostUpgradeProgress?.operationID == plan.id)
            #expect(reopened.hostUpgradeProgress?.phase == .sourceEnded)
            #expect(await fixture.targetPeer.importCallCount == 0)
            #expect(await fixture.sourcePeer.endCallCount == 1)
            #expect(try await fixture.directory.upgrade(plan.id)?.phase == .sourceEnded)

            // The explicit continuation reads the retained status, then resumes
            // the exact operation once; it never re-ends or spawns a second target.
            await reopened.retryHostUpgrade()

            #expect(reopened.hostUpgradeProgress?.operationID == plan.id)
            #expect(reopened.hostUpgradeProgress?.phase == .committed)
            #expect(await fixture.targetPeer.importCallCount == 1)
            #expect(await fixture.sourcePeer.endCallCount == 1)
            #expect(try await fixture.directory.upgrade(plan.id)?.phase == .committed)
            let replacements = await fixture.targetHost.sessions()
            let replacement = try #require(replacements.first)
            #expect(reopened.sessions.first { $0.recordID == recordID }?.id
                    == replacement.id)
        }
    }

    @Test func pendingImportingTargetResumesOnExplicitContinue() async throws {
        _ = NSApplication.shared
        try await withUpgradeFixture { fixture in
            let (plan, source, recordID) = try await fixture.prepareSourceEndedUpgrade()
            try await fixture.directory.advance(
                HostUpgradeStatus(id: plan.id, phase: .importingTarget,
                                  source: plan.route.current, target: nil, issue: nil),
                expected: .sourceEnded)

            let coordinator = HostRecordUpgradeCoordinator(
                directory: fixture.directory, peers: fixture.facade,
                catalogueBase: fixture.base)
            let reopened = AppModel(
                host: fixture.facade, isDemo: false,
                captureBuildIdentity: { HostUpgradePresentationTests.appIdentity },
                hostUpgrades: coordinator)
            reopened.apply(await fixture.facade.sessions())

            await reopened.reviewHostUpgrade(source)

            #expect(reopened.hostUpgradeReview?.plan.id == plan.id)
            #expect(reopened.hostUpgradeProgress?.phase == .importingTarget)
            #expect(await fixture.targetPeer.importCallCount == 0)
            #expect(await fixture.sourcePeer.endCallCount == 1)

            await reopened.retryHostUpgrade()

            #expect(reopened.hostUpgradeProgress?.operationID == plan.id)
            #expect(reopened.hostUpgradeProgress?.phase == .committed)
            #expect(await fixture.targetPeer.importCallCount == 1)
            #expect(await fixture.sourcePeer.endCallCount == 1)
            #expect(try await fixture.directory.upgrade(plan.id)?.phase == .committed)
            let replacements = await fixture.targetHost.sessions()
            #expect(replacements.count == 1)
            #expect(reopened.sessions.first { $0.recordID == recordID }?.id
                    == replacements.first?.id)
        }
    }

    /// Another coordinator may commit the exact reviewed operation while the
    /// replacement catalogue row becomes visible. The explicit status-first
    /// action must finish that same operation before a source-attempt guard can
    /// mistake the committed replacement for a new attempt.
    @Test func checkFinishesExternalCommitBeforeReplacementSourceGuard() async throws {
        _ = NSApplication.shared
        try await withUpgradeFixture { fixture in
            let (plan, source, recordID) = try await fixture.prepareSourceEndedUpgrade()
            let coordinator = HostRecordUpgradeCoordinator(
                directory: fixture.directory, peers: fixture.facade,
                catalogueBase: fixture.base)
            let reopened = AppModel(
                host: fixture.facade, isDemo: false,
                captureBuildIdentity: { HostUpgradePresentationTests.appIdentity },
                hostUpgrades: coordinator)
            reopened.apply(await fixture.facade.sessions())

            await reopened.reviewHostUpgrade(source)

            #expect(reopened.hostUpgradeProgress?.operationID == plan.id)
            #expect(reopened.hostUpgradeProgress?.phase == .sourceEnded)
            #expect(await fixture.targetPeer.importCallCount == 0)

            let external = try await fixture.coordinator.execute(plan)
            #expect(external.phase == .committed)
            let replacements = await fixture.targetHost.sessions()
            let replacement = try #require(replacements.first)
            // The managed model publishes only versioned catalogues; refresh
            // through the same path the app uses so the committed target row
            // replaces the old source attempt.
            await reopened.refreshSessionCatalogue()
            #expect(reopened.sessions.first { $0.recordID == recordID }?.id
                    == replacement.id)

            await reopened.retryHostUpgrade()

            #expect(reopened.hostUpgradeProgress?.operationID == plan.id)
            #expect(reopened.hostUpgradeProgress?.phase == .committed)
            #expect(reopened.hostUpgradePresentation == nil)
            #expect(reopened.hostUpgradeProblem == nil)
            #expect(await fixture.targetPeer.importCallCount == 1)
            #expect(await fixture.sourcePeer.endCallCount == 1)
            #expect(try await fixture.directory.upgrade(plan.id)?.phase == .committed)
        }
    }

    /// A reservation made after GUI loss but before any advance is an accepted
    /// operation, not a failed one. Reopening keeps it inert and cancellable;
    /// only the explicit Continue action resumes the same plan.
    @Test func preparedRetainedUpgradeContinuesOnlyOnExplicitContinue() async throws {
        _ = NSApplication.shared
        try await withUpgradeFixture { fixture in
            let source = try await fixture.createSource(
                metadata: SessionMetadata(group: .directory(path: "/tmp"), pinned: false))
            let recordID = try #require(source.recordID)
            try await fixture.activateTarget()
            let plan = try await fixture.coordinator.prepare(
                recordID: recordID, restoration: .shell(directory: "/tmp"))
            try await fixture.directory.reserveUpgrade(plan)

            let coordinator = HostRecordUpgradeCoordinator(
                directory: fixture.directory, peers: fixture.facade,
                catalogueBase: fixture.base)
            let reopened = AppModel(
                host: fixture.facade, isDemo: false,
                captureBuildIdentity: { HostUpgradePresentationTests.appIdentity },
                hostUpgrades: coordinator)
            reopened.apply(await fixture.facade.sessions())

            await reopened.reviewHostUpgrade(source)

            #expect(reopened.hostUpgradeReview?.plan.id == plan.id)
            #expect(reopened.hostUpgradeProgress?.operationID == plan.id)
            #expect(reopened.hostUpgradeProgress?.phase == .prepared)
            #expect(reopened.hostUpgradeProgress?.canCancel == true)
            #expect(reopened.hostUpgradeProgress?.canContinue == true)
            #expect(reopened.hostUpgradeProblem == nil)
            #expect(await fixture.targetPeer.importCallCount == 0)
            #expect(await fixture.sourcePeer.endCallCount == 0)
            #expect(try await fixture.directory.upgrade(plan.id)?.phase == .prepared)

            await reopened.retryHostUpgrade()

            #expect(reopened.hostUpgradeProblem == nil,
                    "problem=\(reopened.hostUpgradeProblem ?? "nil") issue=\(String(describing: reopened.hostUpgradeProgress?.issue))")
            #expect(reopened.hostUpgradeProgress?.operationID == plan.id)
            #expect(reopened.hostUpgradeProgress?.phase == .committed)
            #expect(await fixture.targetPeer.importCallCount == 1)
            #expect(await fixture.sourcePeer.endCallCount == 1)
            #expect(try await fixture.directory.upgrade(plan.id)?.phase == .committed)
            let replacements = await fixture.targetHost.sessions()
            #expect(replacements.count == 1)
            #expect(reopened.sessions.first { $0.recordID == recordID }?.id
                    == replacements.first?.id)
        }
    }

    @Test func unknownStartingTargetStaysFailedWithoutSecondSpawn() async throws {
        _ = NSApplication.shared
        try await withUpgradeFixture { fixture in
            let (plan, source, recordID) = try await fixture.prepareSourceEndedUpgrade()
            let targetInfo = try #require(await fixture.targetHost.runtimeInfo())
            let targetHostID = try #require(targetInfo.hostID)
            let targetGeneration = try #require(targetInfo.generation)
            let pinned = HostedTerminalReference(
                host: HostReference(hostID: targetHostID, generation: targetGeneration),
                terminalID: TerminalSessionID())
            let receipt = try #require(
                try await fixture.directory.sourceEnd(operationID: plan.id))
            try await fixture.directory.beginTargetImport(
                operationID: plan.id, authorization: .ended(receipt), target: pinned)
            #expect(try await fixture.directory.upgrade(plan.id)?.phase == .startingTarget)

            let coordinator = HostRecordUpgradeCoordinator(
                directory: fixture.directory, peers: fixture.facade,
                catalogueBase: fixture.base)
            let reopened = AppModel(
                host: fixture.facade, isDemo: false,
                captureBuildIdentity: { HostUpgradePresentationTests.appIdentity },
                hostUpgrades: coordinator)
            reopened.apply(await fixture.facade.sessions())

            await reopened.reviewHostUpgrade(source)

            #expect(reopened.hostUpgradeReview?.plan.id == plan.id)
            #expect(reopened.hostUpgradeProgress?.phase == .startingTarget)
            #expect(await fixture.targetPeer.importCallCount == 0)
            #expect(await fixture.targetHost.sessions().isEmpty)

            await reopened.retryHostUpgrade()

            #expect(reopened.hostUpgradeProgress?.operationID == plan.id)
            #expect(reopened.hostUpgradeProgress?.phase == .failed)
            #expect(reopened.hostUpgradeProgress?.issue == .targetOutcomeUnknown)
            #expect(reopened.hostUpgradeProblem != nil)
            #expect(await fixture.targetPeer.importCallCount == 1)
            #expect(await fixture.sourcePeer.endCallCount == 1)
            #expect(await fixture.targetHost.sessions().isEmpty)
            let retained = try #require(try await fixture.directory.upgrade(plan.id))
            #expect(retained.phase == .failed)
            #expect(retained.issue == .targetOutcomeUnknown)
            #expect(retained.target == pinned)
            #expect(reopened.sessions.first { $0.recordID == recordID }?.id
                    == source.id)
        }
    }

    @Test func twoWindowsKeepOneRecordAndDoNotReplayOldAttentionOrControl() async throws {
        _ = NSApplication.shared
        let record = SessionRecordID()
        let oldID = TerminalSessionID(), newID = TerminalSessionID()
        var old = TerminalSession(
            id: oldID, title: "Old attempt", workingDirectory: "/tmp",
            harness: .opencode, process: .running, createdAt: Date(timeIntervalSince1970: 1),
            recordID: record, metadata: SessionMetadata(group: .directory(path: "/tmp")))
        let bridgeID = UUID()
        old.openCodeAttention = OpenCodeAttentionState(
            bridgeID: bridgeID, scopeGeneration: 1, complete: true,
            navigationAvailable: true,
            targets: [OpenCodeAttentionTarget(
                key: OpenCodeAttentionKey(
                    bridgeID: bridgeID, kind: .permission, requestID: "old-request",
                    sessionID: HarnessSessionID("ses-root")),
                rootSessionID: HarnessSessionID("ses-root"),
                firstObservedAt: Date(), admissionOrder: 1)])
        let left = AppModel(host: DemoTerminalHost(seedDirectory: URL(fileURLWithPath: "/tmp")),
                            isDemo: true)
        let right = AppModel(host: DemoTerminalHost(seedDirectory: URL(fileURLWithPath: "/tmp")),
                             isDemo: true)
        left.apply([old])
        right.apply([old])
        left.open(oldID)
        left.readOnlySessions.insert(oldID)
        left.openCodeTabsControlGrants[oldID] = (UUID(), true)

        var replacement = TerminalSession(
            id: newID, title: "New attempt", workingDirectory: "/tmp",
            harness: .opencode, process: .running, createdAt: Date(timeIntervalSince1970: 2),
            recordID: record, metadata: old.metadata)
        replacement.openCodeAttention = nil
        left.apply([replacement])
        right.apply([replacement])

        #expect(left.sessions.filter { $0.recordID == record }.map(\.id) == [newID])
        #expect(right.sessions.filter { $0.recordID == record }.map(\.id) == [newID])
        #expect(left.store.entries[oldID] == nil)
        #expect(left.sessions.first?.openCodeAttention == nil)
        #expect(left.openCodeTabsControlGrants[oldID] == nil)
        #expect(left.openCodeTabsControlGrants[newID] == nil)
        #expect(left.readOnlySessions.isEmpty)
        #expect(left.route == .session(newID))
    }

    @Test func quitUsesTheHostDisconnectProtocol() async throws {
        _ = NSApplication.shared
        let host = DisconnectRecordingHost()
        let model = AppModel(host: host, isDemo: false,
                             captureBuildIdentity: { Self.appIdentity })

        try await model.prepareToQuit(ending: nil)

        #expect(await host.disconnectCount == 1)
        #expect(model.started == false)
    }

    @Test func updateAllFailureIsTypedAndNeverASuccessBoolean() async throws {
        _ = NSApplication.shared
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("mh-typed-" + String(UUID().uuidString.prefix(8)),
                                    isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = try HostDirectoryStore(directory: root.appendingPathComponent("Directory"))
        let controller = HostLifecycleController(
            directory: directory,
            adoption: LegacyHostAdoption(directory: directory,
                                         registrationEvidence: { .notRegistered }),
            legacyPaths: try HostServicePaths(namespace: HostDeploymentNamespace.production,
                                              base: root),
            legacyCatalogue: root.appendingPathComponent("LegacyCatalogue"),
            baseDirectory: root, targetProvider: { throw TerminalHostError.notRunning },
            legacyEnsure: {}, managedEnsure: { _, _ in })
        var rejection: (any Error)?
        do { _ = try await controller.reviewUpdateAll() } catch { rejection = error }

        #expect(rejection as? HostLifecycleIssue == .unsupported)
    }

    @Test func mixedDesktopAndSupportNamespaceFailsClosed() throws {
        let production = HostDeploymentNamespace.production
        let development = HostDeploymentNamespace.development
        #expect(throws: HostNamespaceBindingError.mixed) {
            try BackgroundHostService.validateNamespaceBinding(
                desktopBundleIdentifier: production,
                candidateNamespace: development)
        }
        #expect(throws: HostNamespaceBindingError.mixed) {
            try BackgroundHostService.validateNamespaceBinding(
                desktopBundleIdentifier: development,
                candidateNamespace: production)
        }
        #expect(throws: HostNamespaceBindingError.unsupported) {
            try BackgroundHostService.validateNamespaceBinding(
                desktopBundleIdentifier: "",
                candidateNamespace: production)
        }
        #expect(throws: HostNamespaceBindingError.unsupported) {
            try BackgroundHostService.validateNamespaceBinding(
                desktopBundleIdentifier: production,
                candidateNamespace: "org.muxhaven.local.app.other")
        }
        #expect(try BackgroundHostService.validateNamespaceBinding(
            desktopBundleIdentifier: production,
            candidateNamespace: production) == production)
        #expect(try BackgroundHostService.validateNamespaceBinding(
            desktopBundleIdentifier: development,
            candidateNamespace: development) == development)
    }

    static let appIdentity = RuntimeBuildIdentity(
        version: "1.1.0", build: "200",
        sourceRevision: String(repeating: "c", count: 40))
}

private struct DesktopOnlyUpdateHost: TerminalHost {
    let runtimeInfo: HostRuntimeInfo?

    func runtimeInfo() async -> HostRuntimeInfo? { runtimeInfo }
    func create(_ spec: TerminalLaunchSpec) async throws -> TerminalSession { throw TerminalHostError.notRunning }
    func sessions() async -> [TerminalSession] { [] }
    func attach(_ id: TerminalSessionID) async throws -> TerminalAttachment { throw TerminalHostError.unknownTerminal }
    func detach(_ attachmentID: UUID) async {}
    func setFocus(_ attachmentID: UUID, focused: Bool) async {}
    func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) async throws {}
    func resize(_ id: TerminalSessionID, columns: Int, rows: Int) async throws {}
    func terminate(_ id: TerminalSessionID) async throws {}
    func forget(_ id: TerminalSessionID) async throws {}
    func preview(_ id: TerminalSessionID, lines: Int) async throws -> [String] { [] }
    func sessionUpdates() async -> AsyncStream<[TerminalSession]> { AsyncStream { $0.finish() } }
    func setAppearance(_ appearance: TerminalAppearance) async {}
}

private actor RecordingRuntimeHost: TerminalHost {
    let info: HostRuntimeInfo?
    let ownerInfo: HostRuntimeInfo?
    private let rows: [TerminalSession]
    private(set) var terminateCalls = 0
    private(set) var recoverCalls = 0

    init(info: HostRuntimeInfo?, rows: [TerminalSession] = []) {
        self.info = info
        self.ownerInfo = info
        self.rows = rows
    }
    init(info: HostRuntimeInfo?, ownerInfo: HostRuntimeInfo?, rows: [TerminalSession]) {
        self.info = info
        self.ownerInfo = ownerInfo
        self.rows = rows
    }
    func runtimeInfo() async -> HostRuntimeInfo? { info }
    func runtimeInfo(for terminal: TerminalSessionID) async -> HostRuntimeInfo? {
        ownerInfo
    }
    func create(_ spec: TerminalLaunchSpec) async throws -> TerminalSession { throw TerminalHostError.notRunning }
    func sessions() async -> [TerminalSession] { rows }
    func attach(_ id: TerminalSessionID) async throws -> TerminalAttachment { throw TerminalHostError.unknownTerminal }
    func detach(_ attachmentID: UUID) async {}
    func setFocus(_ attachmentID: UUID, focused: Bool) async {}
    func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) async throws {}
    func resize(_ id: TerminalSessionID, columns: Int, rows: Int) async throws {}
    func terminate(_ id: TerminalSessionID) async throws { terminateCalls += 1 }
    func forget(_ id: TerminalSessionID) async throws {}
    func preview(_ id: TerminalSessionID, lines: Int) async throws -> [String] { [] }
    func sessionUpdates() async -> AsyncStream<[TerminalSession]> { AsyncStream { $0.finish() } }
    func setAppearance(_ appearance: TerminalAppearance) async {}
    func recover(_ id: TerminalSessionID, configuration: OpenCodeConfigurationReference?,
                 operationID: UUID, target: OpenCodeResumeContext?,
                 newConversation: Bool) async throws -> TerminalSession {
        recoverCalls += 1
        throw TerminalHostError.notRunning
    }
}

private actor DisconnectRecordingHost: TerminalHost {
    private(set) var disconnectCount = 0
    func runtimeInfo() async -> HostRuntimeInfo? { nil }
    func create(_ spec: TerminalLaunchSpec) async throws -> TerminalSession { throw TerminalHostError.notRunning }
    func sessions() async -> [TerminalSession] { [] }
    func attach(_ id: TerminalSessionID) async throws -> TerminalAttachment { throw TerminalHostError.unknownTerminal }
    func detach(_ attachmentID: UUID) async {}
    func setFocus(_ attachmentID: UUID, focused: Bool) async {}
    func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) async throws {}
    func resize(_ id: TerminalSessionID, columns: Int, rows: Int) async throws {}
    func terminate(_ id: TerminalSessionID) async throws {}
    func forget(_ id: TerminalSessionID) async throws {}
    func preview(_ id: TerminalSessionID, lines: Int) async throws -> [String] { [] }
    func sessionUpdates() async -> AsyncStream<[TerminalSession]> { AsyncStream { $0.finish() } }
    func setAppearance(_ appearance: TerminalAppearance) async {}
    func disconnect() async { disconnectCount += 1 }
}

/// Real private directory and the actual multiplexed facade. Both peers are
/// test-only catalogue transports (one healthy active owner, one draining owner);
/// no personal Host, socket or service is touched.
private final class RuntimeDirectoryFixture {
    let root: URL
    let directory: HostDirectoryStore
    let activeKey: HostBuildKey
    let drainingKey: HostBuildKey
    let activeTerminalID: TerminalSessionID
    let drainingTerminalID: TerminalSessionID
    let activeInfo: HostRuntimeInfo
    let drainingInfo: HostRuntimeInfo
    let activeSession: TerminalSession
    let drainingSession: TerminalSession
    let facade: MultiplexedTerminalHost

    init(drainingProblem: String? = nil,
         drainingSupportsTransfer: Bool = true,
         activeSurfaceRevision: Int? = nil, drainingSurfaceRevision: Int? = nil) async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("host-runtime-settings-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let directory = try HostDirectoryStore(directory: root.appendingPathComponent("Directory"))
        let activeKey = try Self.key("a")
        let drainingKey = try Self.key("b")
        let activeHostID = UUID(), drainingHostID = UUID()
        let activeGeneration = UUID(), drainingGeneration = UUID()
        let activeInfo = Self.info(key: activeKey, hostID: activeHostID,
                                   generation: activeGeneration,
                                   supportsTransfer: true, surfaceRevision: activeSurfaceRevision)
        let drainingInfo = Self.info(key: drainingKey, hostID: drainingHostID,
                                     generation: drainingGeneration,
                                     supportsTransfer: drainingSupportsTransfer, surfaceRevision: drainingSurfaceRevision)
        let activeTerminalID = TerminalSessionID(), drainingTerminalID = TerminalSessionID()
        let activeRecordID = SessionRecordID(), drainingRecordID = SessionRecordID()
        let activeSession = TerminalSession(
            id: activeTerminalID, title: "Active", workingDirectory: "/tmp",
            harness: .shell, process: .running, recordID: activeRecordID)
        let drainingSession = TerminalSession(
            id: drainingTerminalID, title: "Draining", workingDirectory: "/tmp",
            harness: .shell, process: .running, recordID: drainingRecordID)
        let activePeer = StubPeer(info: activeInfo, rows: [activeSession])
        let drainingPeer = StubPeer(info: drainingInfo, rows: [drainingSession],
                                    problem: drainingProblem)
        try await directory.register(HostRuntimeRecord(
            key: activeKey, hostID: activeHostID,
            namespace: HostDeploymentNamespace.production,
            bundleRelativePath: "a", phase: .ready))
        try await directory.register(HostRuntimeRecord(
            key: drainingKey, hostID: drainingHostID,
            namespace: HostDeploymentNamespace.production,
            bundleRelativePath: "b", phase: .ready))
        try await directory.activate(drainingKey, order: nil,
                                     expectedRevision: try await directory.snapshot().revision,
                                     explicit: true)
        try await directory.activate(activeKey, order: nil,
                                     expectedRevision: try await directory.snapshot().revision,
                                     explicit: true)
        try await directory.publishCurrentRouteForTesting(
            recordID: activeRecordID,
            current: HostedTerminalReference(
                host: HostReference(hostID: activeHostID, generation: activeGeneration),
                terminalID: activeTerminalID),
            revision: 1)
        try await directory.publishCurrentRouteForTesting(
            recordID: drainingRecordID,
            current: HostedTerminalReference(
                host: HostReference(hostID: drainingHostID, generation: drainingGeneration),
                terminalID: drainingTerminalID),
            revision: 1)
        let facade = MultiplexedTerminalHost(
            directory: directory, catalogueBase: root,
            connect: { record in
                if record.key == activeKey { return activePeer }
                if record.key == drainingKey { return drainingPeer }
                throw TerminalHostError.notRunning
            })
        self.root = root
        self.directory = directory
        self.activeKey = activeKey
        self.drainingKey = drainingKey
        self.activeTerminalID = activeTerminalID
        self.drainingTerminalID = drainingTerminalID
        self.activeInfo = activeInfo
        self.drainingInfo = drainingInfo
        self.activeSession = activeSession
        self.drainingSession = drainingSession
        self.facade = facade
    }

    func close() {
        try? FileManager.default.removeItem(at: root)
    }

    private static func key(_ character: Character) throws -> HostBuildKey {
        try HostBuildKey(rawValue: String(repeating: String(character), count: 64))
    }

    private static func info(key: HostBuildKey, hostID: UUID, generation: UUID,
                             supportsTransfer: Bool, surfaceRevision: Int?) -> HostRuntimeInfo {
        HostRuntimeInfo(
            buildIdentity: RuntimeBuildIdentity(
                version: "1.0", build: "1", hostBuild: HostBuildIdentity(key: key, inputsSchema: 1)),
            hostID: hostID, generation: generation,
            openCodeLaunchRevision: 5, openCodeTabAttentionRevision: 1,
            openCodeNativeTabsRevision: 1, openCodeSharedServiceRevision: 1,
            repositoryRevision: 1, worktreeRevision: 1,
            openCodeConversationRevision: 1,
            hostLifecycleRevision: 1,
            recordTransferRevision: supportsTransfer ? 1 : nil,
            maintenanceRevision: supportsTransfer ? 1 : nil, surfaceLifecycleRevision: surfaceRevision)
    }
}

/// Real directory plus catalogue-only owners for the normal candidate path.
/// Publication and owner lifetimes are injected fakes; no socket, service or
/// personal Host is touched.
/// Test-only immutable publication/lifetime seams; every mutable cell is lock
/// guarded and the directory is the production store.
private final class CandidateActivationFixture: @unchecked Sendable {
    let root: URL
    let directory: HostDirectoryStore
    let sourceKey: HostBuildKey
    let targetKey: HostBuildKey
    let sourceTerminal: TerminalSession
    let sourcePeer: CandidatePeer
    let targetPeer: CandidatePeer
    let controller: HostLifecycleController

    init(failManagedEnsure: Bool = false,
         distributionOrder: HostDistributionOrder? = HostDistributionOrder(
            channel: "production", major: 0, minor: 3, patch: 0, build: 1)) async throws {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("mh-candidate-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let hostDirectory = root.appendingPathComponent("Directory", isDirectory: true)
        let appSupport = root.appendingPathComponent("AppSupport", isDirectory: true)
        let legacyCatalogue = root.appendingPathComponent("LegacyCatalogue", isDirectory: true)
        let legacyBase = root.appendingPathComponent("Legacy", isDirectory: true)
        for value in [hostDirectory, appSupport, legacyCatalogue, legacyBase] {
            try FileManager.default.createDirectory(at: value, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }
        let directory = try HostDirectoryStore(directory: hostDirectory)
        let sourceKey = try Self.randomKey()
        let targetKey = try Self.randomKey()
        let sourceCatalogue = hostDirectory.appendingPathComponent(sourceKey.rawValue, isDirectory: true)
            .appendingPathComponent("Catalogue", isDirectory: true)
        let targetCatalogue = hostDirectory.appendingPathComponent(targetKey.rawValue, isDirectory: true)
            .appendingPathComponent("Catalogue", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceCatalogue, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: targetCatalogue, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let sourceStore = try SessionStore(directory: sourceCatalogue, managed: true,
                                           namespace: HostDeploymentNamespace.production,
                                           layout: directory.managedSessionLayout)
        let targetStore = try SessionStore(directory: targetCatalogue, managed: true,
                                           namespace: HostDeploymentNamespace.production,
                                           layout: directory.managedSessionLayout)
        let sourceGeneration = UUID(), targetGeneration = UUID()
        let sourceTerminal = TerminalSession(
            id: TerminalSessionID(), title: "Source", workingDirectory: "/tmp",
            harness: .shell, process: .running)
        let sourcePeer = CandidatePeer(
            info: Self.info(key: sourceKey, hostID: sourceStore.hostID,
                            generation: sourceGeneration),
            rows: [sourceTerminal])
        let targetPeer = CandidatePeer(
            info: Self.info(key: targetKey, hostID: targetStore.hostID,
                            generation: targetGeneration),
            rows: [])
        let sourceRuntime = HostRuntimeRecord(
            key: sourceKey, hostID: sourceStore.hostID,
            namespace: HostDeploymentNamespace.production,
            bundleRelativePath: "Runtimes/\(sourceKey.rawValue)/App", phase: .ready)
        let targetRuntime = HostRuntimeRecord(
            key: targetKey, hostID: targetStore.hostID,
            namespace: HostDeploymentNamespace.production,
            bundleRelativePath: "Runtimes/\(targetKey.rawValue)/App", phase: .ready)
        try await directory.register(sourceRuntime)
        try await directory.register(targetRuntime)
        let published = HostPublishedRuntime(
            key: targetKey, namespace: HostDeploymentNamespace.production,
            bundleRelativePath: targetRuntime.bundleRelativePath,
            bundleURL: appSupport.appendingPathComponent(targetRuntime.bundleRelativePath,
                                                         isDirectory: true))
        let entry = HostRuntimeTreeIdentity.Entry(
            path: "MuxHavenHostRuntime.app", device: 1, inode: 1, mode: 0o040700,
            size: 0, modifiedSeconds: 1, modifiedNanoseconds: 0, linkCount: 1)
        let verified = HostVerifiedPublishedRuntime(
            published: published, identity: HostRuntimeTreeIdentity(entries: [entry]))
        let retirement = HostRetirementDependencies(
            peerInfo: { runtime in
                if runtime.key == sourceKey { return sourcePeer.info }
                if runtime.key == targetKey { return targetPeer.info }
                return nil
            },
            prepareRetirement: { _, _ in throw HostLifecycleIssue.unsupported },
            endForMaintenance: { _, _ in throw HostLifecycleIssue.unsupported },
            maintenanceStatus: { _, _ in throw HostLifecycleIssue.unsupported },
            published: { runtime in
                runtime.key == targetKey ? verified : nil
            },
            retireRuntime: { runtime, _ in .deferred(runtime.key, .unsupported) },
            reconcileRetirement: { runtime, _ in .deferred(runtime.key, .unsupported) },
            acquireRestorationGuard: { _ in throw HostLifecycleIssue.unsupported })
        let adoption = LegacyHostAdoption(
            directory: directory, registrationEvidence: { .notRegistered })
        let legacyPaths = try HostServicePaths(namespace: "test", base: legacyBase)
        do {
            let original = try HostServiceOwnership(paths: legacyPaths)
            withExtendedLifetime(original) {}
        }
        let managedKeys = ManagedKeysBox()
        let controller = HostLifecycleController(
            directory: directory,
            adoption: adoption,
            legacyPaths: legacyPaths,
            legacyCatalogue: legacyCatalogue,
            baseDirectory: appSupport,
            targetProvider: { published },
            legacyEnsure: {},
            managedEnsure: { runtime, _ in
                guard runtime.key == targetKey else {
                    throw TerminalHostError.launchFailed(HostLifecycleIssue.wrongOwner.rawValue)
                }
                if failManagedEnsure {
                    throw TerminalHostError.launchFailed(HostLifecycleIssue.unavailable.rawValue)
                }
                managedKeys.append(runtime.key)
                try await directory.publishExecutingGeneration(
                    HostReference(hostID: targetStore.hostID, generation: targetGeneration),
                    build: targetKey)
            },
            retirement: retirement,
            distributionOrder: distributionOrder)
        self.root = root
        self.directory = directory
        self.sourceKey = sourceKey
        self.targetKey = targetKey
        self.sourceTerminal = sourceTerminal
        self.sourcePeer = sourcePeer
        self.targetPeer = targetPeer
        self.controller = controller
        self.managedKeysBox = managedKeys
    }

    func activateSource() async throws {
        try await directory.activate(
            sourceKey,
            order: HostDistributionOrder(channel: "production", major: 0, minor: 2,
                                         patch: 0, build: 1),
            expectedRevision: try await directory.snapshot().revision,
            explicit: true)
    }

    private let managedKeysBox: ManagedKeysBox
    var managedKeys: [HostBuildKey] { managedKeysBox.values }

    private static func randomKey() throws -> HostBuildKey {
        let hex = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        return try HostBuildKey(rawValue: hex + hex)
    }

    private static func info(key: HostBuildKey, hostID: UUID, generation: UUID) -> HostRuntimeInfo {
        HostRuntimeInfo(
            buildIdentity: RuntimeBuildIdentity(
                version: "1.0", build: "1",
                hostBuild: HostBuildIdentity(key: key, inputsSchema: 1)),
            hostID: hostID, generation: generation,
            openCodeLaunchRevision: 5, openCodeTabAttentionRevision: 1,
            openCodeNativeTabsRevision: 1, openCodeSharedServiceRevision: 1,
            repositoryRevision: 1, worktreeRevision: 1,
            hostLifecycleRevision: 1, recordTransferRevision: 1,
            maintenanceRevision: 1)
    }

}

private final class ManagedKeysBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [HostBuildKey] = []
    func append(_ key: HostBuildKey) { lock.withLock { storage.append(key) } }
    var values: [HostBuildKey] { lock.withLock { storage } }
}

private actor CandidatePeer: HostLifecyclePeer {
    let info: HostRuntimeInfo
    private var rows: [TerminalSession]
    private(set) var createdIDs: [TerminalSessionID] = []
    private(set) var inputCount = 0

    init(info: HostRuntimeInfo, rows: [TerminalSession]) {
        self.info = info
        self.rows = rows
    }

    func runtimeInfo() async -> HostRuntimeInfo? { info }
    func sessions() async -> [TerminalSession] { rows }
    func availabilityProblem() async -> String? { nil }
    func create(_ spec: TerminalLaunchSpec) async throws -> TerminalSession {
        let created = TerminalSession(
            id: TerminalSessionID(), title: spec.title,
            workingDirectory: spec.workingDirectory, harness: spec.harness,
            process: .running,
            openCodeConfiguration: spec.openCodeConfiguration)
        rows.append(created)
        createdIDs.append(created.id)
        return created
    }
    func attach(_ id: TerminalSessionID) async throws -> TerminalAttachment {
        throw TerminalHostError.unknownTerminal
    }
    func detach(_ attachmentID: UUID) async {}
    func setFocus(_ attachmentID: UUID, focused: Bool) async {}
    func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) async throws { inputCount += 1 }
    func resize(_ id: TerminalSessionID, columns: Int, rows: Int) async throws {}
    func terminate(_ id: TerminalSessionID) async throws {}
    func forget(_ id: TerminalSessionID) async throws {}
    func preview(_ id: TerminalSessionID, lines: Int) async throws -> [String] { [] }
    func sessionUpdates() async -> AsyncStream<[TerminalSession]> { AsyncStream { $0.finish() } }
    func setAppearance(_ appearance: TerminalAppearance) async {}
    func reviewForUpgrade(recordID: SessionRecordID,
                          restoration: HostRestoration?) async throws -> HostRecreateContext {
        throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
    }
    func endForUpgrade(_ plan: HostUpgradePlan) async throws -> HostSourceEndReceipt {
        throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
    }
    func importForUpgrade(_ authorization: HostRecreateAuthorization,
                          operationID: UUID) async throws -> HostUpgradeStatus {
        throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
    }
    func upgradeStatus(_ operationID: UUID) async throws -> HostUpgradeStatus {
        throw TerminalHostError.launchFailed(HostLifecycleIssue.unavailable.rawValue)
    }
    func prepareRetirement(expected: HostReference) async throws -> HostRetirementReceipt {
        throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
    }
    func endForMaintenance(_ request: HostMaintenanceEndRequest) async throws
        -> HostMaintenanceEffectStatus {
        throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
    }
    func maintenanceStatus(_ identity: HostMaintenanceEffectIdentity) async throws
        -> HostMaintenanceEffectStatus {
        throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
    }
}

/// A catalogue-only peer used to exercise the real facade merge and UI model.
/// It performs no PTY, socket or service work.
private actor StubPeer: HostLifecyclePeer {
    let info: HostRuntimeInfo
    let rows: [TerminalSession]
    let problem: String?

    init(info: HostRuntimeInfo, rows: [TerminalSession], problem: String? = nil) {
        self.info = info
        self.rows = rows
        self.problem = problem
    }

    func runtimeInfo() async -> HostRuntimeInfo? { info }
    func sessions() async -> [TerminalSession] { rows }
    func availabilityProblem() async -> String? { problem }
    func create(_ spec: TerminalLaunchSpec) async throws -> TerminalSession { throw TerminalHostError.notRunning }
    func attach(_ id: TerminalSessionID) async throws -> TerminalAttachment { throw TerminalHostError.unknownTerminal }
    func detach(_ attachmentID: UUID) async {}
    func setFocus(_ attachmentID: UUID, focused: Bool) async {}
    func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) async throws {}
    func resize(_ id: TerminalSessionID, columns: Int, rows: Int) async throws {}
    func terminate(_ id: TerminalSessionID) async throws {}
    func forget(_ id: TerminalSessionID) async throws {}
    func preview(_ id: TerminalSessionID, lines: Int) async throws -> [String] { [] }
    func sessionUpdates() async -> AsyncStream<[TerminalSession]> { AsyncStream { $0.finish() } }
    func setAppearance(_ appearance: TerminalAppearance) async {}
    func reviewForUpgrade(recordID: SessionRecordID,
                          restoration: HostRestoration?) async throws -> HostRecreateContext {
        throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
    }
    func endForUpgrade(_ plan: HostUpgradePlan) async throws -> HostSourceEndReceipt {
        throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
    }
    func importForUpgrade(_ authorization: HostRecreateAuthorization,
                          operationID: UUID) async throws -> HostUpgradeStatus {
        throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
    }
    func upgradeStatus(_ operationID: UUID) async throws -> HostUpgradeStatus {
        throw TerminalHostError.launchFailed(HostLifecycleIssue.unavailable.rawValue)
    }
    func prepareRetirement(expected: HostReference) async throws -> HostRetirementReceipt {
        throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
    }
    func endForMaintenance(_ request: HostMaintenanceEndRequest) async throws
        -> HostMaintenanceEffectStatus {
        throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
    }
    func maintenanceStatus(_ identity: HostMaintenanceEffectIdentity) async throws
        -> HostMaintenanceEffectStatus {
        throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
    }
}

private final class HarnessLookupRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [(HarnessKind, String)] = []
    private let resolved: URL

    init(resolved: URL) { self.resolved = resolved }

    func lookup(_ harness: HarnessKind, _ directory: String) async -> URL? {
        lock.withLock { requests.append((harness, directory)) }
        return resolved
    }

    func snapshot() -> [(HarnessKind, String)] { lock.withLock { requests } }
}

@MainActor
private func withUpgradeFixture<T>(
    failFirstTargetImport: Bool = false,
    fakeHarness: HarnessKind? = nil,
    harnessLookup: HarnessLookupRecorder? = nil,
    _ body: (UpgradeFixture) async throws -> T
) async throws -> T {
    let fixture = try await UpgradeFixture(failFirstTargetImport: failFirstTargetImport,
                                           fakeHarness: fakeHarness,
                                           harnessLookup: harnessLookup)
    do {
        let result = try await body(fixture)
        await fixture.close()
        return result
    } catch {
        await fixture.close()
        throw error
    }
}

/// Real managed owners and directory. The peer wrapper only observes/injects
/// transport outcomes; every source end, route, reservation and target spawn is
/// the production implementation. Immutable after init; mutable owners are
/// actors and `close()` only joins them.
private final class UpgradeFixture: @unchecked Sendable {
    let root: URL
    let base: URL
    let directory: HostDirectoryStore
    let sourceKey: HostBuildKey
    let targetKey: HostBuildKey
    let sourceStore: SessionStore
    let targetStore: SessionStore
    let sourceGeneration: UUID
    let targetGeneration: UUID
    let sourceHost: PersistentTerminalHost
    let targetHost: PersistentTerminalHost
    let sourcePeer: UpgradePeer
    let targetPeer: UpgradePeer
    let facade: MultiplexedTerminalHost
    let coordinator: HostRecordUpgradeCoordinator
    private let connectCounter: ConnectCounter

    init(failFirstTargetImport: Bool = false,
         fakeHarness: HarnessKind? = nil,
         harnessLookup: HarnessLookupRecorder? = nil) async throws {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("mh-ui-upgrade-" + String(UUID().uuidString.prefix(12)),
                                    isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        do {
            let base = root.appendingPathComponent("CatalogueBase")
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            let directory = try HostDirectoryStore(
                directory: root.appendingPathComponent("Directory"))
            let sourceKey = try HostBuildKey(rawValue: String(repeating: "a", count: 64))
            let targetKey = try HostBuildKey(rawValue: String(repeating: "b", count: 64))
            let sourceCatalogue = try HostServicePaths.managedCatalogueDirectory(
                namespace: HostDeploymentNamespace.production, build: sourceKey, base: base)
            let targetCatalogue = try HostServicePaths.managedCatalogueDirectory(
                namespace: HostDeploymentNamespace.production, build: targetKey, base: base)
            let sourceStore = try SessionStore(directory: sourceCatalogue, managed: true,
                                               namespace: HostDeploymentNamespace.production)
            let targetStore = try SessionStore(directory: targetCatalogue, managed: true,
                                               namespace: HostDeploymentNamespace.production)
            let sourceRuntime = HostRuntimeRecord(
                key: sourceKey, hostID: sourceStore.hostID,
                namespace: HostDeploymentNamespace.production,
                bundleRelativePath: "a", phase: .ready)
            let targetRuntime = HostRuntimeRecord(
                key: targetKey, hostID: targetStore.hostID,
                namespace: HostDeploymentNamespace.production,
                bundleRelativePath: "b", phase: .ready)
            try await directory.register(sourceRuntime)
            try await directory.register(targetRuntime)
            try await directory.activate(
                sourceKey, order: nil,
                expectedRevision: try await directory.snapshot().revision, explicit: true)
            let sourceGeneration = UUID(), targetGeneration = UUID()
            let sourcePolicy = ManagedHostPolicy(
                directory: directory, build: sourceKey,
                reference: HostReference(hostID: sourceStore.hostID,
                                         generation: sourceGeneration),
                catalogueBase: base)
            let targetPolicy = ManagedHostPolicy(
                directory: directory, build: targetKey,
                reference: HostReference(hostID: targetStore.hostID,
                                         generation: targetGeneration),
                catalogueBase: base)
            let runtimeBase = root.appendingPathComponent("Runtime")
            try FileManager.default.createDirectory(at: runtimeBase,
                                                    withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            let sourceHost = try PersistentTerminalHost(
                local: LocalTerminalHost(configuration: HostConfiguration(runtimeBase: runtimeBase)),
                store: sourceStore, generation: sourceGeneration,
                policy: sourcePolicy, recoveryValidator: { _, _ in })
            let targetLocal: LocalTerminalHost
            if let fakeHarness {
                targetLocal = try Self.fakeHarnessLocal(root: root, runtimeBase: runtimeBase,
                                                        harness: fakeHarness)
            } else {
                targetLocal = LocalTerminalHost(
                    configuration: HostConfiguration(runtimeBase: runtimeBase))
            }
            let targetHost = try PersistentTerminalHost(
                local: targetLocal,
                store: targetStore, generation: targetGeneration,
                policy: targetPolicy, recoveryValidator: { _, _ in })
            try await sourcePolicy.publishExecutingGeneration()
            try await targetPolicy.publishExecutingGeneration()
            let sourcePeer = UpgradePeer(underlying: sourceHost, buildKey: sourceKey)
            let targetPeer = UpgradePeer(underlying: targetHost, buildKey: targetKey,
                                         failFirstImport: failFirstTargetImport)
            let connectCounter = ConnectCounter(sourceKey: sourceKey)
            let facade = MultiplexedTerminalHost(
                directory: directory, catalogueBase: base,
                harnessLookup: harnessLookup?.lookup,
                connect: { record in
                    connectCounter.note(record.key)
                    if record.key == sourceKey { return sourcePeer }
                    if record.key == targetKey { return targetPeer }
                    throw TerminalHostError.notRunning
                })
            let coordinator = HostRecordUpgradeCoordinator(
                directory: directory, peers: facade, catalogueBase: base,
                harnessLookup: harnessLookup?.lookup)
            self.root = root
            self.base = base
            self.directory = directory
            self.sourceKey = sourceKey
            self.targetKey = targetKey
            self.sourceStore = sourceStore
            self.targetStore = targetStore
            self.sourceGeneration = sourceGeneration
            self.targetGeneration = targetGeneration
            self.sourceHost = sourceHost
            self.targetHost = targetHost
            self.sourcePeer = sourcePeer
            self.targetPeer = targetPeer
            self.facade = facade
            self.coordinator = coordinator
            self.connectCounter = connectCounter
        } catch {
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }

    /// A private fake harness executable and login environment. This keeps the
    /// fresh-harness import independent of the developer machine's PATH, shell
    /// startup files and installed providers.
    private static func fakeHarnessLocal(root: URL, runtimeBase: URL,
                                         harness: HarnessKind) throws -> LocalTerminalHost {
        let command: String
        switch harness {
        case .claudeCode: command = "claude"
        case .codexCLI: command = "codex"
        default: command = "claude"
        }
        let harnessRoot = root.appendingPathComponent("Harness")
        let home = harnessRoot
        let bin = home.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let executable = bin.appendingPathComponent(command)
        try Data("#!/bin/sh\nexec /bin/sleep 20\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700],
                                              ofItemAtPath: executable.path)
        try Data("export PATH=\"$HOME/bin:/usr/bin:/bin\"\n".utf8)
            .write(to: home.appendingPathComponent(".zprofile"))
        let hook = root.appendingPathComponent("muxhaven-hook")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: hook)
        try FileManager.default.setAttributes([.posixPermissions: 0o700],
                                              ofItemAtPath: hook.path)
        return LocalTerminalHost(
            configuration: HostConfiguration(hookExecutable: hook, runtimeBase: runtimeBase),
            monitorSession: .shared,
            environment: ["HOME": home.path, "ZDOTDIR": home.path,
                          "PATH": bin.path + ":/usr/bin:/bin", "TERM": "dumb"])
    }

    @MainActor
    func model() -> AppModel {
        AppModel(host: facade, isDemo: false,
                 captureBuildIdentity: { HostUpgradePresentationTests.appIdentity },
                 hostUpgrades: coordinator)
    }

    func createSource(harness: HarnessKind = .shell,
                      directory: String = "/tmp",
                      metadata: SessionMetadata? = nil) async throws -> TerminalSession {
        let created = try await sourceHost.create(TerminalLaunchSpec(
            executable: "/bin/sleep", arguments: ["20"], workingDirectory: directory,
            title: "Source", harness: harness))
        if let metadata {
            try await sourceHost.updateMetadata(created.id, metadata: metadata)
        }
        guard let stored = try sourceStore.record(terminalID: created.id) else {
            throw TerminalHostError.unknownTerminal
        }
        return stored.terminal
    }

    var sourceReference: HostReference {
        HostReference(hostID: sourceStore.hostID, generation: sourceGeneration)
    }

    var sourceConnectCount: Int { connectCounter.sourceCount }

    /// Retire the source exactly through the directory transaction. The
    /// catalogue stays readable for history while the build becomes
    /// catalogue-only, which is the state that must not authorize new work.
    func retireSource() async throws {
        let reference = sourceReference
        let deadline = ContinuousClock.now + .seconds(5)
        while true {
            do {
                let before = try await directory.snapshot()
                try await directory.beginRetirement(reference, expectedRevision: before.revision)
                break
            } catch {
                guard ContinuousClock.now < deadline else { throw error }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        let revision = try await directory.snapshot().revision
        let receipt = HostRetirementReceipt(host: reference, directoryRevision: revision)
        try await directory.recordRetirementReceipt(receipt)
        try await directory.finishRetirement(receipt)
    }

    /// Seed one real reserved upgrade through its acknowledged source end. No
    /// GUI action runs; the caller chooses the retained intermediate phase.
    func prepareSourceEndedUpgrade(directory: String = "/tmp",
                                   restoration: HostRestoration? = nil) async throws
        -> (plan: HostUpgradePlan, source: TerminalSession, recordID: SessionRecordID) {
        let source = try await createSource(directory: directory)
        guard let recordID = source.recordID else {
            throw TerminalHostError.unknownTerminal
        }
        try await activateTarget()
        let plan = try await coordinator.prepare(
            recordID: recordID,
            restoration: restoration ?? .shell(directory: directory))
        try await self.directory.reserveUpgrade(plan)
        try await self.directory.advance(
            HostUpgradeStatus(id: plan.id, phase: .endingSource,
                              source: plan.route.current, target: nil, issue: nil),
            expected: .prepared)
        _ = try await self.directory.admitSourceEnd(plan)
        _ = try await sourcePeer.endForUpgrade(plan)
        try await self.directory.advance(
            HostUpgradeStatus(id: plan.id, phase: .sourceEnded,
                              source: plan.route.current, target: nil, issue: nil),
            expected: .endingSource)
        return (plan, source, recordID)
    }

    /// Publish a later terminal attempt for a record through its owning
    /// catalogue and make it the directory's current route. Production moves
    /// that route through the replacement attempt's own recovery/import
    /// transaction; this fixture has no live process to drive that effect, so it
    /// writes only the already-decided route row. The retained upgrade keeps its
    /// original route snapshot.
    @discardableResult
    func persistSuccessorAttempt(recordID: SessionRecordID) async throws
        -> TerminalSession {
        let successor = TerminalSession(
            title: "Different attempt", workingDirectory: "/tmp",
            harness: .shell, process: .running, recordID: recordID)
        try sourceStore.save(RetainedSession(
            id: recordID, generation: sourceGeneration, terminal: successor))
        guard let route = try await directory.route(recordID) else {
            throw TerminalHostError.unknownTerminal
        }
        try await directory.publishCurrentRouteForTesting(
            recordID: recordID,
            current: HostedTerminalReference(
                host: HostReference(hostID: sourceStore.hostID,
                                    generation: sourceGeneration),
                terminalID: successor.id),
            revision: route.revision + 1)
        return successor
    }

    func activateTarget() async throws {
        try await directory.activate(
            targetKey, order: nil,
            expectedRevision: try await directory.snapshot().revision, explicit: true)
    }

    func close() async {
        await facade.disconnect()
        await sourceHost.shutdown()
        await targetHost.shutdown()
        try? FileManager.default.removeItem(at: root)
    }
}

/// Test-only publication of an already-decided current route. The store's
/// production route writes are owned by the exact lifecycle transaction that
/// performs the transition; these fixtures seed catalogue-only owners and a
/// defensive retained-state branch instead of inventing a live effect.
private extension HostDirectoryStore {
    func publishCurrentRouteForTesting(recordID: SessionRecordID,
                                       current: HostedTerminalReference,
                                       revision: UInt64) throws {
        try execute("""
            INSERT INTO routes(record_id, host_id, generation, terminal_id, revision)
            VALUES(?, ?, ?, ?, ?)
            ON CONFLICT(record_id) DO UPDATE SET
                host_id = excluded.host_id,
                generation = excluded.generation,
                terminal_id = excluded.terminal_id,
                revision = excluded.revision
            """, [
                .text(recordID.rawValue.uuidString),
                .text(current.host.hostID.uuidString),
                .text(current.host.generation.uuidString),
                .text(current.terminalID.rawValue.uuidString),
                .integer(try Self.integer(revision)),
            ])
    }
}

private final class ConnectCounter: @unchecked Sendable {
    private let lock = NSLock()
    private let sourceKey: HostBuildKey
    private var sourceConnects = 0
    init(sourceKey: HostBuildKey) { self.sourceKey = sourceKey }
    func note(_ key: HostBuildKey) {
        lock.withLock { if key == sourceKey { sourceConnects += 1 } }
    }
    var sourceCount: Int { lock.withLock { sourceConnects } }
}

private actor UpgradePeer: HostLifecyclePeer {
    private let underlying: any HostLifecyclePeer
    private let buildKey: HostBuildKey
    private var failImportOnce: Bool
    private(set) var importCallCount = 0
    private(set) var endCallCount = 0

    init(underlying: any HostLifecyclePeer, buildKey: HostBuildKey,
         failFirstImport: Bool = false) {
        self.underlying = underlying
        self.buildKey = buildKey
        failImportOnce = failFirstImport
    }

    func runtimeInfo() async -> HostRuntimeInfo? {
        guard let info = await underlying.runtimeInfo() else { return nil }
        let base = info.buildIdentity
        let identity = RuntimeBuildIdentity(
            version: base?.version ?? "test", build: base?.build ?? "test",
            sourceRevision: base?.sourceRevision, sourceDirty: base?.sourceDirty,
            statusRevision: base?.statusRevision ?? RuntimeBuildIdentity.currentStatusRevision,
            hostBuild: HostBuildIdentity(key: buildKey, inputsSchema: 1))
        return HostRuntimeInfo(
            buildIdentity: identity, hostID: info.hostID, generation: info.generation,
            openCodeLaunchRevision: info.openCodeLaunchRevision,
            openCodeTabAttentionRevision: info.openCodeTabAttentionRevision,
            openCodeNativeTabsRevision: info.openCodeNativeTabsRevision,
            openCodeSharedServiceRevision: info.openCodeSharedServiceRevision,
            repositoryRevision: info.repositoryRevision, worktreeRevision: info.worktreeRevision,
            hostLifecycleRevision: info.hostLifecycleRevision,
            recordTransferRevision: info.recordTransferRevision,
            maintenanceRevision: info.maintenanceRevision)
    }
    func runtimeInfo(for terminal: TerminalSessionID) async -> HostRuntimeInfo? {
        await underlying.runtimeInfo(for: terminal)
    }
    func sessions() async -> [TerminalSession] { await underlying.sessions() }
    func availabilityProblem() async -> String? { await underlying.availabilityProblem() }
    func sessionUpdates() async -> AsyncStream<[TerminalSession]> {
        await underlying.sessionUpdates()
    }
    func create(_ spec: TerminalLaunchSpec) async throws -> TerminalSession {
        try await underlying.create(spec)
    }
    func attach(_ id: TerminalSessionID) async throws -> TerminalAttachment {
        try await underlying.attach(id)
    }
    func detach(_ attachmentID: UUID) async { await underlying.detach(attachmentID) }
    func setFocus(_ attachmentID: UUID, focused: Bool) async {
        await underlying.setFocus(attachmentID, focused: focused)
    }
    func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) async throws {
        try await underlying.sendInput(bytes, to: id)
    }
    func resize(_ id: TerminalSessionID, columns: Int, rows: Int) async throws {
        try await underlying.resize(id, columns: columns, rows: rows)
    }
    func terminate(_ id: TerminalSessionID) async throws { try await underlying.terminate(id) }
    func terminateForQuit(_ ids: [TerminalSessionID]) async throws {
        try await underlying.terminateForQuit(ids)
    }
    func forget(_ id: TerminalSessionID) async throws { try await underlying.forget(id) }
    func preview(_ id: TerminalSessionID, lines: Int) async throws -> [String] {
        try await underlying.preview(id, lines: lines)
    }
    func mutateMetadata(_ id: TerminalSessionID, mutation: SessionMetadataMutation) async throws {
        try await underlying.mutateMetadata(id, mutation: mutation)
    }
    func updateMetadata(_ id: TerminalSessionID, metadata: SessionMetadata) async throws {
        try await underlying.updateMetadata(id, metadata: metadata)
    }
    func setAppearance(_ appearance: TerminalAppearance) async {
        await underlying.setAppearance(appearance)
    }
    func loadMoreHistory() async { await underlying.loadMoreHistory() }
    func moreHistoryAvailable() async -> Bool { await underlying.moreHistoryAvailable() }
    func takeControl(_ id: TerminalSessionID) async throws { try await underlying.takeControl(id) }
    func reviewForUpgrade(recordID: SessionRecordID,
                          restoration: HostRestoration?) async throws -> HostRecreateContext {
        try await underlying.reviewForUpgrade(recordID: recordID, restoration: restoration)
    }
    func endForUpgrade(_ plan: HostUpgradePlan) async throws -> HostSourceEndReceipt {
        endCallCount += 1
        return try await underlying.endForUpgrade(plan)
    }
    func importForUpgrade(_ authorization: HostRecreateAuthorization,
                          operationID: UUID) async throws -> HostUpgradeStatus {
        importCallCount += 1
        if failImportOnce {
            failImportOnce = false
            throw TerminalHostError.notRunning
        }
        return try await underlying.importForUpgrade(authorization, operationID: operationID)
    }
    func upgradeStatus(_ operationID: UUID) async throws -> HostUpgradeStatus {
        try await underlying.upgradeStatus(operationID)
    }
    func prepareRetirement(expected: HostReference) async throws -> HostRetirementReceipt {
        try await underlying.prepareRetirement(expected: expected)
    }
    func endForMaintenance(_ request: HostMaintenanceEndRequest) async throws
        -> HostMaintenanceEffectStatus {
        try await underlying.endForMaintenance(request)
    }
    func maintenanceStatus(_ identity: HostMaintenanceEffectIdentity) async throws
        -> HostMaintenanceEffectStatus {
        try await underlying.maintenanceStatus(identity)
    }
    func disconnect() async { await underlying.disconnect() }
}
#endif
