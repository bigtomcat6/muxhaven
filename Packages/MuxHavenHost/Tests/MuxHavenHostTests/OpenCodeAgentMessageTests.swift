#if canImport(Darwin)
import Foundation
import Testing
import MuxHavenCore
import MuxHavenIngress
@testable import MuxHavenHost

struct OpenCodeAgentMessageTests {
    @Test func serviceProcessInjectsOwnedMessagingEnvironmentAfterSnapshotFiltering() async throws {
        let fixture = try OpenCodeServiceFixture.make()
        let socket = FileManager.default.temporaryDirectory.appendingPathComponent("mh-\(UUID().uuidString).sock")
        let token = "test-service-token"
        let process = try await OpenCodeServiceProcess.start(
            snapshot: try fixture.snapshot(),
            agentMessage: .init(socketURL: socket, token: token),
            until: .now + .seconds(20)
        )
        do {
            let events = try fixture.events()
            #expect(events.contains("agent-message-socket:\(socket.path)"))
            #expect(events.contains("agent-message-token:\(token)"))
            #expect(!events.contains("marker-leak"))
            #expect(!events.contains("overlay-leak"))
        } catch {
            try? await process.stop()
            throw error
        }
        try await process.stop()
    }

    @Test func registryBindsAFreshTokenToTheLiveGenerationAndRevokesItAtRelease() async throws {
        let fixture = try OpenCodeServiceFixture.make()
        let host = UUID()
        let socket = FileManager.default.temporaryDirectory.appendingPathComponent("mh-\(UUID().uuidString).sock")
        let registry = OpenCodeServiceRegistry(hostGeneration: host, agentMessageSocket: socket)
        do {
            let snapshot = try fixture.snapshot()
            let ticket = try await registry.reserve(
                requestID: UUID(), acquire: acquire(snapshot, host: host), snapshot: snapshot, at: .now)
            _ = try await registry.awaitReady(ticket)
            _ = try await registry.bind(ticket, process: .init(pid: 123, startedSeconds: 1, startedMicroseconds: 1))

            let token = try #require(try agentMessageToken(fixture))
            #expect(snapshot.serverEnvironment["MUXHAVEN_AGENT_MESSAGE_TOKEN"] == nil)
            #expect(snapshot.serverEnvironment["MUXHAVEN_AGENT_MESSAGE_SOCKET"] == nil)
            #expect(await registry.agentMessageService(token: token)?.generation == ticket.serviceGeneration)
            #expect(await registry.agentMessageService(token: "not-the-token") == nil)

            try await registry.release(ticket)
            #expect(await registry.agentMessageService(token: token) == nil)
        } catch {
            await registry.shutdown()
            throw error
        }
        await registry.shutdown()
    }

    @Test func eachServiceGenerationOwnsADistinctToken() async throws {
        let first = try OpenCodeServiceFixture.make()
        let second = try OpenCodeServiceFixture.make()
        let host = UUID()
        let socket = FileManager.default.temporaryDirectory.appendingPathComponent("mh-\(UUID().uuidString).sock")
        let registry = OpenCodeServiceRegistry(hostGeneration: host, agentMessageSocket: socket)
        do {
            let firstSnapshot = try first.snapshot(), secondSnapshot = try second.snapshot()
            let firstTicket = try await registry.reserve(
                requestID: UUID(), acquire: acquire(firstSnapshot, host: host),
                snapshot: firstSnapshot, at: .now)
            let secondTicket = try await registry.reserve(
                requestID: UUID(), acquire: acquire(secondSnapshot, host: host),
                snapshot: secondSnapshot, at: .now)
            _ = try await registry.awaitReady(firstTicket)
            _ = try await registry.awaitReady(secondTicket)
            _ = try await registry.bind(firstTicket, process: .init(pid: 123, startedSeconds: 1, startedMicroseconds: 1))
            _ = try await registry.bind(secondTicket, process: .init(pid: 124, startedSeconds: 1, startedMicroseconds: 1))
            let firstToken = try #require(try agentMessageToken(first))
            let secondToken = try #require(try agentMessageToken(second))
            #expect(firstToken != secondToken)
            #expect(await registry.agentMessageService(token: firstToken)?.generation == firstTicket.serviceGeneration)
            #expect(await registry.agentMessageService(token: secondToken)?.generation == secondTicket.serviceGeneration)
            try await registry.release(firstTicket)
            try await registry.release(secondTicket)
        } catch {
            await registry.shutdown()
            throw error
        }
        await registry.shutdown()
    }

