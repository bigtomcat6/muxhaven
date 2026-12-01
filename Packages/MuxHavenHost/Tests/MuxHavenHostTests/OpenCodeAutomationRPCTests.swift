#if canImport(Darwin)
import Foundation
import Testing
import MuxHavenCore
@testable import MuxHavenHost

@Suite("OpenCode automation Host RPC", .timeLimit(.minutes(1)))
struct OpenCodeAutomationRPCTests {
    @Test func legacyConversationOpcodeNeverCarriesAnAutomationPin() async throws {
        let peer = try ScriptedHostPeer(supportsConversation: [true], automationsRevision: 1)
        defer { peer.stop() }
        let client = RemoteTerminalHost(paths: peer.paths)
        let request = OpenCodeConversationRequest(workingDirectory: "/tmp", pinnedServiceGeneration: UUID())
        _ = try? await client.createConversation(request)
        #expect(peer.count("createConversation") == 0)
        await client.disconnect()
    }

    @Test func automationCatalogueSupportDoesNotAuthorizeThePinnedOpcode() async throws {
        let peer = try ScriptedHostPeer(supportsConversation: [true], managed: true,
            surfaceLifecycleRevision: 1, automationsRevision: 1)
        defer { peer.stop() }
        let client = RemoteTerminalHost(paths: peer.paths)
        _ = await client.sessions()
        let info = try #require(await client.runtimeInfo())
        #expect(info.supportsOpenCodeAutomations && info.supportsSurfaceLifecycle)
        let service = OpenCodeAutomationService(hostID: peer.hostIdentity,
            hostGeneration: try #require(info.generation), serviceGeneration: UUID(),
            version: "2.4.3", serverDirectory: "/tmp")
        await #expect(throws: TerminalHostError.launchFailed(OpenCodeLaunchIssue.olderHost.rawValue)) {
            _ = try await client.createPinnedAutomationDraft(in: "/tmp", service: service, operationID: UUID())
        }
        #expect(peer.count("createPinnedAutomationDraft") == 0)
        #expect(peer.count("createConversation") == 0)
        await client.disconnect()
    }

    @Test func olderHostRefusesAutomationCatalogueBeforeSending() async throws {
        let peer = try ScriptedHostPeer(supportsConversation: [true])
        defer { peer.stop() }
        let client = RemoteTerminalHost(paths: peer.paths)

        let response = await client.openCodeAutomation(.catalogue(.all))
        #expect(response == .failure(.unsupportedHost))
        #expect(await client.runtimeInfo()?.supportsOpenCodeAutomations == false)
        #expect(peer.count("openCodeAutomation") == 0)
        await client.disconnect()
    }

    @Test func catalogueUsesTheAdvertisedRevisionAndExactOwnerIdentity() async throws {
        let peer = try ScriptedHostPeer(supportsConversation: [true], automationsRevision: 1)
        defer { peer.stop() }
        let client = RemoteTerminalHost(paths: peer.paths)
        _ = await client.sessions()
        let info = try #require(await client.runtimeInfo())
        let generation = try #require(info.generation)
        let service = OpenCodeAutomationService(
            hostID: peer.hostIdentity, hostGeneration: generation,
            serviceGeneration: UUID(), version: "2.4.3", serverDirectory: "/tmp")
        let catalogue = OpenCodeAutomationCatalogue(
            scope: .all,
            hosts: [.init(host: .init(hostID: peer.hostIdentity, hostGeneration: generation),
                          supported: true)],
            services: [.init(service: service, availability: .enabled, rows: [])],
            observedAt: Date())
        peer.setAutomationCatalogue(catalogue)

        let response = await client.openCodeAutomation(.catalogue(.all))
        guard case .catalogue(let received) = response else {
            Issue.record("expected a catalogue, got \(response)")
            return
        }
        #expect(received.services.map(\.service) == [service])
        let request = try #require(peer.requests(on: 1).first {
            if case .openCodeAutomation = $0.request.operation { return true }
            return false
        })
        guard case .openCodeAutomation(_, let revision) = request.request.operation else {
            Issue.record("unexpected request")
            return
        }
        #expect(revision == 1)
        await client.disconnect()
    }

    @Test func foreignServiceReferenceIsRefusedBeforeSending() async throws {
        let peer = try ScriptedHostPeer(supportsConversation: [true], automationsRevision: 1)
        defer { peer.stop() }
        let client = RemoteTerminalHost(paths: peer.paths)
        _ = await client.runtimeInfo()
        let foreign = OpenCodeAutomationService(
            hostID: UUID(), hostGeneration: UUID(),
            serviceGeneration: UUID(), version: "2.4.3", serverDirectory: "/tmp")

        let response = await client.openCodeAutomation(
            .item(.init(service: foreign, automationID: "aut_1")))
        #expect(response == .failure(.staleService))
        #expect(peer.count("openCodeAutomation") == 0)
        await client.disconnect()
    }

    @Test func localCatalogueStartsNoServiceAndPersistentUsesItsDurableHostID() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MuxHavenAutomationRPC-\(UUID().uuidString)")
        let store = try SessionStore(directory: directory)
        let generation = UUID()
        let host = try PersistentTerminalHost(
            local: LocalTerminalHost(), store: store, generation: generation)
        defer {
            Task {
                await host.shutdown()
                try? FileManager.default.removeItem(at: directory)
            }
        }

        let response = await host.openCodeAutomation(.catalogue(.all))
        guard case .catalogue(let catalogue) = response else {
            Issue.record("expected a catalogue, got \(response)")
            return
        }
        #expect(catalogue.services.isEmpty)
        #expect(catalogue.hosts.count == 1)
        #expect(catalogue.hosts.first?.host.hostID == host.hostID)
        #expect(catalogue.hosts.first?.host.hostGeneration == generation)
        #expect(catalogue.hosts.first?.supported == true)
    }

    @Test func helloAndRuntimeInfoAdvertiseTheExactAutomationRevision() {
        let hello = HostHello(version: 1, hostID: UUID(), generation: UUID(),
                              openCodeAutomationsRevision: 1)
        #expect(hello.supportsOpenCodeAutomations)
        #expect(!HostHello(version: 1, hostID: UUID(), generation: UUID())
            .supportsOpenCodeAutomations)
        #expect(HostRuntimeInfo(buildIdentity: nil, openCodeAutomationsRevision: 1)
            .supportsOpenCodeAutomations)
        #expect(!HostRuntimeInfo(buildIdentity: nil, openCodeAutomationsRevision: 2)
            .supportsOpenCodeAutomations)
    }

    @Test func wireEnvelopesRoundTripTheTypedAutomationContract() throws {
        let host = UUID(), hostGeneration = UUID(), service = UUID()
        let serviceRef = OpenCodeAutomationService(
            hostID: host, hostGeneration: hostGeneration, serviceGeneration: service,
            version: "2.4.3", serverDirectory: "/tmp")
        let row = OpenCodeAutomationRow(
            automationID: "aut_1", name: "Build", projectID: "prj_1",
            creator: HarnessSessionID("ses_1"), directory: "/tmp/project",
            trigger: .every(every: "1 hour", timeZone: "UTC"), timeZone: "UTC",
            action: .prompt(text: "Review", target: .session(HarnessSessionID("ses_2"))),
            expiresAt: nil, status: .active, nextDueAt: nil, runCount: 0,
            lastRunAt: nil, lastOutcome: nil, lastOutput: nil,
            createdAt: Date(timeIntervalSince1970: 0), updatedAt: Date(timeIntervalSince1970: 0))
        let catalogue = OpenCodeAutomationCatalogue(
            scope: .all,
            hosts: [.init(host: .init(hostID: host, hostGeneration: hostGeneration), supported: true)],
            services: [.init(service: serviceRef, availability: .enabled, rows: [row])],
            observedAt: Date(timeIntervalSince1970: 0))
        let request = HostRequest(
            generation: hostGeneration,
            operation: .openCodeAutomation(.catalogue(.all), 1))
        let response = HostResponse(
            id: request.id, generation: hostGeneration,
            body: .openCodeAutomation(.catalogue(catalogue)))
        let decodedRequest = try JSONDecoder().decode(
            HostRequest.self, from: JSONEncoder().encode(request))
        let decodedResponse = try JSONDecoder().decode(
            HostResponse.self, from: JSONEncoder().encode(response))
        guard case .openCodeAutomation(.catalogue(.all), 1) = decodedRequest.operation else {
            Issue.record("request did not round-trip")
            return
        }
        guard case .openCodeAutomation(.catalogue(let decoded)) = decodedResponse.body else {
            Issue.record("response did not round-trip")
            return
        }
        #expect(decoded == catalogue)
    }

    @Test func missingAutomationCapabilityIsReportedByRuntimeInfo() async throws {
        let peer = try ScriptedHostPeer(supportsConversation: [true], automationsRevision: 2)
        defer { peer.stop() }
        let client = RemoteTerminalHost(paths: peer.paths)
        _ = await client.sessions()
        #expect(await client.runtimeInfo()?.openCodeAutomationsRevision == 2)
        #expect(await client.runtimeInfo()?.supportsOpenCodeAutomations == false)
        let response = await client.openCodeAutomation(.catalogue(.all))
        #expect(response == .failure(.unsupportedHost))
        #expect(peer.count("openCodeAutomation") == 0)
        await client.disconnect()
    }
}
#endif
