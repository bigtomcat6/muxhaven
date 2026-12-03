#if canImport(Darwin)
import Darwin
import Foundation
import MuxHavenCore
import MuxHavenIngress
import Testing
@testable import MuxHavenHost

@Suite(.serialized, .timeLimit(.minutes(3)))
struct HostConversationWireTests {
    @Test(arguments: [Int?.none, 0, 2])
    func managedCreateRefusesUnadvertisedSurfaceLifecycleBeforeSend(revision: Int?) async throws {
        let peer = try ScriptedHostPeer(supportsConversation: [true], managed: true,
                                        surfaceLifecycleRevision: revision)
        defer { peer.stop() }
        let client = RemoteTerminalHost(paths: peer.paths)
        await #expect(throws: TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)) {
            _ = try await client.createConversation(.init(workingDirectory: "/tmp"))
        }
        #expect(peer.count("createConversation") == 0)
        #expect(await client.runtimeInfo()?.supportsSurfaceLifecycle == false)
        await client.disconnect()
    }

    @Test func managedCreatePreservesCallerOperationIdentity() async throws {
        let peer = try ScriptedHostPeer(supportsConversation: [true], managed: true,
                                        surfaceLifecycleRevision: 1)
        defer { peer.stop() }
        let client = RemoteTerminalHost(paths: peer.paths)
        let operation = UUID()
        let request = OpenCodeConversationRequest(workingDirectory: "/tmp")
        _ = try await client.createConversation(request, operationID: operation)
        _ = try await client.createConversation(request, operationID: operation)
        #expect(peer.count("createConversation", matching: { $0.id == operation }) == 2)
        #expect(await client.runtimeInfo()?.supportsSurfaceLifecycle == true)
        await client.disconnect()
    }

    @Test(arguments: [Int?.none, 0, 2])
    func nativeRestorationRejectsOlderParticipatingOwnerBeforeRequest(revision: Int?) async throws {
        let peer = try ScriptedHostPeer(supportsConversation: [true], managed: true,
                                        surfaceLifecycleRevision: revision)
        defer { peer.stop() }
        let client = RemoteTerminalHost(paths: peer.paths)
        var launch = OpenCodeLaunchContext(workingDirectory: "/tmp", home: "/tmp")
        launch.profile = .v2_1_4; launch.reportedVersion = "2.2.5"
        let restoration = try HostConversationRestoration(launch: launch, configuration: nil,
                                                          tabs: [.init("ses-root")], selected: .init("ses-root"))
        await #expect(throws: TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)) {
            _ = try await client.reviewForUpgrade(recordID: SessionRecordID(),
                                                    restoration: .openCodeConversation(restoration))
        }
        #expect(peer.requests(on: 1).allSatisfy {
            if case .hello = $0.request.operation { return true }
            return false
        })
        await client.disconnect()
    }

    @Test func helloAdvertisesRevision() async throws {
        let fixture = try await BareHostFixture.make()
        let owner = RemoteTerminalHost(paths: fixture.paths)
        try await withFixture(fixture, owner: owner) {
            #expect(await owner.conversationCapability())
            #expect(await owner.runtimeInfo()?.openCodeConversationRevision == 1)
            #expect(await owner.runtimeInfo()?.supportsConversation == true)
            let without = HostHello(version: HostHello.version, hostID: UUID(), generation: UUID())
            let with = HostHello(version: HostHello.version, hostID: UUID(), generation: UUID(),
                                 openCodeLaunchRevision: 5, openCodeSharedServiceRevision: 1,
                                 openCodeConversationRevision: 1)
            #expect(!without.supportsConversation)
            #expect(with.supportsConversation)
        }
    }

    @Test func liveHelloAdvertisesAutomationCatalogueAndDispatch() async throws {
        let fixture = try await BareHostFixture.make()
        let owner = RemoteTerminalHost(paths: fixture.paths)
        try await withFixture(fixture, owner: owner) {
            _ = await owner.sessions()
            let info = try #require(await owner.runtimeInfo())
            #expect(info.openCodeAutomationsRevision == 1)
            #expect(info.supportsOpenCodeAutomations)
            let response = await owner.openCodeAutomation(.catalogue(.all))
            guard case .catalogue(let catalogue) = response else {
                Issue.record("expected catalogue, got \(response)")
                return
            }
            #expect(catalogue.services.isEmpty)
            #expect(catalogue.hosts.first?.host.hostID == fixture.host.hostID)
            #expect(catalogue.hosts.first?.host.hostGeneration == fixture.host.generation)
        }
    }

    @Test func olderHostHelloReportsUnsupported() async throws {
        let peer = try SyntheticHostPeer(mode: .legacy)
        defer { peer.stop() }
        let client = RemoteTerminalHost(paths: peer.paths)
        #expect(await client.conversationCapability() == false)
        #expect(await client.runtimeInfo()?.openCodeConversationRevision == nil)
        #expect(await client.sessions().isEmpty)
        await #expect(throws: TerminalHostError.launchFailed(OpenCodeLaunchIssue.olderHost.rawValue)) {
            _ = try await client.createConversation(
                OpenCodeConversationRequest(workingDirectory: peer.directory)
            )
        }
        // An older Host can never carry the native attach path. Its explicit upgrade reason
        // stays distinct from a temporary transport loss.
        await #expect(throws: TerminalHostError.launchFailed(OpenCodeLaunchIssue.olderHost.rawValue)) {
            _ = try await client.attachConversation(TerminalSessionID())
        }
        #expect(!peer.operations.contains("createConversation"))
        #expect(!peer.operations.contains("attachConversation"))
        #expect(peer.operations.contains("hello"))
        #expect(peer.operations.contains("list"))
        await client.disconnect()
    }

    @Test func helloAndRuntimeInfoAgreeOn225LaunchCapability() async throws {
        let fixture = try await BareHostFixture.make()
        let owner = RemoteTerminalHost(paths: fixture.paths)
        try await withFixture(fixture, owner: owner) {
            _ = await owner.sessions() // establish the Hello before reading its snapshot
            let info = try #require(await owner.runtimeInfo())
            let hello = HostHello(version: HostHello.version, hostID: info.hostID ?? UUID(), generation: info.generation ?? UUID(),
                                  openCodeTabAttentionRevision: info.openCodeTabAttentionRevision,
                                  openCodeNativeTabsRevision: info.openCodeNativeTabsRevision,
                                  openCodeLaunchRevision: info.openCodeLaunchRevision,
                                  repositoryRevision: info.repositoryRevision,
                                  worktreeRevision: info.worktreeRevision,
                                  openCodeSharedServiceRevision: info.openCodeSharedServiceRevision,
                                  openCodeConversationRevision: info.openCodeConversationRevision,
                                  buildIdentity: info.buildIdentity)
            // Launch 7 is the current policy; conversation attach keeps its launch >= 5
            // minimum and remains revision 1, as do tabs. None of these is the provider
            // release number.
            #expect(info.openCodeLaunchRevision == 7)
            #expect(info.openCodeConversationRevision == 1)
            #expect(info.openCodeNativeTabsRevision == 1)
            #expect(hello.supportsConversation == info.supportsConversation)
            #expect(info.supportsConversation)
            try hello.validateDiscovery(.createConversation(OpenCodeConversationRequest(workingDirectory: "/tmp")))
            // An older Host that advertises conversation 1 but not launch 5 cannot authorize the
            // native create path or claim runtime eligibility.
            let stale = HostHello(version: HostHello.version, hostID: UUID(), generation: UUID(),
                                  openCodeLaunchRevision: 3, openCodeConversationRevision: 1)
            #expect(!stale.supportsConversation)
            #expect(!HostRuntimeInfo(buildIdentity: nil, openCodeLaunchRevision: 3,
                                     openCodeConversationRevision: 1).supportsConversation)
            #expect(!HostRuntimeInfo(buildIdentity: nil, openCodeLaunchRevision: 5,
                                     openCodeConversationRevision: nil).supportsConversation)
        }
    }

    private func listedConversation(_ root: HarnessSessionID, version: String, surface: OpenCodeSurface?,
                                    id: TerminalSessionID = TerminalSessionID()) -> TerminalSession {
        var launch = OpenCodeLaunchContext(workingDirectory: "/tmp", home: "/tmp")
        launch.profile = .v2_1_4; launch.reportedVersion = version
        let resume = OpenCodeResumeContext(sessionID: root, launch: launch, evidence: .managedResume)
        return TerminalSession(
            id: id, title: "Retained", workingDirectory: "/tmp", harness: .opencode, process: .exited(code: 0),
            openCodeResume: surface == .conversation || version != "2.1.4" ? resume : resume,
            surface: surface
        )
    }

    @Test func nativeCreateRequiresLaunchFiveAndConversationOneBeforeSend() async throws {
        // Launch 3 + conversation 1: the attach wire exists but the exact-2.2.5 create gate does not.
        let stale = try ScriptedHostPeer(supportsConversation: [true], launchRevisions: [3])
        defer { stale.stop() }
        let oldClient = RemoteTerminalHost(paths: stale.paths)
        await #expect(throws: TerminalHostError.launchFailed(OpenCodeLaunchIssue.olderHost.rawValue)) {
            _ = try await oldClient.createConversation(OpenCodeConversationRequest(workingDirectory: "/tmp"))
        }
        #expect(stale.count("createConversation") == 0)
        await oldClient.disconnect()

        // Launch 5 without conversation revision 1 is likewise not a native create authority.
        let noAttach = try ScriptedHostPeer(supportsConversation: [false], launchRevisions: [5])
        defer { noAttach.stop() }
        let noAttachClient = RemoteTerminalHost(paths: noAttach.paths)
        await #expect(throws: TerminalHostError.launchFailed(OpenCodeLaunchIssue.olderHost.rawValue)) {
            _ = try await noAttachClient.createConversation(OpenCodeConversationRequest(workingDirectory: "/tmp"))
        }
        #expect(noAttach.count("createConversation") == 0)
        await noAttachClient.disconnect()

        // Launch 5 + conversation 1 sends only after confirming the same connection.
        let current = try ScriptedHostPeer(supportsConversation: [true], launchRevisions: [5])
        defer { current.stop() }
        let client = RemoteTerminalHost(paths: current.paths)
        let created = try await client.createConversation(OpenCodeConversationRequest(workingDirectory: "/tmp"))
        #expect(created.surface == .conversation)
        #expect(current.count("createConversation") == 1)
        #expect(await client.runtimeInfo()?.supportsConversation == true)
        await client.disconnect()
    }

    @Test func nativeCreateRechecksReplacementConnectionCapabilitiesBeforeSend() async throws {
        // The first connection is native-capable; its replacement advertises neither launch 5
        // nor an attach revision. A cached runtime snapshot cannot authorize the second send.
        let peer = try ScriptedHostPeer(supportsConversation: [true, false], launchRevisions: [5, 3])
        defer { peer.stop() }
        let client = RemoteTerminalHost(paths: peer.paths)
        do {
            let id = TerminalSessionID()
            let attachment = try await client.attachConversation(id)
            let probe = ConversationProbe(stream: attachment.updates)
            try await eventually { probe.latestState != nil }
            let before = try #require(await client.runtimeInfo()?.generation)
            peer.dropCurrentConnection()
            try await eventually(.seconds(10)) {
                _ = await client.sessions()
                return await client.runtimeInfo()?.generation != before
            }
            await #expect(throws: TerminalHostError.launchFailed(OpenCodeLaunchIssue.olderHost.rawValue)) {
                _ = try await client.createConversation(OpenCodeConversationRequest(workingDirectory: "/tmp"))
            }
            #expect(peer.count(on: 2, "createConversation") == 0)
            #expect(peer.count("createConversation") == 0)
            await client.disconnect()
        } catch {
            await client.disconnect()
            throw error
        }
    }

    @Test func revision5HostNeverReceivesA24Recovery() async throws {
        let id = TerminalSessionID()
        let record = listedConversation(HarnessSessionID("ses-24"), version: "2.4.0", surface: nil, id: id)
        let peer = try ScriptedHostPeer(supportsConversation: [true], launchRevisions: [5], listedRecords: [record])
        defer { peer.stop() }
        let client = RemoteTerminalHost(paths: peer.paths)
        await #expect(throws: TerminalHostError.launchFailed(OpenCodeLaunchIssue.olderHost.rawValue)) {
            _ = try await client.recover(id, configuration: nil, operationID: UUID(), target: nil)
        }
        #expect(peer.count("recover") == 0)
        await client.disconnect()
    }

    @Test func revision5HostAcceptsA23Recovery() async throws {
        let id = TerminalSessionID()
        let record = listedConversation(HarnessSessionID("ses-23"), version: "2.3.0", surface: nil, id: id)
        let peer = try ScriptedHostPeer(supportsConversation: [true], launchRevisions: [5], listedRecords: [record])
        defer { peer.stop() }
        let client = RemoteTerminalHost(paths: peer.paths)
        _ = try await client.recover(id, configuration: nil, operationID: UUID(), target: nil)
        #expect(peer.count("recover") == 1)
        await client.disconnect()
    }

    @Test(arguments: ["2.2.6", "2.2.7", "2.2.99", "2.3.2", "2.4.2"])
    func revision5HostRejectsUnverifiedConversationRecoveryBeforeSend(version: String) async throws {
        // Launch revision 5 admits these TUI releases, but its native conversation
        // admission is frozen at the exact 2.2.5 evidence. A retained conversation
        // must not cross the list/channel/generation fence into a recover send.
        let id = TerminalSessionID()
        let record = listedConversation(HarnessSessionID("ses-\(version)"), version: version,
                                        surface: .conversation, id: id)
        let peer = try ScriptedHostPeer(supportsConversation: [true], launchRevisions: [5],
                                        listedRecords: [record])
        defer { peer.stop() }
        let client = RemoteTerminalHost(paths: peer.paths)
        await #expect(throws: TerminalHostError.launchFailed(OpenCodeLaunchIssue.olderHost.rawValue)) {
            _ = try await client.recover(id, configuration: nil, operationID: UUID(), target: nil)
        }
        #expect(peer.count("list") == 1)
        #expect(peer.count("recover") == 0)
        await client.disconnect()
    }

    @Test(arguments: ["2.2.6", "2.2.99", "2.3.2", "2.4.2"])
    func revision6HostRejectsUnverifiedConversationRecoveryBeforeSend(version: String) async throws {
        // Revision 6's minor list stays frozen at exact 2.2.5/2.2.7; exact 2.2.7 is
        // admitted beside 2.2.5 after Task B #99 static evidence review at MuxHaven
        // commit 1e0f86968af3b41960af8e06ca87eedfa887bc66 and Host projection+retry 48
        // passing. No other stable patch is inferred from a compatible launch, and the
        // 2.4 line stays closed here even though revision 7 admits it.
        let id = TerminalSessionID()
        let record = listedConversation(HarnessSessionID("ses-\(version)"), version: version,
                                        surface: .conversation, id: id)
        let peer = try ScriptedHostPeer(supportsConversation: [true], launchRevisions: [6],
                                        listedRecords: [record])
        defer { peer.stop() }
        let client = RemoteTerminalHost(paths: peer.paths)
        await #expect(throws: TerminalHostError.launchFailed(OpenCodeLaunchIssue.olderHost.rawValue)) {
            _ = try await client.recover(id, configuration: nil, operationID: UUID(), target: nil)
        }
        #expect(peer.count("recover") == 0)
        await client.disconnect()
    }

    @Test func unverifiedConversationRecoveryStillHonoursListGenerationFence() async throws {
        // The list/channel/generation fence runs before policy admission. A stale list
        // must report notRunning even when the record's release is also unverified.
        let id = TerminalSessionID()
        let record = listedConversation(HarnessSessionID("ses-fence"), version: "2.4.2",
                                        surface: .conversation, id: id)
        let peer = try ScriptedHostPeer(supportsConversation: [true], launchRevisions: [6],
                                        listedRecords: [record], staleListGeneration: true)
        defer { peer.stop() }
        let client = RemoteTerminalHost(paths: peer.paths, catalogueDirectory: nil)
        await #expect(throws: TerminalHostError.notRunning) {
            _ = try await client.recover(id, configuration: nil, operationID: UUID(), target: nil)
        }
        #expect(peer.count("list") == 1)
        #expect(peer.count("recover") == 0)
        await client.disconnect()
    }

    @Test func revision6HostAcceptsExact227ConversationRecovery() async throws {
        // Task B #99 admits canonical exact 2.2.7 beside 2.2.5 on the conversation-capable
        // revision; the native recover path must reach the Host unchanged.
        let id = TerminalSessionID()
        let record = listedConversation(HarnessSessionID("ses-227"), version: "2.2.7",
                                        surface: .conversation, id: id)
        let peer = try ScriptedHostPeer(supportsConversation: [true], launchRevisions: [6],
                                        listedRecords: [record])
        defer { peer.stop() }
        let client = RemoteTerminalHost(paths: peer.paths)
        _ = try await client.recover(id, configuration: nil, operationID: UUID(), target: nil)
        #expect(peer.count("recover") == 1)
        await client.disconnect()
    }

    @Test func revision6HostAcceptsHistoricalConversationRecovery() async throws {
        // The exact 2.2.5 baseline remains admitted as an existing resumed session.
        let id = TerminalSessionID()
        let record = listedConversation(HarnessSessionID("ses-225"), version: "2.2.5",
                                        surface: .conversation, id: id)
        let peer = try ScriptedHostPeer(supportsConversation: [true], launchRevisions: [6],
                                        listedRecords: [record])
        defer { peer.stop() }
        let client = RemoteTerminalHost(paths: peer.paths)
        _ = try await client.recover(id, configuration: nil, operationID: UUID(), target: nil)
        #expect(peer.count("recover") == 1)
        await client.disconnect()
    }

    @Test func recoveryListAwaitRevalidatesConnectionHelloAndGenerationBeforeSend() async throws {
        // A list reply carrying another generation is not authority for a later recover send.
        let id = TerminalSessionID()
        let record = listedConversation(HarnessSessionID("ses-retained"), version: "2.2.5", surface: .conversation, id: id)
        let peer = try ScriptedHostPeer(supportsConversation: [true], launchRevisions: [5],
                                        listedRecords: [record], staleListGeneration: true)
        defer { peer.stop() }
        let client = RemoteTerminalHost(paths: peer.paths, catalogueDirectory: nil)
        do {
            await #expect(throws: TerminalHostError.notRunning) {
                _ = try await client.recover(id, configuration: nil, operationID: UUID(), target: nil)
            }
            #expect(peer.count("list") == 1)
            #expect(peer.count("recover") == 0)
            await client.disconnect()
        } catch {
            await client.disconnect()
            throw error
        }
        withExtendedLifetime(record) {}
    }

    @Test func newConversationRecoveryDoesNotReuseHistoricalVersionGate() async throws {
        // A historical 2.1.4 record or explicit target cannot lower the new-conversation gate.
        for version in ["2.1.4", "2.2.0"] {
            let id = TerminalSessionID()
            let record = listedConversation(HarnessSessionID("ses-old"), version: version, surface: nil, id: id)
            let stale = try ScriptedHostPeer(supportsConversation: [true], launchRevisions: [3], listedRecords: [record])
            defer { stale.stop() }
            let client = RemoteTerminalHost(paths: stale.paths)
            await #expect(throws: TerminalHostError.launchFailed(OpenCodeLaunchIssue.olderHost.rawValue)) {
                _ = try await client.recover(id, configuration: nil, operationID: UUID(), target: nil, newConversation: true)
            }
            #expect(stale.count("recover") == 0)
            await client.disconnect()
        }
        let id = TerminalSessionID()
        let current = try ScriptedHostPeer(supportsConversation: [true], launchRevisions: [5],
                                           listedRecords: [listedConversation(HarnessSessionID("ses-old"), version: "2.2.0", surface: nil, id: id)])
        defer { current.stop() }
        let client = RemoteTerminalHost(paths: current.paths)
        _ = try await client.recover(id, configuration: nil, operationID: UUID(), target: nil, newConversation: true)
        #expect(current.count("recover", matching: { if case .recover(_, _, _, let newConversation) = $0.operation { newConversation } else { false } }) == 1)
        await client.disconnect()
    }

    @Test func historicalConversationRecoveryRequiresNativeCapabilityBeforeSend() async throws {
        let id = TerminalSessionID()
        let record = listedConversation(HarnessSessionID("ses-conversation"), version: "2.2.5", surface: .conversation, id: id)
        // Launch 5 but no attach revision: a retained conversation can recover into a native
        // surface, so the conversation capability must also be present before transmission.
        let noAttach = try ScriptedHostPeer(supportsConversation: [false], launchRevisions: [5], listedRecords: [record])
        defer { noAttach.stop() }
        let first = RemoteTerminalHost(paths: noAttach.paths)
        await #expect(throws: TerminalHostError.launchFailed(OpenCodeLaunchIssue.olderHost.rawValue)) {
            _ = try await first.recover(id, configuration: nil, operationID: UUID(), target: nil)
        }
        #expect(noAttach.count("recover") == 0)
        await first.disconnect()

        // Launch 3 cannot send the exact 2.2.5 native path either.
        let stale = try ScriptedHostPeer(supportsConversation: [true], launchRevisions: [3], listedRecords: [record])
        defer { stale.stop() }
        let second = RemoteTerminalHost(paths: stale.paths)
        await #expect(throws: TerminalHostError.launchFailed(OpenCodeLaunchIssue.olderHost.rawValue)) {
            _ = try await second.recover(id, configuration: nil, operationID: UUID(), target: nil)
        }
        #expect(stale.count("recover") == 0)
        await second.disconnect()

        let current = try ScriptedHostPeer(supportsConversation: [true], launchRevisions: [5], listedRecords: [record])
        defer { current.stop() }
        let third = RemoteTerminalHost(paths: current.paths)
        _ = try await third.recover(id, configuration: nil, operationID: UUID(), target: nil)
        #expect(current.count("recover") == 1)
        await third.disconnect()
    }

    @Test func retained24ConversationRecoveryRequiresRevisionSevenBeforeSend() async throws {
        // Revision 6 admits the 2.4 TUI but keeps the native conversation closed; the
        // saved release must not reach it. Revision 7 admits the same record.
        for (revision, expectedSends) in [(6, 0), (7, 1)] {
            let id = TerminalSessionID()
            let record = listedConversation(HarnessSessionID("ses-native24"), version: "2.4.0",
                                            surface: .conversation, id: id)
            let peer = try ScriptedHostPeer(supportsConversation: [true], launchRevisions: [revision],
                                            listedRecords: [record])
            defer { peer.stop() }
            let client = RemoteTerminalHost(paths: peer.paths)
            if revision == 6 {
                await #expect(throws: TerminalHostError.launchFailed(OpenCodeLaunchIssue.olderHost.rawValue)) {
                    _ = try await client.recover(id, configuration: nil, operationID: UUID(), target: nil)
                }
            } else {
                _ = try await client.recover(id, configuration: nil, operationID: UUID(), target: nil)
            }
            #expect(peer.count("recover") == expectedSends)
            await client.disconnect()
        }
    }

    @Test func unverifiedNativeVersionsStayClosedBeforeSend() async throws {
        // 2.3 is still not admitted natively, and a suffix never matches the minor.
        for version in ["2.3.0", "2.4.0-beta", "2.5.0"] {
            let id = TerminalSessionID()
            let record = listedConversation(HarnessSessionID("ses-closed"), version: version,
                                            surface: .conversation, id: id)
            let peer = try ScriptedHostPeer(supportsConversation: [true], launchRevisions: [7],
                                            listedRecords: [record])
            defer { peer.stop() }
            let client = RemoteTerminalHost(paths: peer.paths)
            await #expect(throws: TerminalHostError.launchFailed(OpenCodeLaunchIssue.olderHost.rawValue)) {
                _ = try await client.recover(id, configuration: nil, operationID: UUID(), target: nil)
            }
            #expect(peer.count("recover") == 0)
            await client.disconnect()
        }
    }

    @Test func recoveryListDisconnectBeforeTransmissionHasNoAgedAuthority() async throws {
        // The identity-list read for recovery is in flight on a native-capable connection.
        // The transport drops before its reply is delivered, so a stale list/cached record
        // cannot authorize a recover send under the lost attribution.
        let id = TerminalSessionID()
        let peer = try ScriptedHostPeer(supportsConversation: [true], launchRevisions: [5],
            listedRecords: [listedConversation(HarnessSessionID("ses-r"), version: "2.2.5",
                                               surface: .conversation, id: id)])
        defer { peer.stop() }
        let client = RemoteTerminalHost(paths: peer.paths)
        do {
            _ = await client.sessions() // establish the native-capable hello
            peer.holdNext("list")
            let recovery = Task {
                try await client.recover(id, configuration: nil, operationID: UUID(), target: nil)
            }
            try await eventually { peer.count("list") == 1 }
            peer.dropCurrentConnection()
            await #expect(throws: (any Error).self) { _ = try await recovery.value }
            // The held reply was abandoned with its closed connection, and no recover
            // request under the stale record was ever transmitted.
            #expect(peer.count("recover") == 0)
            await client.disconnect()
        } catch {
            await client.disconnect()
            throw error
        }
    }

    @Test func exactAttributedTUIRecoveryRetainsLegacyGate() async throws {
        // A genuinely attributed ordinary older TUI keeps its own 2.2.0 launch-3 gate.
        let id = TerminalSessionID()
        let record = listedConversation(HarnessSessionID("ses-tui"), version: "2.2.0", surface: nil, id: id)
        let peer = try ScriptedHostPeer(supportsConversation: [true], launchRevisions: [3], listedRecords: [record])
        defer { peer.stop() }
        let client = RemoteTerminalHost(paths: peer.paths)
        _ = try await client.recover(id, configuration: nil, operationID: UUID(), target: nil)
        #expect(peer.count("recover") == 1)
        await client.disconnect()
    }

    @Test func cachedRecordAbsentFromCurrentListCannotAuthorizeRecovery() async throws {
        // A saved catalogue is display metadata, not evidence from the current Host.
        // The launch-3 Host lists no record for this ID, so the cached 2.2.0 attribution
        // must not lower the launch gate or produce a recover transmission.
        let base = try makeBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let catalogue = base.appendingPathComponent("db")
        let store = try SessionStore(directory: catalogue)
        let id = TerminalSessionID()
        let cachedRecord = listedConversation(HarnessSessionID("ses-cached"), version: "2.2.0",
                                             surface: nil, id: id)
        try store.save(RetainedSession(generation: UUID(), terminal: cachedRecord))
        #expect(try store.record(terminalID: id) != nil)

        let peer = try ScriptedHostPeer(supportsConversation: [true], launchRevisions: [3], listedRecords: [])
        defer { peer.stop() }
        let client = RemoteTerminalHost(paths: peer.paths, catalogueDirectory: catalogue)
        await #expect(throws: TerminalHostError.unknownTerminal) {
            _ = try await client.recover(id, configuration: nil, operationID: UUID(), target: nil)
        }
        #expect(peer.count("list") == 1)
        #expect(peer.count("recover") == 0)
        // Refusing a stale attribution must not delete the saved record used for
        // offline catalogue display.
        #expect(try store.record(terminalID: id)?.terminal.openCodeResume?.launch.reportedVersion == "2.2.0")
        await client.disconnect()
    }

    @Test func olderHostRetainsListAttachAndOrdinaryInput() async throws {
        // Launch 3 + conversation 1 is an older-managed Host: every ordinary path stays usable.
        let peer = try ScriptedHostPeer(supportsConversation: [true], launchRevisions: [3])
        defer { peer.stop() }
        let client = RemoteTerminalHost(paths: peer.paths)
        do {
            let catalogue = await client.sessions()
            #expect(catalogue.isEmpty)
            let created = try await client.create(TerminalLaunchSpec(
                executable: "/bin/cat", workingDirectory: "/tmp", title: "fixture", harness: .shell
            ))
            #expect(peer.count("create") == 1)
            let attachment = try await client.attach(created.id)
            #expect(attachment.controlling)
            try await client.sendInput([1, 2, 3], to: created.id)
            #expect(peer.count("input") == 1)
            // Never an implicit conversation opcode or Host replacement action.
            #expect(peer.count("createConversation") == 0)
            #expect(peer.count("stopIfIdle") == 0)
            await client.disconnect()
        } catch {
            await client.disconnect()
            throw error
        }
    }

    @Test func attachStreamsSnapshotThenUpdates() async throws {
        let fixture = try await WireHostFixture.make()
        let owner = RemoteTerminalHost(paths: fixture.paths)
        try await withFixture(fixture, clients: [owner]) {
            let created = try await owner.createConversation(
                OpenCodeConversationRequest(workingDirectory: fixture.directory)
            )
            let attachment = try await owner.attachConversation(created.id)
            let probe = fixture.probe(stream: attachment.updates)
            #expect(attachment.controlling)
            try await eventually { probe.latestState != nil }
            #expect(probe.firstUpdateIsSnapshot)
            #expect(probe.packetCount >= 1)
            let before = probe.snapshotCount
            try await owner.performConversationAction(
                created.id, attachmentID: attachment.id, requestSequence: 1,
                action: .send(text: "hello", files: [], requestID: UUID())
            )
            try await eventually(.seconds(15)) {
                probe.latestState?.sessionID == HarnessSessionID("ses_home")
            }
            #expect(probe.snapshotCount > before)
            #expect(probe.snapshotCount >= 2)
            await owner.detach(attachment.id)
            await owner.disconnect()
            let live = await fixture.host.sessions().filter(\.process.isLive)
            #expect(live.count == 1)
        }
    }

    @Test func updateSequenceGapReattaches() async throws {
        let peer = try SyntheticHostPeer(mode: .gap)
        defer { peer.stop() }
        let client = RemoteTerminalHost(paths: peer.paths)
        let attachment = try await client.attachConversation(TerminalSessionID())
        let probe = ConversationProbe(stream: attachment.updates)
        try await eventually { probe.latestState?.sessionID == HarnessSessionID("ses_gap_first") }
        try await eventually(.seconds(5)) {
            probe.latestState?.sessionID == HarnessSessionID("ses_gap_second")
        }
        try await eventually { peer.attachmentRequests == 2 }
        #expect(peer.detachRequests >= 1) // cancel closes the gapped attachment by request identity
        #expect(peer.terminationRequests == 0)
        let seen = probe.sessionIDs
        #expect(seen.contains(HarnessSessionID("ses_gap_first")))
        #expect(seen.contains(HarnessSessionID("ses_gap_second")))
        #expect(!seen.contains(HarnessSessionID("ses_gap_skipped")))
        #expect(peer.lastBehaviour == "snapshot-after-reattach")
        await client.disconnect()
    }

    @Test func secondClientCannotActWithoutControl() async throws {
        let fixture = try await WireHostFixture.make()
        let owner = RemoteTerminalHost(paths: fixture.paths)
        let viewer = RemoteTerminalHost(paths: fixture.paths)
        try await withFixture(fixture, clients: [owner, viewer]) {
            let created = try await owner.createConversation(
                OpenCodeConversationRequest(workingDirectory: fixture.directory)
            )
            let owned = try await owner.attachConversation(created.id)
            let viewed = try await viewer.attachConversation(created.id)
            let ownerProbe = fixture.probe(stream: owned.updates)
            let viewerProbe = fixture.probe(stream: viewed.updates)
            #expect(owned.controlling)
            #expect(!viewed.controlling)
            try await eventually { ownerProbe.latestState != nil && viewerProbe.latestState != nil }
            await #expect(throws: TerminalHostError.launchFailed(readOnlyConversationReason)) {
                try await viewer.performConversationAction(
                    created.id, attachmentID: viewed.id, requestSequence: 1,
                    action: .send(text: "viewer", files: [], requestID: UUID())
                )
            }
            #expect(try promptCount(fixture) == 0)
            try await owner.performConversationAction(
                created.id, attachmentID: owned.id, requestSequence: 2,
                action: .send(text: "owner", files: [], requestID: UUID())
            )
            #expect(try promptCount(fixture) == 1)
            let session = HarnessSessionID("ses_home")
            await #expect(throws: TerminalHostError.launchFailed(readOnlyConversationReason)) {
                _ = try await viewer.conversationToolDetail(
                    created.id, session: session, messageID: "msg_a", toolID: "tool_1"
                )
            }
            await #expect(throws: TerminalHostError.launchFailed(readOnlyConversationReason)) {
                _ = try await viewer.conversationFiles(created.id, query: "schema")
            }
            await #expect(throws: TerminalHostError.launchFailed(readOnlyConversationReason)) {
                try await viewer.loadOlderConversation(created.id, session: session)
            }
            await #expect(throws: TerminalHostError.launchFailed(readOnlyConversationReason)) {
                try await viewer.performConversationAction(
                    created.id, attachmentID: viewed.id, requestSequence: 3,
                    action: .interrupt
                )
            }
        }
    }

    @Test func takeControlAllowsAction() async throws {
        let fixture = try await WireHostFixture.make()
        let owner = RemoteTerminalHost(paths: fixture.paths)
        let viewer = RemoteTerminalHost(paths: fixture.paths)
        try await withFixture(fixture, clients: [owner, viewer]) {
            let created = try await owner.createConversation(
                OpenCodeConversationRequest(workingDirectory: fixture.directory)
            )
            let owned = try await owner.attachConversation(created.id)
            let viewed = try await viewer.attachConversation(created.id)
            let ownerProbe = fixture.probe(stream: owned.updates)
            let viewerProbe = fixture.probe(stream: viewed.updates)
            try await eventually { ownerProbe.latestState != nil && viewerProbe.latestState != nil }
            try await viewer.takeControl(created.id)
            #expect(try promptCount(fixture) == 0)
            try await viewer.performConversationAction(
                created.id, attachmentID: viewed.id, requestSequence: 4,
                action: .send(text: "taken", files: [], requestID: UUID())
            )
            #expect(try promptCount(fixture) == 1)
            await #expect(throws: TerminalHostError.launchFailed(readOnlyConversationReason)) {
                try await owner.performConversationAction(
                    created.id, attachmentID: owned.id, requestSequence: 5,
                    action: .send(text: "stale", files: [], requestID: UUID())
                )
            }
        }
    }

    @Test func duplicateActionSequenceSchedulesOncePerAttachment() async throws {
        let fixture = try await WireHostFixture.make()
        let owner = RemoteTerminalHost(paths: fixture.paths)
        let viewer = RemoteTerminalHost(paths: fixture.paths)
        try await withFixture(fixture, clients: [owner, viewer]) {
            let created = try await owner.createConversation(
                OpenCodeConversationRequest(workingDirectory: fixture.directory)
            )
            let owned = try await owner.attachConversation(created.id)
            let viewed = try await viewer.attachConversation(created.id)
            let ownerProbe = fixture.probe(stream: owned.updates)
            let viewerProbe = fixture.probe(stream: viewed.updates)
            try await eventually { ownerProbe.latestState != nil && viewerProbe.latestState != nil }
            let action = OpenCodeConversationAction.send(
                text: "same sequence", files: [], requestID: UUID()
            )
            try await owner.performConversationAction(
                created.id, attachmentID: owned.id, requestSequence: 7, action: action
            )
            try await owner.performConversationAction(
                created.id, attachmentID: owned.id, requestSequence: 7, action: action
            )
            #expect(try promptCount(fixture) == 1)
            try await viewer.takeControl(created.id)
            try await viewer.performConversationAction(
                created.id, attachmentID: viewed.id, requestSequence: 7, action: action
            )
            try await viewer.performConversationAction(
                created.id, attachmentID: viewed.id, requestSequence: 7, action: action
            )
            // The same sequence is independent on the second real attachment.
            #expect(try promptCount(fixture) == 2)
        }
    }

    @Test func detachReleasesStreamWithoutEndingSurface() async throws {
        let fixture = try await WireHostFixture.make()
        let owner = RemoteTerminalHost(paths: fixture.paths)
        try await withFixture(fixture, clients: [owner]) {
            let created = try await owner.createConversation(
                OpenCodeConversationRequest(workingDirectory: fixture.directory)
            )
            let attachment = try await owner.attachConversation(created.id)
            let probe = fixture.probe(stream: attachment.updates)
            try await eventually { probe.latestState != nil }
            await owner.detach(attachment.id)
            try await eventually { probe.finished }
            let liveAfterDetach = await fixture.host.sessions().first { $0.id == created.id }
            #expect(liveAfterDetach?.process.isLive == true)
            #expect(try promptCount(fixture) == 0)
            let reattached = try await owner.attachConversation(created.id)
            let reattachedProbe = fixture.probe(stream: reattached.updates)
            try await eventually { reattachedProbe.latestState != nil }
            #expect(reattached.controlling)
            await owner.disconnect()
            try await eventually { await fixture.host.sessions().first?.process.isLive == true }
            #expect(try fixture.fixture.events().contains { $0.hasPrefix("interrupt:") } == false)
        }
    }
    @Test func largeReplySnapshotRoundTrips() async throws {
        let bytes = 2 << 20
        let fixture = try await WireHostFixture.make(wireTextBytes: bytes)
        let owner = RemoteTerminalHost(paths: fixture.paths)
        try await withFixture(fixture, clients: [owner]) {
            let created = try await owner.createConversation(
                OpenCodeConversationRequest(workingDirectory: fixture.directory)
            )
            let attachment = try await owner.attachConversation(created.id)
            let probe = fixture.probe(stream: attachment.updates)
            try await eventually { probe.latestState != nil }
            try await owner.performConversationAction(
                created.id, attachmentID: attachment.id, requestSequence: 1,
                action: .send(text: "large", files: [], requestID: UUID())
            )
            try await eventually(.seconds(25)) {
                guard let entries = probe.latestState?.entries else { return false }
                return entries.contains { entry in
                    guard entry.messageID == "msg_a", case .text(let text) = entry.kind else { return false }
                    return text.utf8.count == bytes + 3
                }
            }
            let state = try #require(probe.latestState)
            let entry = state.entries.first { $0.messageID == "msg_a" }
            let text = try #require(entry)
            guard case .text(let value) = text.kind else {
                Issue.record("expected the assistant text entry")
                return
            }
            #expect(value.utf8.count == bytes + 3)
            await owner.detach(attachment.id)
        }
    }

    @Test func transcriptNeverEntersCatalogueJSON() async throws {
        let fixture = try await WireHostFixture.make()
        let owner = RemoteTerminalHost(paths: fixture.paths)
        try await withFixture(fixture, clients: [owner]) {
            let created = try await owner.createConversation(
                OpenCodeConversationRequest(workingDirectory: fixture.directory)
            )
            let attachment = try await owner.attachConversation(created.id)
            let probe = fixture.probe(stream: attachment.updates)
            try await eventually { probe.latestState != nil }
            try await owner.performConversationAction(
                created.id, attachmentID: attachment.id, requestSequence: 1,
                action: .send(text: "hello", files: [], requestID: UUID())
            )
            let marker = "Wire transcript sentinel"
            try await eventually(.seconds(15)) {
                probe.latestState?.entries.contains {
                    if case .text(let text) = $0.kind { return text.contains(marker) }
                    return false
                } == true
            }
            let catalogue = await fixture.host.sessions()
            let encoded = String(decoding: try JSONEncoder().encode(catalogue), as: UTF8.self)
            let stored = String(decoding: try JSONEncoder().encode(try fixture.store.page()), as: UTF8.self)
            #expect(!encoded.contains(marker))
            #expect(!stored.contains(marker))
            #expect(!encoded.contains("question"))
            #expect(try !fixture.fixture.events().contains { $0.contains(marker) })
            await owner.detach(attachment.id)
        }
    }

    @Test func messageFactsFootersAndUnsupportedFormsRoundTrip() async throws {
        let fixture = try await WireHostFixture.make()
        let owner = RemoteTerminalHost(paths: fixture.paths)
        try await withFixture(fixture, clients: [owner]) {
            let created = try await owner.createConversation(
                OpenCodeConversationRequest(workingDirectory: fixture.directory)
            )
            let attachment = try await owner.attachConversation(created.id)
            let stateProbe = fixture.probe(stream: attachment.updates)
            try await eventually { stateProbe.latestState != nil }
            try await owner.performConversationAction(
                created.id, attachmentID: attachment.id, requestSequence: 1,
                action: .send(text: "hello", files: [], requestID: UUID())
            )
            let session = HarnessSessionID("ses_home")
            try await eventually(.seconds(15)) {
                guard let state = stateProbe.latestState else { return false }
                return state.sessionID == session
                    && state.messages.map(\.id) == ["msg_u", "msg_a", "msg_idle"]
                    && state.replyFooters.count == 1
            }
            let state = try #require(stateProbe.latestState)
            #expect(state.messages.map(\.kind) == [OpenCodeMessageKind.user, .assistant, .idle])
            #expect(state.messages.first { $0.id == "msg_a" }?.assistantCompleted != nil)
            let footer = try #require(state.replyFooters.first)
            #expect(footer.boundaryMessageID == "msg_idle")
            #expect(footer.nextMessageID == nil)
            #expect(!footer.lastEntryID.isEmpty)
            #expect(state.entries.contains { $0.messageID == "msg_a" })
            #expect(state.bottom.running == false)

            // Global ownership and an unsupported whole form survive the wire Codable.
            var withGlobalForm = state
            withGlobalForm.bottom.form = OpenCodePendingForm(
                id: "frm_global",
                owner: .global,
                title: "Global form",
                presentation: .unsupported(reason: "Global forms can only be completed in the TUI.")
            )
            #expect(try roundTrip(withGlobalForm) == withGlobalForm)
            #expect(try roundTrip(OpenCodeConversationUpdate.snapshot(sequence: 9, withGlobalForm))
                == .snapshot(sequence: 9, withGlobalForm))

            let detail = try await owner.conversationToolDetail(
                created.id, session: session, messageID: "msg_a", toolID: "tool_1"
            )
            #expect(detail.input == #"{"path":"a"}"#)
            #expect(detail.content == [.text("one")])
            #expect(detail.providerCompleteness == .unknown)
            #expect(!detail.locallyLimited)
            #expect(try roundTrip(detail) == detail)
            #expect(try await owner.conversationFiles(created.id, query: "schema").isEmpty)
            await owner.detach(attachment.id)
        }
    }

    @Test func cancelReleasesStreamWithoutEndingSurface() async throws {
        let fixture = try await WireHostFixture.make()
        let owner = RemoteTerminalHost(paths: fixture.paths)
        try await withFixture(fixture, clients: [owner]) {
            let created = try await owner.createConversation(
                OpenCodeConversationRequest(workingDirectory: fixture.directory)
            )
            let generation = await fixture.host.generation
            let channel = try HostRPCChannel(paths: fixture.paths)
            var drain: Task<Void, Never>?
            do {
                _ = try await channel.request(HostRequest(operation: .hello(HostHello.version)))
                let attach = HostRequest(generation: generation,
                                         operation: .attachConversation(created.id, 1))
                let (first, stream) = try await channel.open(attach, bufferingPolicy: .bufferingOldest(4))
                guard first.generation == generation,
                      case .attachment = first.body else {
                    Issue.record("fixture attachment failed")
                    throw WireTestFailure.invalidFixture
                }
                var iterator = stream.makeAsyncIterator()
                guard case .conversation? = await iterator.next()?.body else {
                    Issue.record("fixture sent no conversation snapshot")
                    throw WireTestFailure.invalidFixture
                }
                drain = Task { for await _ in stream {} }
                let cancelled = try await channel.request(HostRequest(
                    generation: generation, operation: .cancel(attach.id)
                ))
                guard case .ok = cancelled.body else {
                    Issue.record("fixture cancel failed")
                    throw WireTestFailure.invalidFixture
                }
                // Locally abandoning the stream is the client's half of cancellation; the
                // server half was the request above and must only release its attachment.
                channel.discard(attach.id)
                await drain?.value
                try await eventually { await fixture.host.sessions().first?.process.isLive == true }
                #expect(try !fixture.fixture.events().contains { $0.hasPrefix("interrupt:") })
                channel.close()
            } catch {
                channel.close()
                drain?.cancel()
                await drain?.value
                throw error
            }
        }
    }

    @Test func switchSurfaceRefusalLeavesSurfaceAndProcessUnchanged() async throws {
        let fixture = try await WireHostFixture.make()
        let owner = RemoteTerminalHost(paths: fixture.paths)
        let viewer = RemoteTerminalHost(paths: fixture.paths)
        try await withFixture(fixture, clients: [owner, viewer]) {
            let created = try await owner.createConversation(
                OpenCodeConversationRequest(workingDirectory: fixture.directory)
            )
            let attachment = try await owner.attachConversation(created.id)
            let probe = fixture.probe(stream: attachment.updates)
            try await eventually { probe.latestState != nil }
            let viewed = try await viewer.attachConversation(created.id)
            #expect(!viewed.controlling)
            await #expect(throws: TerminalHostError.launchFailed(readOnlyConversationReason)) {
                _ = try await viewer.switchSurface(
                    created.id, to: .tui, operationID: UUID(), draft: "viewer draft"
                )
            }
            await #expect(throws: TerminalHostError.launchFailed("Choose an OpenCode conversation before switching")) {
                _ = try await owner.switchSurface(
                    created.id, to: .tui, operationID: UUID(), draft: "draft"
                )
            }
            let record = await fixture.host.sessions().first { $0.id == created.id }
            #expect(record?.surface == .conversation)
            #expect(record?.process.isLive == true)
            #expect(try !fixture.fixture.events().contains { $0.hasPrefix("interrupt:") })
            await owner.detach(attachment.id)
        }
    }

    @Test func refreshRoundTripAndStaleSelectionFencing() async throws {
        let fixture = try await WireHostFixture.make()
        let owner = RemoteTerminalHost(paths: fixture.paths)
        try await withFixture(fixture, clients: [owner]) {
            let created = try await owner.createConversation(
                OpenCodeConversationRequest(workingDirectory: fixture.directory)
            )
            let attachment = try await owner.attachConversation(created.id)
            let probe = fixture.probe(stream: attachment.updates)
            try await eventually { probe.latestState != nil }
            try await owner.performConversationAction(
                created.id, attachmentID: attachment.id, requestSequence: 1,
                action: .send(text: "hello", files: [], requestID: UUID())
            )
            let session = HarnessSessionID("ses_home")
            try await eventually(.seconds(15)) {
                probe.latestState?.sessionID == session
            }
            let state = try #require(probe.latestState)
            #expect(state.selectionGeneration > 1)
            let before = probe.snapshotCount
            let readsBefore = try messageReadCount(fixture)
            try await owner.performConversationAction(
                created.id, attachmentID: attachment.id, requestSequence: 2,
                action: .refresh(sessionID: session, selectionGeneration: state.selectionGeneration)
            )
            try await eventually(.seconds(10)) { probe.snapshotCount > before }
            try await eventually { try messageReadCount(fixture) > readsBefore }

            let reads = try messageReadCount(fixture)
            let staleGeneration = state.selectionGeneration > 0 ? state.selectionGeneration - 1 : 0
            await #expect(throws: (any Error).self) {
                try await owner.performConversationAction(
                    created.id, attachmentID: attachment.id, requestSequence: 3,
                    action: .refresh(sessionID: session, selectionGeneration: staleGeneration)
                )
            }
            try await Task.sleep(for: .milliseconds(150))
            #expect(try messageReadCount(fixture) == reads)
            await owner.detach(attachment.id)
        }
    }

    @Test func transportLossReattachesConversationWithoutDetaching() async throws {
        let peer = try ScriptedHostPeer(supportsConversation: [true, true], closeAfterFirstSnapshot: true)
        defer { peer.stop() }
        let client = RemoteTerminalHost(paths: peer.paths)
        do {
            let attachment = try await client.attachConversation(TerminalSessionID())
            let probe = ConversationProbe(stream: attachment.updates)
            try await eventually {
                probe.latestState?.sessionID == HarnessSessionID("ses_conn_1_attach_1")
            }
            try await eventually(.seconds(10)) {
                probe.latestState?.sessionID == HarnessSessionID("ses_conn_2_attach_1")
            }
            try await eventually { peer.connectionCount >= 2 }
            #expect(peer.count("attachConversation") >= 2)
            #expect(peer.count("detach") == 0)
            #expect(peer.count("terminate") == 0)
            #expect(!probe.finished)
            await client.disconnect()
        } catch {
            await client.disconnect()
            throw error
        }
    }

    @Test func channelCoalescesOnlyIdenticalRequests() async throws {
        let peer = try ScriptedHostPeer(supportsConversation: [true])
        defer { peer.stop() }
        let channel = try HostRPCChannel(paths: peer.paths)
        defer { channel.close() }
        let hello = try await channel.request(HostRequest(operation: .hello(HostHello.version)))
        let generation = try helloGeneration(hello)
        let id = UUID()

        peer.holdNext("list")
        let original = Task {
            try await channel.request(HostRequest(id: id, generation: generation, operation: .list))
        }
        try await eventually { peer.count("list") == 1 }
        let retry = Task {
            try await channel.request(HostRequest(
                id: id, generation: generation,
                issuedAt: Date(timeIntervalSince1970: 2), operation: .list
            ))
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(peer.count("list") == 1)
        #expect(peer.releaseNext("list"))
        let first = try await original.value
        let second = try await retry.value
        #expect(first.id == id)
        #expect(second.id == id)
        #expect(peer.count("list") == 1)

        let conflictID = UUID()
        peer.holdNext("switchSurface")
        let conflicted = Task {
            try await channel.request(HostRequest(
                id: conflictID, generation: generation,
                operation: .switchSurface(TerminalSessionID(), .tui, UUID(), nil)
            ))
        }
        try await eventually { peer.count("switchSurface") == 1 }
        await #expect(throws: TerminalHostError.notRunning) {
            _ = try await channel.request(HostRequest(id: conflictID, generation: generation, operation: .list))
        }
        #expect(peer.count("list") == 1)
        #expect(peer.releaseNext("switchSurface"))
        _ = try await conflicted.value
        #expect(peer.count("switchSurface") == 1)

        let staleID = UUID()
        peer.holdNext("list")
        let stale = Task {
            try await channel.request(HostRequest(id: staleID, generation: generation, operation: .list))
        }
        try await eventually { peer.count("list") == 2 }
        await #expect(throws: TerminalHostError.notRunning) {
            _ = try await channel.request(HostRequest(id: staleID, generation: UUID(), operation: .list))
        }
        #expect(peer.count("list") == 2)
        #expect(peer.releaseNext("list"))
        _ = try await stale.value
    }

    @Test func channelExcludesActiveStreamAndRepositorySlots() async throws {
        let peer = try ScriptedHostPeer(supportsConversation: [true])
        defer { peer.stop() }
        let channel = try HostRPCChannel(paths: peer.paths)
        defer { channel.close() }
        let hello = try await channel.request(HostRequest(operation: .hello(HostHello.version)))
        let generation = try helloGeneration(hello)

        let streamID = UUID()
        let (_, stream) = try await channel.open(HostRequest(
            id: streamID, generation: generation, operation: .subscribe
        ))
        _ = stream
        await #expect(throws: TerminalHostError.notRunning) {
            _ = try await channel.request(HostRequest(id: streamID, generation: generation, operation: .list))
        }
        #expect(peer.count("list") == 0)
        channel.discard(streamID)

        let repositoryID = UUID()
        peer.holdNext("worktrees")
        let repository = Task {
            try await channel.requestRepository(HostRequest(
                id: repositoryID, generation: generation, operation: .worktrees("/tmp")
            ))
        }
        try await eventually { peer.count("worktrees") == 1 }
        await #expect(throws: TerminalHostError.notRunning) {
            _ = try await channel.request(HostRequest(id: repositoryID, generation: generation, operation: .list))
        }
        #expect(peer.count("list") == 0)
        #expect(peer.releaseNext("worktrees"))
        _ = try await repository.value

        let ordinaryID = UUID()
        peer.holdNext("list")
        let ordinary = Task {
            try await channel.request(HostRequest(id: ordinaryID, generation: generation, operation: .list))
        }
        try await eventually { peer.count("list") == 1 }
        await #expect(throws: RepositoryProblem.invalidRequest) {
            _ = try await channel.requestRepository(HostRequest(
                id: ordinaryID, generation: generation, operation: .worktrees("/tmp")
            ))
        }
        #expect(peer.releaseNext("list"))
        _ = try await ordinary.value

        let blockedStreamID = UUID()
        let subscribesBefore = peer.count("subscribe")
        let cancelsBefore = peer.count("cancel")
        peer.holdNext("list")
        let pending = Task {
            try await channel.request(HostRequest(id: blockedStreamID, generation: generation, operation: .list))
        }
        try await eventually { peer.count("list") == 2 }
        await #expect(throws: TerminalHostError.notRunning) {
            _ = try await channel.open(HostRequest(
                id: blockedStreamID, generation: generation, operation: .subscribe
            ))
        }
        #expect(peer.count("subscribe") == subscribesBefore)
        #expect(peer.count("cancel") == cancelsBefore)
        #expect(peer.releaseNext("list"))
        _ = try await pending.value
    }

    @Test func joinedRequestSharesOneDeadlineAttempt() async throws {
        let peer = try ScriptedHostPeer(supportsConversation: [true])
        defer { peer.stop() }
        let gate = TimeoutGate()
        let channel = try HostRPCChannel(paths: peer.paths, timeoutWait: { _ in await gate.wait() })
        defer { channel.close() }
        try await eventually { peer.connectionCount == 1 }
        let generation = try #require(peer.generation)
        let arrivalsBefore = await gate.arrivals

        let id = UUID()
        peer.holdNext("list")
        let first = Task {
            try await channel.request(HostRequest(id: id, generation: generation, operation: .list))
        }
        try await eventually { peer.count("list") == 1 }
        try await eventually { await gate.arrivals > arrivalsBefore }
        let second = Task {
            try await channel.request(HostRequest(id: id, generation: generation, operation: .list))
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await gate.arrivals == arrivalsBefore + 1)
        #expect(peer.releaseNext("list"))
        let a = try await first.value
        let b = try await second.value
        #expect(a.id == b.id)
        #expect(peer.count("list") == 1)
    }

    @Test func channelTimeoutBelongsToItsAttempt() async throws {
        let peer = try ScriptedHostPeer(supportsConversation: [true])
        defer { peer.stop() }
        let gate = TimeoutGate()
        let channel = try HostRPCChannel(paths: peer.paths, timeoutWait: { _ in await gate.wait() })
        defer { channel.close() }
        try await eventually { peer.connectionCount == 1 }
        let generation = try #require(peer.generation)

        let id = UUID()
        peer.holdNext("list")
        let first = Task {
            try await channel.request(HostRequest(id: id, generation: generation, operation: .list))
        }
        try await eventually { peer.count("list") == 1 }
        try await eventually { await gate.arrivals == 1 }
        #expect(peer.releaseNext("list"))
        _ = try await first.value

        peer.holdNext("list")
        let second = Task {
            try await channel.request(HostRequest(id: id, generation: generation, operation: .list))
        }
        try await eventually { peer.count("list") == 2 }
        try await eventually { await gate.arrivals == 2 }
        await gate.release(0) // cancelled first-attempt deadline
        try await Task.sleep(for: .milliseconds(100))
        #expect(!channel.isClosed)
        await gate.release(0) // the second attempt's own deadline
        await #expect(throws: TerminalHostError.notRunning) {
            _ = try await second.value
        }
        #expect(channel.isClosed)
    }

    @Test func switchDeadlineKeepsHealthyChannelAndDropsLateReplay() async throws {
        let peer = try ScriptedHostPeer(supportsConversation: [true])
        defer { peer.stop() }
        let gate = TimeoutGate()
        let channel = try HostRPCChannel(paths: peer.paths, timeoutWait: { await gate.wait(for: $0) })
        defer { channel.close() }
        try await eventually { peer.connectionCount == 1 }
        let generation = try #require(peer.generation)
        _ = try await channel.request(HostRequest(operation: .hello(HostHello.version)))
        let arrivalsBefore = await gate.arrivals
        let deadlinesBefore = (await gate.deadlines).count

        let operationID = UUID()
        peer.holdNext("switchSurface")
        let switching = Task {
            try await channel.request(HostRequest(
                id: operationID, generation: generation,
                operation: .switchSurface(TerminalSessionID(), .tui, UUID(), "draft")
            ))
        }
        try await eventually { peer.count("switchSurface") == 1 }
        try await eventually { await gate.arrivals == arrivalsBefore + 1 }
        // The switch bound accommodates two 15-second readiness periods, tab
        // restoration and the commit instead of the shared 30-second bound.
        let switchDeadline = Array((await gate.deadlines).dropFirst(deadlinesBefore))
        #expect(switchDeadline == [.seconds(120)])
        await gate.release(1)
        await #expect(throws: TerminalHostError.surfaceSwitchOutcomeUnknown) {
            _ = try await switching.value
        }
        #expect(!channel.isClosed)
        #expect(channel.pendingCallerCount(for: operationID) == 0)

        // The Host may commit after the client stops waiting. Its late reply must
        // stay with the abandoned attempt, not become a second switch or resolve
        // another caller's request.
        let listID = UUID()
        peer.holdNext("list")
        let listing = Task {
            try await channel.request(HostRequest(id: listID, generation: generation, operation: .list))
        }
        try await eventually { peer.count("list") == 1 }
        #expect(channel.pendingCallerCount(for: listID) == 1)
        #expect(peer.releaseNext("switchSurface"))
        try await Task.sleep(for: .milliseconds(150))
        #expect(channel.pendingCallerCount(for: listID) == 1)
        #expect(peer.count("switchSurface") == 1)
        #expect(peer.releaseNext("list"))
        let listed = try await listing.value
        #expect(listed.id == listID)
        guard case .sessions = listed.body else {
            Issue.record("a late switch reply replaced the pending list reply")
            return
        }
        #expect(!channel.isClosed)
        await gate.release(0) // the cancelled hello deadline.
        await gate.release(0) // the list deadline was cancelled by its reply.
    }

    /// The passive LAN status read has its own bounded deadline. Expiry completes
    /// only that read and asks the Host to cancel exactly its request; it never
    /// closes the shared socket, disturbs a concurrent ordinary request or lets
    /// the late status reply resolve another caller.
    @Test func passiveStatusDeadlineDoesNotPoisonConcurrentOrdinaryWork() async throws {
        let peer = try ScriptedHostPeer(supportsConversation: [true])
        defer { peer.stop() }
        let gate = TimeoutGate()
        let channel = try HostRPCChannel(paths: peer.paths, timeoutWait: { await gate.wait(for: $0) })
        defer { channel.close() }
        try await eventually { peer.connectionCount == 1 }
        let generation = try #require(peer.generation)
        _ = try await channel.request(HostRequest(operation: .hello(HostHello.version)))
        let arrivalsBefore = await gate.arrivals
        let deadlinesBefore = (await gate.deadlines).count

        let statusID = UUID()
        let cancelsBefore = peer.count("cancel")
        peer.holdNext("deviceAdministration")
        let status = Task {
            try await channel.requestPassive(HostRequest(
                id: statusID, generation: generation,
                operation: .deviceAdministration(.lanSharingStatus)))
        }
        try await eventually { peer.count("deviceAdministration") == 1 }
        try await eventually { await gate.arrivals == arrivalsBefore + 1 }
        // Passive status uses a 10-second bound, unlike the ordinary 30 seconds.
        let statusDeadline = Array((await gate.deadlines).dropFirst(deadlinesBefore))
        #expect(statusDeadline == [.seconds(10)])

        // A concurrent ordinary request is registered normally and keeps its
        // own deadline and connection behavior.
        let listID = UUID()
        peer.holdNext("list")
        let listing = Task {
            try await channel.request(HostRequest(id: listID, generation: generation, operation: .list))
        }
        try await eventually { peer.count("list") == 1 }
        #expect(await gate.arrivals == arrivalsBefore + 2)

        // Expire only the passive read. The socket stays open (a fresh ordinary
        // request could still use it) and the listing is untouched.
        await gate.release(1) // passive status deadline
        await #expect(throws: DeviceAdministrationError.self) {
            _ = try await status.value
        }
        #expect(!channel.isClosed)
        #expect(await gate.arrivals == arrivalsBefore + 2)
        // The expiry sent exactly one cancel for the passive request ID; the
        // concurrent listing is untouched.
        try await eventually { peer.count("cancel") == cancelsBefore + 1 }
        #expect(peer.count("cancel", matching: { if case .cancel(statusID) = $0.operation { true } else { false } }) == 1)
        // Cancelling the Host request may race its own reply: the scripted Host
        // still sends the held status response afterwards. That late exact
        // response must be ignored without resolving the concurrent listing.
        #expect(peer.releaseNext("deviceAdministration"))
        try await Task.sleep(for: .milliseconds(100))
        #expect(channel.pendingCallerCount(for: listID) == 1)
        #expect(channel.pendingCallerCount(for: statusID) == 0)
        #expect(peer.count("cancel") == cancelsBefore + 1)

        #expect(peer.releaseNext("list"))
        let listed = try await listing.value
        #expect(listed.id == listID)
        guard case .sessions = listed.body else {
            Issue.record("a late passive status reply replaced the pending list reply")
            return
        }
        #expect(!channel.isClosed)
        await gate.release(0) // the cancelled hello deadline.
        await gate.release(0) // the list deadline was cancelled by its reply.
    }

    @Test func confirmedSwitchRejectionStaysDistinctFromUnconfirmedDeadline() async throws {
        let peer = try ScriptedHostPeer(supportsConversation: [true])
        defer { peer.stop() }
        let gate = TimeoutGate()
        let channel = try HostRPCChannel(paths: peer.paths, timeoutWait: { await gate.wait(for: $0) })
        defer { channel.close() }
        try await eventually { peer.connectionCount == 1 }
        let generation = try #require(peer.generation)
        _ = try await channel.request(HostRequest(operation: .hello(HostHello.version)))
        let arrivalsBefore = await gate.arrivals
        let deadlinesBefore = (await gate.deadlines).count

        let switchID = UUID()
        peer.holdNext("switchSurface")
        let switching = Task {
            try await channel.request(HostRequest(
                id: switchID, generation: generation,
                operation: .switchSurface(TerminalSessionID(), .tui, UUID(), nil)
            ))
        }
        try await eventually { peer.count("switchSurface") == 1 }
        try await eventually { await gate.arrivals == arrivalsBefore + 1 }
        let rejection = TerminalHostError.launchFailed("The requested OpenCode surface is already selected")
        #expect(peer.releaseNext("switchSurface", failing: rejection))
        let response = try await switching.value
        #expect(response.id == switchID)
        guard case .failure(let error) = response.body else {
            Issue.record("a confirmed switch rejection was not reported as a failure")
            return
        }
        #expect(error == rejection)
        #expect(!channel.isClosed)

        // Ordinary requests keep their shared 30-second deadline and its existing
        // connection-closing behaviour; only the switch deadline is isolated.
        let listID = UUID()
        peer.holdNext("list")
        let listing = Task {
            try await channel.request(HostRequest(id: listID, generation: generation, operation: .list))
        }
        try await eventually { peer.count("list") == 1 }
        try await eventually { await gate.arrivals == arrivalsBefore + 2 }
        let deadlines = Array((await gate.deadlines).dropFirst(deadlinesBefore))
        #expect(deadlines == [.seconds(120), .seconds(30)])
        await gate.release(1) // the switch deadline was cancelled by its confirmed reply.
        #expect(!channel.isClosed)
        await gate.release(1) // the list request's own deadline.
        await #expect(throws: TerminalHostError.notRunning) {
            _ = try await listing.value
        }
        #expect(channel.isClosed)
        await gate.release(0) // the cancelled hello deadline.
    }

    @Test func switchRejectsOperationIDReplayAcrossHostGenerations() async throws {
        let peer = try ScriptedHostPeer(supportsConversation: [true, true])
        defer { peer.stop() }
        let client = RemoteTerminalHost(paths: peer.paths)
        do {
            let id = TerminalSessionID()
            let attachment = try await client.attachConversation(id)
            let probe = ConversationProbe(stream: attachment.updates)
            try await eventually { probe.latestState != nil }
            let operationID = UUID()
            _ = try await client.switchSurface(id, to: .tui, operationID: operationID, draft: "draft")
            #expect(peer.count("switchSurface") == 1)
            let firstGeneration = try #require(await client.runtimeInfo()?.generation)
            peer.dropCurrentConnection()
            try await eventually(.seconds(10)) {
                _ = await client.sessions()
                return await client.runtimeInfo()?.generation != firstGeneration
            }
            let replacement = try await client.attachConversation(id)
            let replacementProbe = ConversationProbe(stream: replacement.updates)
            try await eventually { replacementProbe.latestState != nil }
            await #expect(throws: TerminalHostError.notRunning) {
                _ = try await client.switchSurface(id, to: .tui, operationID: operationID, draft: nil)
            }
            #expect(peer.count(on: 2, "switchSurface") == 0)
            await client.disconnect()
        } catch {
            await client.disconnect()
            throw error
        }
    }

    @Test func olderReplacementReceivesNoConversationOpcode() async throws {
        let peer = try ScriptedHostPeer(supportsConversation: [true, false])
        defer { peer.stop() }
        let client = RemoteTerminalHost(paths: peer.paths)
        do {
            let id = TerminalSessionID()
            let attachment = try await client.attachConversation(id)
            let probe = ConversationProbe(stream: attachment.updates)
            try await eventually { probe.latestState != nil }
            let firstGeneration = try #require(await client.runtimeInfo()?.generation)
            peer.dropCurrentConnection()
            try await eventually(.seconds(10)) {
                _ = await client.sessions()
                return await client.runtimeInfo()?.generation != firstGeneration
            }
            try await eventually(.seconds(10)) { probe.finished }
            await #expect(throws: (any Error).self) {
                _ = try await client.createConversation(OpenCodeConversationRequest(workingDirectory: "/tmp"))
            }
            await #expect(throws: (any Error).self) {
                _ = try await client.attachConversation(id)
            }
            await #expect(throws: (any Error).self) {
                try await client.performConversationAction(
                    id, attachmentID: attachment.id, requestSequence: 1, action: .interrupt
                )
            }
            await #expect(throws: (any Error).self) {
                _ = try await client.conversationToolDetail(
                    id, session: HarnessSessionID("ses"), messageID: "msg", toolID: "tool"
                )
            }
            await #expect(throws: (any Error).self) {
                try await client.loadOlderConversation(id, session: HarnessSessionID("ses"))
            }
            await #expect(throws: (any Error).self) {
                _ = try await client.conversationFiles(id, query: "q")
            }
            await #expect(throws: (any Error).self) {
                _ = try await client.switchSurface(id, to: .tui, operationID: UUID(), draft: nil)
            }
            let conversationOperations: Set<String> = [
                "createConversation", "attachConversation", "conversationAction",
                "conversationToolDetail", "conversationLoadOlder", "conversationFiles", "switchSurface"
            ]
            #expect(peer.requests(on: 2).allSatisfy { !conversationOperations.contains($0.name) })
            await client.disconnect()
        } catch {
            await client.disconnect()
            throw error
        }
    }

    @Test func switchAllowsControlledTerminalAttachment() async throws {
        let fixture = try await WireHostFixture.make()
        try await withFixture(fixture) {
            let channel = try HostRPCChannel(paths: fixture.paths)
            defer { channel.close() }
            let helloResponse = try await channel.request(HostRequest(operation: .hello(HostHello.version)))
            guard case .hello(let hello) = helloResponse.body else {
                throw WireTestFailure.timeout
            }
            let session = try await fixture.host.create(TerminalLaunchSpec(
                executable: "/bin/cat", workingDirectory: "/tmp", title: "TUI controller", harness: .shell
            ))
            let attachRequest = HostRequest(generation: hello.generation, operation: .attach(session.id))
            let (first, stream) = try await channel.open(attachRequest)
            guard case .attachment(let real, true) = first.body else {
                Issue.record("fixture terminal attachment failed")
                return
            }
            var iterator = stream.makeAsyncIterator()
            _ = await iterator.next() // synchronized presentation

            let response = try await channel.request(HostRequest(
                generation: hello.generation,
                operation: .switchSurface(session.id, .conversation, real, "draft")
            ))
            guard case .failure(.notRunning) = response.body else {
                Issue.record("a controlled TUI attachment did not reach the switch stub")
                return
            }

            let viewer = try HostRPCChannel(paths: fixture.paths)
            defer { viewer.close() }
            _ = try await viewer.request(HostRequest(operation: .hello(HostHello.version)))
            let viewerAttach = HostRequest(generation: hello.generation, operation: .attach(session.id))
            let (viewerFirst, viewerStream) = try await viewer.open(viewerAttach)
            guard case .attachment(let foreignReal, false) = viewerFirst.body else {
                Issue.record("fixture second attachment failed")
                return
            }
            var viewerIterator = viewerStream.makeAsyncIterator()
            _ = await viewerIterator.next()
            let denied = try await viewer.request(HostRequest(
                generation: hello.generation,
                operation: .switchSurface(session.id, .conversation, foreignReal, nil)
            ))
            guard case .failure(.launchFailed(let reason)) = denied.body,
                  reason == readOnlyConversationReason else {
                Issue.record("a noncontroller switch was not refused as read-only")
                return
            }
            let unknown = try await channel.request(HostRequest(
                generation: hello.generation,
                operation: .switchSurface(session.id, .conversation, UUID(), nil)
            ))
            guard case .failure = unknown.body else {
                Issue.record("an unknown switch attachment was accepted")
                return
            }
            channel.discard(attachRequest.id)
            viewer.discard(viewerAttach.id)
            channel.close()
        }
    }

    @Test(arguments: [OpenCodeSurface.tui, .conversation])
    func publicSwitchTransmitsRealAttachmentAndOperationID(surface: OpenCodeSurface) async throws {
        // The Host stub and a local refusal both return notRunning. Observe the actual
        // framed request instead, so refusing a valid PTY controller cannot pass.
        let peer = try ScriptedHostPeer(supportsConversation: [true])
        defer { peer.stop() }
        let client = RemoteTerminalHost(paths: peer.paths)
        do {
            let id = TerminalSessionID()
            let virtual: UUID
            var terminalAttachment: TerminalAttachment?
            var conversationAttachment: OpenCodeConversationAttachment?
            if surface == .tui {
                let attachment = try await client.attach(id)
                terminalAttachment = attachment
                virtual = attachment.id
                var updates = attachment.updates.makeAsyncIterator()
                guard case .bytes? = await updates.next() else { throw WireTestFailure.timeout }
            } else {
                let attachment = try await client.attachConversation(id)
                conversationAttachment = attachment
                virtual = attachment.id
                var updates = attachment.updates.makeAsyncIterator()
                guard case .snapshot? = await updates.next() else { throw WireTestFailure.timeout }
            }
            #expect(peer.count("takeControl") == 0)
            try await client.takeControl(id)
            let real = try #require(peer.issuedAttachments.first)
            #expect(real != virtual)
            let takeControl = try #require(peer.requests(on: 1).first { $0.name == "takeControl" })
            guard case .takeControl(let controlled, let grant) = takeControl.request.operation else {
                throw WireTestFailure.timeout
            }
            #expect(controlled == id)
            #expect(grant == real)
            let operationID = UUID()
            let target: OpenCodeSurface = surface == .tui ? .conversation : .tui
            do {
                let switched = try await client.switchSurface(id, to: target, operationID: operationID, draft: "draft")
                #expect(switched.id == id)
                #expect(switched.surface == target)
            } catch {
                Issue.record("A synchronized public controller switch was refused before its framed reply: \(error)")
            }
            let sent = peer.requests(on: 1).filter { $0.name == "switchSurface" }
            #expect(sent.count == 1)
            if let request = sent.first?.request {
                #expect(request.id == operationID)
                #expect(request.generation == peer.generation)
                guard case .switchSurface(let terminal, let to, let attachment, let draft) = request.operation else {
                    throw WireTestFailure.timeout
                }
                #expect(terminal == id)
                #expect(to == target)
                #expect(attachment == real)
                #expect(draft == "draft")
            }
            #expect(peer.count("takeControl") == 1) // switching never grants control
            withExtendedLifetime((terminalAttachment, conversationAttachment)) {}
            await client.disconnect()
        } catch {
            await client.disconnect()
            throw error
        }
    }

    @Test func publicTerminalSwitchPreservesControlAndConversationIsolation() async throws {
        let fixture = try await WireHostFixture.make()
        let owner = RemoteTerminalHost(paths: fixture.paths)
        let viewer = RemoteTerminalHost(paths: fixture.paths)
        try await withFixture(fixture, clients: [owner, viewer]) {
            let session = try await owner.create(TerminalLaunchSpec(
                executable: "/bin/cat", workingDirectory: fixture.directory, title: "public TUI", harness: .shell
            ))
            let owned = try await owner.attach(session.id)
            let viewed = try await viewer.attach(session.id)
            var ownerUpdates = owned.updates.makeAsyncIterator()
            var viewerUpdates = viewed.updates.makeAsyncIterator()
            guard case .bytes? = await ownerUpdates.next(),
                  case .bytes? = await viewerUpdates.next(),
                  case .control(true)? = await ownerUpdates.next(),
                  case .control(false)? = await viewerUpdates.next() else { throw WireTestFailure.timeout }
            await #expect(throws: TerminalHostError.launchFailed(readOnlyConversationReason)) {
                _ = try await viewer.switchSurface(session.id, to: .conversation, operationID: UUID(), draft: nil)
            }
            try await owner.sendInput(Array("still owned\n".utf8), to: session.id)
            await #expect(throws: TerminalHostError.notRunning) {
                _ = try await owner.switchSurface(session.id, to: .conversation, operationID: UUID(), draft: nil)
            }
            try await viewer.takeControl(session.id)
            while let update = await ownerUpdates.next() { if update == .control(false) { break } }
            while let update = await viewerUpdates.next() { if update == .control(true) { break } }
            await #expect(throws: TerminalHostError.launchFailed(readOnlyConversationReason)) {
                _ = try await owner.switchSurface(session.id, to: .conversation, operationID: UUID(), draft: nil)
            }
            await #expect(throws: TerminalHostError.notRunning) {
                _ = try await viewer.switchSurface(session.id, to: .conversation, operationID: UUID(), draft: nil)
            }
            await #expect(throws: TerminalHostError.notRunning) {
                try await viewer.performConversationAction(session.id, attachmentID: viewed.id,
                                                           requestSequence: 1, action: .interrupt)
            }
            await #expect(throws: TerminalHostError.notRunning) {
                _ = try await viewer.conversationToolDetail(session.id, session: HarnessSessionID("ses"),
                                                           messageID: "msg", toolID: "tool")
            }
            await #expect(throws: TerminalHostError.notRunning) {
                try await viewer.loadOlderConversation(session.id, session: HarnessSessionID("ses"))
            }
            await #expect(throws: TerminalHostError.notRunning) {
                _ = try await viewer.conversationFiles(session.id, query: "q")
            }
            let foreign = try await owner.create(TerminalLaunchSpec(
                executable: "/bin/cat", workingDirectory: fixture.directory, title: "foreign TUI", harness: .shell
            ))
            await #expect(throws: TerminalHostError.notRunning) {
                _ = try await viewer.switchSurface(foreign.id, to: .conversation, operationID: UUID(), draft: nil)
            }
            await viewer.detach(viewed.id)
            await #expect(throws: TerminalHostError.notRunning) {
                _ = try await viewer.switchSurface(session.id, to: .conversation, operationID: UUID(), draft: nil)
            }
            #expect(await fixture.host.sessions().filter(\.process.isLive).count == 2)
        }
    }

    @Test(arguments: [false, true])
    func fixtureJoinsHostAfterBodyFailureOrCancellation(cancelled: Bool) async throws {
        let fixture = try await WireHostFixture.make()
        let owner = RemoteTerminalHost(paths: fixture.paths)
        let task = Task {
            try await withFixture(fixture, clients: [owner]) {
                let created = try await owner.createConversation(
                    OpenCodeConversationRequest(workingDirectory: fixture.directory)
                )
                let attachment = try await owner.attachConversation(created.id)
                let probe = fixture.probe(stream: attachment.updates)
                try await eventually { probe.latestState != nil }
                if cancelled {
                    withUnsafeCurrentTask { $0?.cancel() }
                    try Task.checkCancellation()
                }
                throw WireTestFailure.invalidFixture
            }
        }
        switch await task.result {
        case .success:
            Issue.record("The controlled fixture body unexpectedly succeeded")
        case .failure(let error):
            if cancelled { #expect(error is CancellationError) }
            else { #expect(error as? WireTestFailure == .invalidFixture) }
        }
        #expect(await fixture.local.shutdownAttemptCountForTesting() == 1)
        #expect(!FileManager.default.fileExists(atPath: fixture.base.path))
        #expect(!FileManager.default.fileExists(atPath: fixture.fixture.root.path))
    }

    private func withFixture(_ fixture: WireHostFixture, clients: [RemoteTerminalHost] = [],
                             _ body: () async throws -> Void) async throws {
        do { try await body() }
        catch {
            for client in clients { await client.disconnect() }
            do { try await fixture.close() }
            catch { Issue.record(error, "Wire fixture cleanup failed") }
            throw error
        }
        for client in clients { await client.disconnect() }
        try await fixture.close()
    }

    private func withFixture(_ fixture: BareHostFixture, owner: RemoteTerminalHost,
                             _ body: () async throws -> Void) async throws {
        do { try await body() }
        catch {
            await owner.disconnect()
            do { try await fixture.close() }
            catch { Issue.record(error, "Bare Host fixture cleanup failed") }
            throw error
        }
        await owner.disconnect()
        try await fixture.close()
    }

    private let readOnlyConversationReason = "This conversation is read-only; take control before continuing"

    private func promptCount(_ fixture: WireHostFixture) throws -> Int {
        try fixture.fixture.events().filter { $0.hasPrefix("interrupt:/api/session/ses_home/prompt") }.count
    }

    private func messageReadCount(_ fixture: WireHostFixture) throws -> Int {
        try fixture.fixture.events().filter { $0.hasPrefix("get:/api/session/ses_home/message") }.count
    }

    private func roundTrip<T: Codable & Equatable>(_ value: T) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
    }

    private func eventually(_ timeout: Duration = .seconds(10),
                            _ condition: @escaping @Sendable () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while try await !condition() {
            guard ContinuousClock.now < deadline else { throw WireTestFailure.timeout }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

private enum WireTestFailure: Error, Equatable { case timeout, invalidFixture, serverDidNotStop }

// MARK: - Real Host + provider-boundary fixture

private final class WireHostFixture: @unchecked Sendable {
    // Host/server references are immutable after `make`; the server owns its own
    // synchronization and the Host actors are Sendable. The lock protects probe
    // ownership; tests register probes before close takes and joins them.
    let base: URL
    let directory: String
    let fixture: OpenCodeServiceFixture
    let local: LocalTerminalHost
    let host: PersistentTerminalHost
    let store: SessionStore
    let paths: HostServicePaths
    let server: HostRPCServer
    private let probeLock = NSLock()
    private var probes: [ConversationProbe] = []

    private init(base: URL, fixture: OpenCodeServiceFixture, local: LocalTerminalHost,
                 host: PersistentTerminalHost, store: SessionStore, paths: HostServicePaths,
                 server: HostRPCServer) {
        self.base = base
        directory = fixture.root.path
        self.fixture = fixture; self.local = local; self.host = host; self.store = store
        self.paths = paths; self.server = server
    }

    static func make(_ mode: String = "wire", wireTextBytes: Int? = nil) async throws -> WireHostFixture {
        let fixture = try OpenCodeServiceFixture.make(mode: mode, version: "2.2.5", wireTextBytes: wireTextBytes)
        let base = try makeBase()
        var environment = fixture.environment
        environment["PATH"] = fixture.root.path + ":/usr/bin:/bin"
        let systemDirectory = fixture.root.appendingPathComponent("system")
        let local = LocalTerminalHost(
            configuration: HostConfiguration(runtimeBase: base),
            monitorSession: .shared,
            environment: environment,
            loginShell: "/bin/sh",
            loginEnvironmentCapture: { _, _, _ in throw WireTestFailure.timeout },
            captureOpenCodeService: { runtime, captured, directory in
                try OpenCodeServiceSnapshot.capture(
                    runtime: runtime, environment: captured, workingDirectory: directory,
                    until: .now + .seconds(2),
                    systemDirectory: systemDirectory,
                    preferenceSources: []
                )
            }
        )
        var host: PersistentTerminalHost?
        var server: HostRPCServer?
        do {
            let store = try SessionStore(directory: base.appendingPathComponent("db"))
            let owner = try PersistentTerminalHost(local: local, store: store)
            host = owner
            let paths = try HostServicePaths(namespace: "t10." + UUID().uuidString, base: base)
            let rpc = HostRPCServer(host: owner, paths: paths)
            server = rpc
            try rpc.start()
            return WireHostFixture(base: base, fixture: fixture, local: local, host: owner,
                                   store: store, paths: paths, server: rpc)
        } catch {
            if let host { await host.shutdown() } else { await local.shutdown() }
            if let server, !(await server.stopAndJoinForTesting()) {
                fixture.retainForUnresolvedOwnership()
                Issue.record(WireTestFailure.serverDidNotStop, "Wire fixture setup cleanup failed")
                throw error
            }
            do {
                try FileManager.default.removeItem(at: base)
                try FileManager.default.removeItem(at: fixture.root)
            } catch {
                fixture.retainForUnresolvedOwnership()
                Issue.record(error, "Wire fixture setup directory cleanup failed")
            }
            throw error
        }
    }

    func probe(stream: AsyncStream<OpenCodeConversationUpdate>) -> ConversationProbe {
        let probe = ConversationProbe(stream: stream)
        probeLock.withLock { probes.append(probe) }
        return probe
    }

    func close() async throws {
        await host.shutdown()
        let owned = probeLock.withLock { let owned = probes; probes.removeAll(); return owned }
        for probe in owned { await probe.stop() }
        do {
            guard await server.stopAndJoinForTesting() else { throw WireTestFailure.serverDidNotStop }
            try FileManager.default.removeItem(at: base)
            try FileManager.default.removeItem(at: fixture.root)
        } catch {
            fixture.retainForUnresolvedOwnership()
            throw error
        }
    }
}

private final class BareHostFixture {
    let base: URL
    let local: LocalTerminalHost
    let host: PersistentTerminalHost
    let paths: HostServicePaths
    let server: HostRPCServer

    private init(base: URL, local: LocalTerminalHost, host: PersistentTerminalHost,
                 paths: HostServicePaths, server: HostRPCServer) {
        self.base = base; self.local = local; self.host = host; self.paths = paths; self.server = server
    }

    static func make() async throws -> BareHostFixture {
        let base = try makeBase()
        let local = LocalTerminalHost(configuration: HostConfiguration(runtimeBase: base))
        var host: PersistentTerminalHost?
        var server: HostRPCServer?
        do {
            let owner = try PersistentTerminalHost(
                local: local, store: SessionStore(directory: base.appendingPathComponent("db"))
            )
            host = owner
            let paths = try HostServicePaths(namespace: "t10.hello." + UUID().uuidString, base: base)
            let rpc = HostRPCServer(host: owner, paths: paths)
            server = rpc
            try rpc.start()
            return BareHostFixture(base: base, local: local, host: owner, paths: paths, server: rpc)
        } catch {
            if let host { await host.shutdown() } else { await local.shutdown() }
            if let server, !(await server.stopAndJoinForTesting()) {
                Issue.record(WireTestFailure.serverDidNotStop, "Bare Host fixture setup cleanup failed")
                throw error
            }
            do { try FileManager.default.removeItem(at: base) }
            catch { Issue.record(error, "Bare Host fixture setup directory cleanup failed") }
            throw error
        }
    }

    func close() async throws {
        await host.shutdown()
        guard await server.stopAndJoinForTesting() else { throw WireTestFailure.serverDidNotStop }
        try FileManager.default.removeItem(at: base)
    }
}

private func makeBase() throws -> URL {
    let base = URL(fileURLWithPath: "/private/tmp/mh10-" + UUID().uuidString.prefix(8))
    try FileManager.default.createDirectory(
        at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
    )
    return base
}

private final class ConversationProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var updates: [OpenCodeConversationUpdate] = []
    private var done = false
    private var task: Task<Void, Never>?

    init(stream: AsyncStream<OpenCodeConversationUpdate>) {
        task = Task { [weak self] in
            for await update in stream {
                guard let self else { return }
                self.lock.withLock { self.updates.append(update) }
            }
            guard let self else { return }
            self.lock.withLock { self.done = true }
        }
    }

    deinit { task?.cancel() }

    func stop() async {
        task?.cancel()
        await task?.value
    }

    var latestState: OpenCodeConversationState? {
        lock.withLock {
            updates.reversed().compactMap { update in
                if case .snapshot(_, let state) = update { return state }
                return nil
            }.first
        }
    }

    var snapshotCount: Int {
        lock.withLock { updates.filter { if case .snapshot = $0 { true } else { false } }.count }
    }

    var packetCount: Int { lock.withLock { updates.count } }

    var firstUpdateIsSnapshot: Bool {
        lock.withLock {
            guard let first = updates.first else { return false }
            if case .snapshot = first { return true }
            return false
        }
    }

    var sessionIDs: [HarnessSessionID] {
        lock.withLock {
            updates.compactMap { update in
                if case .snapshot(_, let state) = update { return state.sessionID }
                return nil
            }
        }
    }

    var finished: Bool { lock.withLock { done } }
}

private func helloGeneration(_ response: HostResponse) throws -> UUID {
    guard case .hello(let hello) = response.body else { throw WireTestFailure.timeout }
    return hello.generation
}

/// A controllable deadline seam: every request's timer parks here until the test
/// releases it, so attempt ownership can be checked without wall-clock waits.
private actor TimeoutGate {
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private(set) var arrivals = 0
    private(set) var deadlines: [Duration] = []

    func wait() async {
        arrivals += 1
        await withCheckedContinuation { continuations.append($0) }
    }

    /// Records the production deadline so a test can prove each operation gets
    /// its own bound without waiting for the real duration.
    func wait(for deadline: Duration) async {
        arrivals += 1
        deadlines.append(deadline)
        await withCheckedContinuation { continuations.append($0) }
    }

    func release(_ index: Int) {
        guard continuations.indices.contains(index) else { return }
        continuations.remove(at: index).resume()
    }
}

/// Test-only Host peer that accepts successive connections with independent hello
/// generations. It can withhold named replies and serve conversation attachments
/// so reconnects and cross-generation fencing are observable at the wire boundary.
final class ScriptedHostPeer: @unchecked Sendable {
    struct Record: Sendable {
        let connection: Int
        let request: HostRequest
        let name: String
    }
    private struct Held {
        let connection: Int
        let request: HostRequest
        let socket: HostSocketConnection
        let name: String
    }

    let paths: HostServicePaths
    let directory = "/tmp"
    private let supports: [Bool]
    private let closeAfterFirstSnapshot: Bool
    private let launchRevisions: [Int?]
    private let managed: Bool
    private let surfaceLifecycleRevision: Int?
    private let automationsRevision: Int?
    private let buildIdentity: RuntimeBuildIdentity?
    private var automationCatalogue: OpenCodeAutomationCatalogue?
    private let listedRecords: [TerminalSession]
    private let staleListGeneration: Bool
    private var createConversationByConnection: [Int: Int] = [:]
    private var recoverByConnection: [Int: Int] = [:]
    private var launchByConnection: [Int: Int?] = [:]
    private let hostID = UUID()
    private let lock = NSLock()
    private let listener: Int32
    private var stopped = false
    private var listenerClosed = false
    private var nextConnection = 0
    private var active: [Int: HostSocketConnection] = [:]
    private var generations: [Int: UUID] = [:]
    private var supportsByConnection: [Int: Bool] = [:]
    private var records: [Record] = []
    private var held: [Held] = []
    private var holds: [String: Int] = [:]
    private var identitySupports: [String: Bool] = [:]
    private var attachCounts: [Int: Int] = [:]
    private var scheduledClose = false
    private var attachmentIDs: [UUID] = []

    var hostIdentity: UUID { hostID }
    var connectionCount: Int { lock.withLock { nextConnection } }
    var issuedAttachments: [UUID] { lock.withLock { attachmentIDs } }
    func setAutomationCatalogue(_ value: OpenCodeAutomationCatalogue?) {
        lock.withLock { automationCatalogue = value }
    }
    var recoveryRequests: Int { lock.withLock { recoverByConnection.values.reduce(0, +) } }
    var createdConversations: Int { lock.withLock { createConversationByConnection.values.reduce(0, +) } }
    func count(on connection: Int, _ name: String, matching: (HostRequest) -> Bool) -> Int {
        lock.withLock { records.filter { $0.connection == connection && $0.name == name && matching($0.request) }.count }
    }

    func count(_ name: String, matching: (HostRequest) -> Bool) -> Int {
        lock.withLock { records.filter { $0.name == name && matching($0.request) }.count }
    }

    init(supportsConversation: [Bool], launchRevisions: [Int?] = [], listedRecords: [TerminalSession] = [],
         staleListGeneration: Bool = false, closeAfterFirstSnapshot: Bool = false,
         managed: Bool = false, surfaceLifecycleRevision: Int? = nil,
         automationsRevision: Int? = nil,
         automationCatalogue: OpenCodeAutomationCatalogue? = nil,
         buildIdentity: RuntimeBuildIdentity? = nil) throws {
        self.managed = managed
        self.surfaceLifecycleRevision = surfaceLifecycleRevision
        self.automationsRevision = automationsRevision
        self.buildIdentity = buildIdentity
        self.automationCatalogue = automationCatalogue
        self.supports = supportsConversation
        self.launchRevisions = launchRevisions
        self.listedRecords = listedRecords
        self.staleListGeneration = staleListGeneration
        self.closeAfterFirstSnapshot = closeAfterFirstSnapshot
        paths = try HostServicePaths(
            namespace: "t10.script." + UUID().uuidString,
            base: URL(fileURLWithPath: "/private/tmp")
        )
        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listener >= 0 else { throw WireTestFailure.timeout }
        var address = try hostSocketAddress(paths.socket)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, chmod(paths.socket.path, 0o600) == 0, listen(listener, 8) == 0 else {
            Darwin.close(listener)
            throw WireTestFailure.timeout
        }
        Thread.detachNewThread { [self] in acceptLoop() }
    }

    deinit { stop() }

    var generation: UUID? { lock.withLock { generations[nextConnection] } }

    func requests(on connection: Int) -> [Record] {
        lock.withLock { records.filter { $0.connection == connection } }
    }

    func count(_ name: String) -> Int {
        lock.withLock { records.filter { $0.name == name }.count }
    }

    func count(on connection: Int, _ name: String) -> Int {
        lock.withLock {
            records.filter { $0.connection == connection && $0.name == name }.count
        }
    }

    func holdNext(_ name: String) {
        lock.withLock { holds[name, default: 0] += 1 }
    }

    @discardableResult
    func releaseNext(_ name: String, failing error: TerminalHostError? = nil) -> Bool {
        let item = lock.withLock { () -> Held? in
            guard let index = held.firstIndex(where: { $0.name == name }) else { return nil }
            return held.remove(at: index)
        }
        guard let item else { return false }
        if let error {
            guard let generation = lock.withLock({ generations[item.connection] }) else { return true }
            try? reply(.failure(error), request: item.request, generation: generation, socket: item.socket)
        } else if item.name == "hello" {
            try? conversationHello(item.request, connection: item.connection, socket: item.socket)
        } else {
            try? replyDefault(item.request, connection: item.connection, socket: item.socket)
        }
        return true
    }

    func dropCurrentConnection() {
        let socket = lock.withLock { active[nextConnection] }
        socket?.close()
    }

    func stop() {
        let shouldStop = lock.withLock { () -> Bool in
            guard !stopped else { return false }
            stopped = true
            return true
        }
        guard shouldStop else { return }
        _ = shutdown(listener, SHUT_RDWR)
        closeListener()
        let sockets = lock.withLock { Array(active.values) }
        for socket in sockets { socket.close() }
        try? FileManager.default.removeItem(at: paths.directory)
    }

    private func closeListener() {
        let descriptor = lock.withLock { () -> Int32? in
            guard !listenerClosed else { return nil }
            listenerClosed = true
            return listener
        }
        if let descriptor { Darwin.close(descriptor) }
    }

    private func acceptLoop() {
        defer { closeListener() }
        while true {
            let accepted = accept(listener, nil, nil)
            guard accepted >= 0 else { return }
            let index = lock.withLock { () -> Int in
                guard !stopped else { return 0 }
                nextConnection += 1
                return nextConnection
            }
            guard index > 0 else { Darwin.close(accepted); continue }
            let supported = supports[min(index - 1, supports.count - 1)]
            // Existing scripted conversation peers mean a fully capable current Host unless
            // a test explicitly supplies per-connection launch revisions.
            let launch = launchRevisions.isEmpty ? 5 : launchRevisions[min(index - 1, launchRevisions.count - 1)]
            let connectionGeneration = UUID()
            lock.withLock {
                generations[index] = connectionGeneration
                supportsByConnection[index] = supported
                launchByConnection[index] = launch
            }
            let socket = HostSocketConnection(descriptor: accepted, maxReceived: 67_108_864)
            lock.withLock { active[index] = socket }
            socket.start(onFrame: { [weak self, weak socket] bytes in
                guard let self, let socket else { return }
                do {
                    let request = try JSONDecoder().decode(HostRequest.self, from: bytes)
                    try self.handle(request, connection: index, socket: socket)
                } catch { socket.close() }
            }, onClose: { [weak self] in
                guard let self else { return }
                _ = self.lock.withLock { self.active.removeValue(forKey: index) }
            })
        }
    }

    private func handle(_ request: HostRequest, connection: Int, socket: HostSocketConnection) throws {
        let name = operationName(request.operation)
        lock.withLock { records.append(Record(connection: connection, request: request, name: name)) }
        guard lock.withLock({ generations[connection] }) != nil else { return }
        let shouldHold = lock.withLock { () -> Bool in
            guard let count = holds[name], count > 0 else { return false }
            holds[name] = count - 1
            return true
        }
        if shouldHold {
            lock.withLock { held.append(Held(connection: connection, request: request, socket: socket, name: name)) }
            return
        }
        if case .hello = request.operation {
            try conversationHello(request, connection: connection, socket: socket)
            return
        }
        try replyDefault(request, connection: connection, socket: socket)
    }

    private func replyHello(_ request: HostRequest, connection: Int, socket: HostSocketConnection) throws {
        guard let generation = lock.withLock({ generations[connection] }) else { return }
        let launch = lock.withLock { launchByConnection[connection] }
        try reply(.hello(HostHello(
            version: HostHello.version, hostID: hostID, generation: generation,
            openCodeLaunchRevision: launch ?? nil,
            openCodeSharedServiceRevision: 1,
            openCodeConversationRevision: nil
        )), request: request, generation: generation, socket: socket)
    }

    /// Conversation attach revision is available only on connections selected by the
    /// explicit supports array, so a test can model a launch-4 Host without attach support.
    private func conversationHello(_ request: HostRequest, connection: Int, socket: HostSocketConnection) throws {
        guard let generation = lock.withLock({ generations[connection] }) else { return }
        let supported = lock.withLock { supportsByConnection[connection] ?? false }
        let launch = lock.withLock { launchByConnection[connection] }
        try reply(.hello(HostHello(
            version: HostHello.version, hostID: hostID, generation: generation,
            openCodeLaunchRevision: launch ?? 5,
            openCodeSharedServiceRevision: 1,
            openCodeConversationRevision: supported ? 1 : nil,
            hostLifecycleRevision: managed ? 1 : nil,
            recordTransferRevision: managed ? 1 : nil,
            surfaceLifecycleRevision: surfaceLifecycleRevision,
            openCodeAutomationsRevision: automationsRevision,
            buildIdentity: buildIdentity
        )), request: request, generation: generation, socket: socket)
    }

    private func replyDefault(_ request: HostRequest, connection: Int, socket: HostSocketConnection) throws {
        guard let generation = lock.withLock({ generations[connection] }) else { return }
        switch request.operation {
        case .hello:
            break
        case .attach:
            let real = UUID()
            lock.withLock { attachmentIDs.append(real) }
            try reply(.attachment(real, true), request: request, generation: generation, socket: socket)
            try reply(.update(.bytes(Data())), request: request, generation: generation,
                      sequence: 0, snapshot: true, socket: socket)
        case .attachConversation(_, let revision):
            guard revision == 1 else {
                try reply(.failure(.notRunning), request: request, generation: generation, socket: socket)
                return
            }
            let count = lock.withLock { () -> Int in
                let next = (attachCounts[connection] ?? 0) + 1
                attachCounts[connection] = next
                return next
            }
            let real = UUID()
            lock.withLock { attachmentIDs.append(real) }
            try reply(.attachment(real, true), request: request, generation: generation, socket: socket)
            let state = OpenCodeConversationState(
                sessionID: HarnessSessionID("ses_conn_\(connection)_attach_\(count)"),
                selectionGeneration: 1
            )
            try reply(.conversation(.snapshot(sequence: 0, state)), request: request,
                      generation: generation, sequence: 0, snapshot: true, socket: socket)
            scheduleCloseAfterFirstSnapshot(connection: connection)
        case .createConversation, .createPinnedAutomationDraft:
            lock.withLock { createConversationByConnection[connection, default: 0] += 1 }
            try reply(.session(TerminalSession(
                title: "conversation", workingDirectory: directory, harness: .opencode,
                process: .running, surface: .conversation
            )), request: request, generation: generation, socket: socket)
        case .recover(let terminal, _, _, _):
            lock.withLock { recoverByConnection[connection, default: 0] += 1 }
            try reply(.session(TerminalSession(
                id: terminal, title: "recovered", workingDirectory: directory, harness: .opencode,
                process: .running
            )), request: request, generation: generation, socket: socket)
        case .create(let spec):
            try reply(.session(TerminalSession(
                title: spec.title, workingDirectory: spec.workingDirectory,
                harness: spec.harness, process: .running
            )), request: request, generation: generation, socket: socket)
        case .input:
            try reply(.ok, request: request, generation: generation, socket: socket)
        case .switchSurface(let terminal, let target, _, _):
            try reply(.session(TerminalSession(
                id: terminal, title: "switch", workingDirectory: directory,
                harness: .opencode, process: .running, surface: target
            )), request: request, generation: generation, socket: socket)
        case .list:
            let listed = lock.withLock { listedRecords }
            let replyGeneration = staleListGeneration ? UUID() : generation
            try reply(.sessions(listed, false), request: request, generation: replyGeneration, socket: socket)
        case .subscribe:
            try reply(.sessions([], false), request: request, generation: generation, socket: socket)
        case .openCodeAutomation(let automation, _):
            if case .catalogue = automation, let catalogue = lock.withLock({ automationCatalogue }) {
                try reply(.openCodeAutomation(.catalogue(catalogue)),
                          request: request, generation: generation, socket: socket)
            } else {
                try reply(.openCodeAutomation(.failure(.unavailable)),
                          request: request, generation: generation, socket: socket)
            }
        default:
            try reply(.ok, request: request, generation: generation, socket: socket)
        }
    }

    private func scheduleCloseAfterFirstSnapshot(connection: Int) {
        let shouldSchedule = lock.withLock { () -> Bool in
            guard closeAfterFirstSnapshot, connection == 1, !scheduledClose else { return false }
            scheduledClose = true
            return true
        }
        guard shouldSchedule else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(150)) { [weak self] in
            guard let self else { return }
            self.lock.withLock { self.active[connection] }?.close()
        }
    }

    private func reply(_ body: HostResponse.Body, request: HostRequest, generation: UUID,
                       sequence: UInt64? = nil, snapshot: Bool = false,
                       socket: HostSocketConnection) throws {
        try socket.send(HostResponse(
            id: request.id, generation: generation, sequence: sequence, body: body
        ), snapshot: snapshot)
    }

    private func operationName(_ operation: HostRequest.Operation) -> String {
        switch operation {
        case .hello: "hello"
        case .deviceAdministration: "deviceAdministration"
        case .list: "list"
        case .subscribe: "subscribe"
        case .cancel: "cancel"
        case .createWorktree: "createWorktree"
        case .worktrees: "worktrees"
        case .repositorySnapshot: "repositorySnapshot"
        case .repositoryDiff: "repositoryDiff"
        case .create: "create"
        case .recover: "recover"
        case .mutation, .metadata: "mutation"
        case .attachWithOpenCodeTabs: "attachWithOpenCodeTabs"
        case .watchClaudePermission: "watchClaudePermission"
        case .answerClaudePermission: "answerClaudePermission"
        case .openCodeTabOperation: "openCodeTabOperation"
        case .openCodeTabsPresentation: "openCodeTabsPresentation"
        case .createConversation: "createConversation"
        case .createPinnedAutomationDraft: "createPinnedAutomationDraft"
        case .attachConversation: "attachConversation"
        case .conversationAction: "conversationAction"
        case .conversationToolDetail: "conversationToolDetail"
        case .conversationLoadOlder: "conversationLoadOlder"
        case .conversationFiles: "conversationFiles"
        case .openCodeAutomation: "openCodeAutomation"
        case .switchSurface: "switchSurface"
        case .attach: "attach"
        case .detach: "detach"
        case .focus: "focus"
        case .input: "input"
        case .resize: "resize"
        case .takeControl: "takeControl"
        case .terminate: "terminate"
        case .terminateForQuit: "terminateForQuit"
        case .forget: "forget"
        case .reviewEndAndForget: "reviewEndAndForget"
        case .endAndForget: "endAndForget"
        case .preview: "preview"
        case .appearance: "appearance"
        case .loadMore: "loadMore"
        case .stopIfIdle: "stopIfIdle"
        case .reviewForUpgrade: "reviewForUpgrade"
        case .endForUpgrade: "endForUpgrade"
        case .importForUpgrade: "importForUpgrade"
        case .upgradeStatus: "upgradeStatus"
        case .prepareRetirement: "prepareRetirement"
        case .endForMaintenance: "endForMaintenance"
        case .maintenanceStatus: "maintenanceStatus"
        }
    }
}

// MARK: - Synthetic Host peer at the real socket boundary

/// Test-only peer for an older Host and for a deliberately skipped update sequence.
/// The production server cannot skip its own sequence without a test hook; this
/// peer speaks the real framed Host wire over a real Unix socket.
private final class SyntheticHostPeer: @unchecked Sendable {
    enum Mode { case legacy, gap }
    let paths: HostServicePaths
    let directory = "/tmp"
    private let mode: Mode
    private let generation = UUID(), hostID = UUID()
    private let lock = NSLock()
    private let listener: Int32
    private var stopped = false, listenerClosed = false
    private var connection: HostSocketConnection?
    private var names: [String] = []
    private var attachCount = 0, detachCount = 0, terminateCount = 0
    private var last = ""

    var operations: [String] { lock.withLock { names } }
    var attachmentRequests: Int { lock.withLock { attachCount } }
    var detachRequests: Int { lock.withLock { detachCount } }
    var terminationRequests: Int { lock.withLock { terminateCount } }
    var lastBehaviour: String { lock.withLock { last } }

    init(mode: Mode) throws {
        self.mode = mode
        paths = try HostServicePaths(namespace: "t10.peer." + UUID().uuidString, base: URL(fileURLWithPath: "/private/tmp"))
        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listener >= 0 else { throw WireTestFailure.timeout }
        var address = try hostSocketAddress(paths.socket)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, chmod(paths.socket.path, 0o600) == 0, listen(listener, 1) == 0 else {
            Darwin.close(listener); throw WireTestFailure.timeout
        }
        Thread.detachNewThread { [self] in acceptLoop() }
    }

    deinit { stop() }

    private func acceptLoop() {
        defer { lock.withLock { Darwin.close(listener); listenerClosed = true } }
        let accepted = accept(listener, nil, nil)
        guard accepted >= 0 else { return }
        let socket = HostSocketConnection(descriptor: accepted, maxReceived: 67_108_864)
        guard lock.withLock({ () -> Bool in
            guard !stopped else { return false }
            connection = socket; return true
        }) else { socket.close(); return }
        socket.start(onFrame: { [weak self, weak socket] bytes in
            guard let self, let socket else { return }
            do {
                let request = try JSONDecoder().decode(HostRequest.self, from: bytes)
                if let raw = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                   let operation = raw["operation"] as? [String: Any],
                   let name = operation.keys.first {
                    lock.withLock { names.append(name) }
                }
                try respond(to: request, socket: socket)
            } catch { socket.close() }
        }, onClose: {})
    }

    private func reply(_ body: HostResponse.Body, to request: HostRequest,
                       sequence: UInt64? = nil, snapshot: Bool = false,
                       socket: HostSocketConnection) throws {
        try socket.send(HostResponse(id: request.id, generation: generation, sequence: sequence, body: body), snapshot: snapshot)
    }

    private func respond(to request: HostRequest, socket: HostSocketConnection) throws {
        switch request.operation {
        case .hello:
            let revision: Int? = mode == .gap ? 1 : nil
            try reply(.hello(HostHello(version: HostHello.version, hostID: hostID, generation: generation,
                                       openCodeLaunchRevision: 5, openCodeSharedServiceRevision: 1,
                                       openCodeConversationRevision: revision)), to: request, socket: socket)
        case .list:
            try reply(.sessions([], false), to: request, socket: socket)
        case .attachConversation(_, let revision):
            guard revision == 1 else { try reply(.failure(.notRunning), to: request, socket: socket); return }
            let index = lock.withLock { () -> Int in attachCount += 1; return attachCount }
            if mode == .legacy {
                try reply(.failure(.notRunning), to: request, socket: socket); return
            }
            let real = UUID()
            try reply(.attachment(real, true), to: request, socket: socket)
            let state = OpenCodeConversationState(
                sessionID: HarnessSessionID(index == 1 ? "ses_gap_first" : "ses_gap_second"),
                selectionGeneration: 1
            )
            try reply(.conversation(.snapshot(sequence: 0, state)), to: request,
                      sequence: 0, snapshot: true, socket: socket)
            if index == 1 {
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(150)) { [weak socket, self] in
                    guard let socket else { return }
                    var skipped = OpenCodeConversationState(
                        sessionID: HarnessSessionID("ses_gap_skipped"), selectionGeneration: 1
                    )
                    skipped.gap = true
                    try? socket.send(HostResponse(
                        id: request.id, generation: generation, sequence: 2,
                        body: .conversation(.snapshot(sequence: 2, skipped))
                    ), snapshot: true)
                }
            } else {
                lock.withLock { last = "snapshot-after-reattach" }
            }
        case .detach:
            lock.withLock { detachCount += 1 }
            try reply(.ok, to: request, socket: socket)
        case .cancel:
            lock.withLock { detachCount += 1 }
            try reply(.ok, to: request, socket: socket)
        case .terminate, .terminateForQuit, .forget:
            lock.withLock { terminateCount += 1 }
            try reply(.ok, to: request, socket: socket)
        default:
            try reply(.ok, to: request, socket: socket)
        }
    }

    func stop() {
        let shouldStop = lock.withLock { () -> Bool in
            guard !stopped else { return false }
            stopped = true; return true
        }
        guard shouldStop else { return }
        _ = shutdown(listener, SHUT_RDWR)
        if !listenerClosed { Darwin.close(listener); listenerClosed = true }
        lock.withLock { connection }?.close()
    }
}
#endif