    @Test func senderResolvesOnlyThroughLiveBoundAncestry() async throws {
        let fixture = try OpenCodeServiceFixture.make(
            mode: "wire", version: "2.2.5", sseHold: true,
            sessionParents: ["ses_child": "ses_parent", "ses_parent": "ses_root"])
        let host = UUID()
        let socket = FileManager.default.temporaryDirectory.appendingPathComponent("mh-\(UUID().uuidString).sock")
        let registry = OpenCodeServiceRegistry(hostGeneration: host, agentMessageSocket: socket)
        await registry.setRegistrationWindowForTesting(.seconds(5))
        do {
            let snapshot = try fixture.snapshot()
            let root = HarnessSessionID("ses_root")
            let request = acquire(snapshot, host: host)
            await registry.expectTUIRoot(
                .init(session: root, directory: snapshot.workingDirectory),
                for: request.launch.terminalID)
            let ticket = try await registry.reserve(
                requestID: UUID(), acquire: request, snapshot: snapshot, at: .now)
            _ = try await registry.awaitReady(ticket)
            _ = try await registry.bind(ticket, process: .init(pid: 123, startedSeconds: 1, startedMicroseconds: 1))
            try await eventually {
                try await registry.generationEvents(ticket)?.boundRoot(ticket)
                    == .init(session: root, directory: snapshot.workingDirectory)
            }

            let token = try #require(try agentMessageToken(fixture))
            let sender = try #require(await registry.agentMessageSender(
                token: token, sessionID: HarnessSessionID("ses_child"), until: .now + .seconds(2)))
            #expect(sender.terminalID == ticket.launch.terminalID)
            #expect(sender.root == root)
            #expect(sender.directory == snapshot.workingDirectory)
            #expect(sender.serviceGeneration == ticket.serviceGeneration)

            #expect(await registry.agentMessageSender(
                token: token, sessionID: HarnessSessionID("ses_other"), until: .now + .seconds(2)) == nil)
            #expect(await registry.agentMessageSender(
                token: token, sessionID: HarnessSessionID("ses_foreign"), until: .now + .seconds(2)) == nil)
            #expect(await registry.agentMessageSender(
                token: "not-the-token", sessionID: HarnessSessionID("ses_child"),
                until: .now + .seconds(2)) == nil)

            try await registry.release(ticket)
            #expect(await registry.agentMessageSender(
                token: token, sessionID: HarnessSessionID("ses_child"), until: .now + .seconds(2)) == nil)
        } catch {
            await registry.shutdown()
            throw error
        }
        await registry.shutdown()
    }

    @Test func targetLookupAndPromptReuseTheBoundRootAndOpenAdmission() async throws {
        let fixture = try OpenCodeServiceFixture.make(mode: "wire", version: "2.2.5", sseHold: true)
        let host = UUID()
        let socket = FileManager.default.temporaryDirectory.appendingPathComponent("mh-\(UUID().uuidString).sock")
        let registry = OpenCodeServiceRegistry(hostGeneration: host, agentMessageSocket: socket)
        await registry.setRegistrationWindowForTesting(.seconds(5))
        do {
            let snapshot = try fixture.snapshot()
            let root = HarnessSessionID("ses_root")
            let request = acquire(snapshot, host: host)
            await registry.expectTUIRoot(
                .init(session: root, directory: snapshot.workingDirectory),
                for: request.launch.terminalID)
            let ticket = try await registry.reserve(
                requestID: UUID(), acquire: request, snapshot: snapshot, at: .now)
            _ = try await registry.awaitReady(ticket)
            _ = try await registry.bind(ticket, process: .init(pid: 123, startedSeconds: 1, startedMicroseconds: 1))
            try await eventually {
                try await registry.generationEvents(ticket)?.boundRoot(ticket)
                    == .init(session: root, directory: snapshot.workingDirectory)
            }

            let target = try #require(await registry.agentMessageTarget(
                for: ticket.launch.terminalID, generation: ticket.serviceGeneration))
            #expect(target.root == root)
            #expect(target.directory == snapshot.workingDirectory)
            #expect(await registry.agentMessageTarget(for: TerminalSessionID(),
                                                      generation: ticket.serviceGeneration) == nil)
            #expect(await registry.agentMessageTarget(for: ticket.launch.terminalID,
                                                      generation: UUID()) == nil)

            let acceptance = try await registry.submitAgentMessage(
                "MuxHaven peer from terminal fixture\n\nReply with the agents command.",
                to: target,
                admission: { .open },
                until: .now + .seconds(3)
            )
            #expect(acceptance == .accepted)
            let peerPath = "/api/session/ses_root/" + OpenCodeAgentMessageRoute.peer
            #expect(try fixture.events().contains("interrupt:\(peerPath)"))
            #expect(try !fixture.events().contains { $0.contains("revert/commit") })

            await #expect(throws: OpenCodeServiceError.unavailable) {
                _ = try await registry.submitAgentMessage(
                    "blocked while the native conversation is open",
                    to: target,
                    admission: { .closed },
                    until: .now + .seconds(3)
                )
            }
            #expect(try fixture.events().filter { $0 == "interrupt:\(peerPath)" }.count == 1)
        } catch {
            await registry.shutdown()
            throw error
        }
        await registry.shutdown()
    }

    @Test func dispatchRevalidatesTheExactLeaseAfterTheProviderPreflight() async throws {
        let fixture = try OpenCodeServiceFixture.make(mode: "wire", version: "2.2.5", sseHold: true)
        let host = UUID()
        let socket = FileManager.default.temporaryDirectory.appendingPathComponent("mh-\(UUID().uuidString).sock")
        let registry = OpenCodeServiceRegistry(hostGeneration: host, agentMessageSocket: socket)
        await registry.setRegistrationWindowForTesting(.seconds(5))
        do {
            let snapshot = try fixture.snapshot()
            let root = HarnessSessionID("ses_root")
            let request = acquire(snapshot, host: host)
            await registry.expectTUIRoot(
                .init(session: root, directory: snapshot.workingDirectory),
                for: request.launch.terminalID)
            let ticket = try await registry.reserve(
                requestID: UUID(), acquire: request, snapshot: snapshot, at: .now)
            _ = try await registry.awaitReady(ticket)
            _ = try await registry.bind(ticket, process: .init(pid: 123, startedSeconds: 1, startedMicroseconds: 1))
            try await eventually {
                try await registry.generationEvents(ticket)?.boundRoot(ticket)
                    == .init(session: root, directory: snapshot.workingDirectory)
            }
            let target = try #require(await registry.agentMessageTarget(
                for: ticket.launch.terminalID, generation: ticket.serviceGeneration))
            let peerPath = "/api/session/ses_root/" + OpenCodeAgentMessageRoute.peer

            // The provider preflight succeeds, then the live lease is released
            // inside the admission window. The registry must not POST against
            // the now-unowned target.
            await #expect(throws: OpenCodeServiceError.unavailable) {
                _ = try await registry.submitAgentMessage(
                    "peer to a released lease",
                    to: target,
                    admission: {
                        do { try await registry.release(ticket) }
                        catch { Issue.record("fixture release failed: \(error)") }
                        return .open
                    },
                    until: .now + .seconds(3)
                )
            }
            #expect(try fixture.events().contains("get:/api/session/ses_root"))
            #expect(try !fixture.events().contains { $0.hasPrefix("interrupt:\(peerPath)") })

            // The released ticket is not a dispatchable reservation even before
            // any provider work.
            await #expect(throws: OpenCodeServiceError.unavailable) {
                _ = try await registry.submitAgentMessage(
                    "stale ticket", to: target,
                    admission: { .open }, until: .now + .seconds(1))
            }
            #expect(try !fixture.events().contains { $0.hasPrefix("interrupt:\(peerPath)") })
        } catch {
            await registry.shutdown()
            throw error
        }
        await registry.shutdown()
    }

    private func acquire(_ snapshot: OpenCodeServiceSnapshot, host: UUID) -> OpenCodeServiceAcquire {
        .init(hostGeneration: host,
              launch: .init(terminalID: TerminalSessionID(), bridgeID: UUID()),
              authorization: UUID(),
              executablePath: snapshot.runtime.executable.path,
              reportedVersion: snapshot.key.version,
              workingDirectory: snapshot.workingDirectory,
              environment: snapshot.serverEnvironment)
    }

    private func agentMessageToken(_ fixture: OpenCodeServiceFixture) throws -> String? {
        let prefix = "agent-message-token:"
        return try fixture.events().first { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
    }

    private func eventually(timeout: Duration = .seconds(5),
                            _ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while true {
            if try await condition() { return }
            guard ContinuousClock.now < deadline else { throw Wait.timeout }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private enum Wait: Error { case timeout }
}
#endif
