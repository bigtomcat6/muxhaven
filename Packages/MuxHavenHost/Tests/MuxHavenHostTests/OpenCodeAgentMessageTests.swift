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

    @Test func peerDeliveryRechecksAdmissionAtTheFinalSubmissionBoundary() async throws {
        let fixture = try OpenCodeServiceFixture.make(mode: "wire", version: "2.2.5", sseHold: true)
        let host = UUID()
        let registry = OpenCodeServiceRegistry(hostGeneration: host)
        await registry.setRegistrationWindowForTesting(.seconds(5))
        do {
            let (target, ticket) = try await bindTarget(fixture, registry: registry, host: host)
            let gate = SubmissionGate()
            await registry.setAgentMessageRootLookupBarrierForTesting { await gate.close() }
            await #expect(throws: OpenCodeServiceError.unavailable) {
                _ = try await registry.submitAgentMessage("synthetic notice", to: target,
                    admission: { await gate.admission }, until: .now + .seconds(3))
            }
            #expect(try !fixture.events().contains {
                $0 == "interrupt:/api/session/ses_root/\(OpenCodeAgentMessageRoute.peer)"
            })
            try await registry.release(ticket)
        } catch {
            await registry.shutdown()
            throw error
        }
        await registry.shutdown()
    }

    private actor SubmissionGate {
        var admission: OpenCodeAgentMessageAdmission = .open
        func close() { admission = .closed }
    }

    @Test func replacedManualSenderCannotSubmitUsingAnEarlierOpenAdmission() async throws {
        let fixture = try OpenCodeServiceFixture.make(mode: "wire", version: "2.2.5", sseHold: true)
        let host = UUID()
        let registry = OpenCodeServiceRegistry(hostGeneration: host)
        await registry.setRegistrationWindowForTesting(.seconds(5))
        do {
            let (target, ticket) = try await bindTarget(fixture, registry: registry, host: host)
            let earlier = LocalTerminalHost.AgentMessagingNoticePermit()
            await #expect(throws: OpenCodeServiceError.unavailable) {
                _ = try await registry.submitAgentMessage("superseded notice", to: target, admission: {
                    // Model a replacement after the async admission observed
                    // the earlier sender, before the synchronous commit.
                    earlier.revoke()
                    return .open
                }, commit: { prepared in
                    try earlier.submit { prepared.submit() }
                }, until: .now + .seconds(3))
            }
            #expect(try !fixture.events().contains {
                $0 == "interrupt:/api/session/ses_root/\(OpenCodeAgentMessageRoute.peer)"
            })
            try await registry.release(ticket)
        } catch {
            await registry.shutdown()
            throw error
        }
        await registry.shutdown()
    }

    @Test func peerDeliveryDoesNotFollowAReboundTicketToTheSameRoot() async throws {
        let fixture = try OpenCodeServiceFixture.make(mode: "wire", version: "2.2.5", sseHold: true)
        let host = UUID()
        let registry = OpenCodeServiceRegistry(hostGeneration: host)
        await registry.setRegistrationWindowForTesting(.seconds(5))
        do {
            let (target, ticket) = try await bindTarget(fixture, registry: registry, host: host)
            let events = try #require(try await registry.generationEvents(ticket))
            await registry.setAgentMessageRootLookupBarrierForTesting {
                await events.unbind(ticket)
                do { try await registry.bindExecutionRoot(target.root, ticket: ticket, directory: target.directory) }
                catch { Issue.record("Could not rebind the fixture root: \(error)") }
            }
            await #expect(throws: OpenCodeServiceError.unavailable) {
                _ = try await registry.submitAgentMessage("stale notice", to: target,
                    admission: { .open }, until: .now + .seconds(3))
            }
            #expect(try !fixture.events().contains {
                $0 == "interrupt:/api/session/ses_root/\(OpenCodeAgentMessageRoute.peer)"
            })
            let current = try #require(await registry.agentMessageTarget(for: ticket.launch.terminalID,
                                                                        generation: ticket.serviceGeneration))
            #expect(current.root == target.root)
            #expect(current != target)
            try await registry.release(ticket)
        } catch {
            await registry.shutdown()
            throw error
        }
        await registry.shutdown()
    }

    @Test func peerQuestionAnswerValidationUsesLabelsCustomTextAndStrictIndexes() throws {
        let form = try #require(OpenCodeV2Decoding.peerForms(
            Data("""
            {"data":[\(peerQuestionFormJSON(session: "ses_root"))]}
            """.utf8),
            session: HarnessSessionID("ses_root")
        ).first)

        // Every question is answered exactly once by stable zero-based index.
        #expect(form.providerAnswer(
            try #require(AgentMessagingQuestionAnswers(fields: ["0": .text("Blue")]))
        ) == nil)
        #expect(form.providerAnswer(
            try #require(AgentMessagingQuestionAnswers(fields: [
                "0": .text("Blue"), "1": .choices(["Fast"]), "2": .text("extra"),
            ]))
        ) == nil)

        // Selected option labels are resolved to their provider values; custom
        // free text is preserved, including inside a multiselect array.
        let answers = try #require(AgentMessagingQuestionAnswers(fields: [
            "0": .text("Custom color"), "1": .choices(["Fast", "Write a test"]),
        ]))
        let provider = try #require(form.providerAnswer(answers))
        #expect(provider == [
            "q0": .text("Custom color"),
            "q1": .choices(["Fast", "Write a test"]),
        ])
        let body = try JSONEncoder().encode(OpenCodeAgentMessageFormReply(answer: provider))
        let object = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(Set(object.keys) == ["answer"])
        let answer = try #require(object["answer"] as? [String: Any])
        #expect(Set(answer.keys) == ["q0", "q1"])
        #expect(answer["q0"] as? String == "Custom color")
        #expect((answer["q1"] as? [Any])?.compactMap { $0 as? String } == ["Fast", "Write a test"])

        // A single string field cannot take an array and a multiselect cannot
        // take a scalar.
        #expect(form.providerAnswer(
            try #require(AgentMessagingQuestionAnswers(fields: [
                "0": .choices(["Blue"]), "1": .choices(["Fast"]),
            ]))
        ) == nil)
        #expect(form.providerAnswer(
            try #require(AgentMessagingQuestionAnswers(fields: [
                "0": .text("Blue"), "1": .text("Fast"),
            ]))
        ) == nil)

        // The choice list must be unique and non-empty.
        #expect(AgentMessagingQuestionAnswers(fields: [
            "0": .text("Blue"), "1": .choices([]),
        ]) == nil)
        #expect(AgentMessagingQuestionAnswers(fields: [
            "0": .text("Blue"), "1": .choices(["Fast", "Fast"]),
        ]) == nil)
    }

    @Test func peerQuestionAnswerToAnUnknownOptionRequiresCustomText() throws {
        let fixedChoiceForm = try #require(OpenCodeV2Decoding.peerForms(
            Data("""
            {"data":[{
              "id":"frm_fixed","sessionID":"ses_root","title":"Questions",
              "metadata":{"kind":"question"},
              "fields":[{"key":"q0","title":"Color","description":"Pick","type":"string",
                "options":[{"value":"red-id","label":"Red"},{"value":"blue-id","label":"Blue"}],
                "custom":false}]
            }]}
            """.utf8),
            session: HarnessSessionID("ses_root")
        ).first)
        #expect(fixedChoiceForm.providerAnswer(
            try #require(AgentMessagingQuestionAnswers(fields: ["0": .text("Blue")]))
        ) == ["q0": .text("blue-id")])
        #expect(fixedChoiceForm.providerAnswer(
            try #require(AgentMessagingQuestionAnswers(fields: ["0": .text("Purple")]))
        ) == nil)

        let customFreeTextForm = try #require(OpenCodeV2Decoding.peerForms(
            Data("""
            {"data":[{
              "id":"frm_text","sessionID":"ses_root","title":"Questions",
              "metadata":{"kind":"question"},
              "fields":[{"key":"q0","description":"Type a value","type":"string","custom":true}]
            }]}
            """.utf8),
            session: HarnessSessionID("ses_root")
        ).first)
        #expect(customFreeTextForm.providerAnswer(
            try #require(AgentMessagingQuestionAnswers(fields: ["0": .text("free text")]))
        ) == ["q0": .text("free text")])
    }

    @Test func peerPermissionReplyBodyIsExactlyOnceOrReject() throws {
        let once = try JSONEncoder().encode(OpenCodeAgentMessagePermissionReply(decision: .once))
        let reject = try JSONEncoder().encode(OpenCodeAgentMessagePermissionReply(decision: .reject))
        #expect(try JSONSerialization.jsonObject(with: once) as? [String: String] == ["decision": "once"])
        #expect(try JSONSerialization.jsonObject(with: reject) as? [String: String] == ["decision": "reject"])
        #expect(!String(decoding: once, as: UTF8.self).contains("always"))
        #expect(!String(decoding: once, as: UTF8.self).contains("message"))
    }

    @Test func pendingQuestionDiscoveryUsesTheExactBoundRootAndDoesNotPost() async throws {
        let fixture = try OpenCodeServiceFixture.make(
            mode: "wire", version: "2.2.5", sseHold: true,
            pendingForm: peerQuestionFormJSON(session: "ses_root"))
        let host = UUID()
        let socket = FileManager.default.temporaryDirectory.appendingPathComponent("mh-\(UUID().uuidString).sock")
        let registry = OpenCodeServiceRegistry(hostGeneration: host, agentMessageSocket: socket)
        await registry.setRegistrationWindowForTesting(.seconds(5))
        do {
            let (target, ticket) = try await bindTarget(fixture, registry: registry, host: host)
            let pending = try #require(await registry.agentMessagePending(
                for: target, until: .now + .seconds(3)))
            #expect(pending.requestID == "frm_q")
            #expect(pending.pending?.kind == .question)
            #expect(pending.pending?.questions.map(\.question) == ["Pick a color", "Pick tags"])
            #expect(pending.pending?.questions.map(\.multiSelect) == [false, true])

            // A wrong request ID is never a membership match and posts nothing.
            let answers = try #require(AgentMessagingQuestionAnswers(fields: [
                "0": .text("Blue"), "1": .choices(["Fast"]),
            ]))
            await #expect(throws: OpenCodeAgentAnswerError.notPending) {
                _ = try await registry.answerAgentMessage(
                    .question(requestID: "frm_other", fields: answers),
                    to: target,
                    admission: { .open },
                    until: .now + .seconds(3))
            }
            #expect(try fixture.events().filter { $0.hasPrefix("interrupt:") }.isEmpty)
            try await registry.release(ticket)
        } catch {
            await registry.shutdown()
            throw error
        }
        await registry.shutdown()
    }

    @Test func nativeConversationRootIsNotPeerAnswerableWithoutATUIOwnership() async throws {
        let fixture = try OpenCodeServiceFixture.make(
            mode: "wire", version: "2.2.5", sseHold: true,
            pendingForm: peerQuestionFormJSON(session: "ses_root"))
        let host = UUID()
        let socket = FileManager.default.temporaryDirectory.appendingPathComponent("mh-\(UUID().uuidString).sock")
        let registry = OpenCodeServiceRegistry(hostGeneration: host, agentMessageSocket: socket)
        await registry.setRegistrationWindowForTesting(.seconds(5))
        do {
            let snapshot = try fixture.snapshot()
            let root = HarnessSessionID("ses_root")
            let ticket = try await registry.reserveConversation(
                terminalID: TerminalSessionID(), surfaceID: UUID(), snapshot: snapshot,
                pinned: nil, at: .now)
            _ = try await registry.bindConversation(ticket)
            try await registry.bindExecutionRoot(
                root, ticket: ticket, directory: snapshot.workingDirectory)
            let target = try #require(await registry.agentMessageTarget(
                for: ticket.launch.terminalID, generation: ticket.serviceGeneration))
            #expect(await registry.agentMessagePending(
                for: target, until: .now + .seconds(3)) == nil)
            let answers = try #require(AgentMessagingQuestionAnswers(fields: [
                "0": .text("Blue"), "1": .choices(["Fast"]),
            ]))
            await #expect(throws: OpenCodeAgentAnswerError.notPending) {
                _ = try await registry.answerAgentMessage(
                    .question(requestID: "frm_q", fields: answers),
                    to: target,
                    admission: { .open },
                    until: .now + .seconds(3))
            }
            #expect(try !fixture.events().contains {
                $0.hasPrefix("interrupt:/api/session/ses_root/form/")
            })
            try await registry.release(ticket)
        } catch {
            await registry.shutdown()
            throw error
        }
        await registry.shutdown()
    }

    @Test func pendingPermissionDiscoveryIncludesEveryPermissionWithoutProviderDetail() async throws {
        let fixture = try OpenCodeServiceFixture.make(
            mode: "wire", version: "2.2.5", sseHold: true,
            pendingPermission: peerPermissionJSON(id: "per_secret", action: "read", resources: ["/etc/passwd"]))
        let host = UUID()
        let socket = FileManager.default.temporaryDirectory.appendingPathComponent("mh-\(UUID().uuidString).sock")
        let registry = OpenCodeServiceRegistry(hostGeneration: host, agentMessageSocket: socket)
        await registry.setRegistrationWindowForTesting(.seconds(5))
        do {
            let (target, ticket) = try await bindTarget(fixture, registry: registry, host: host)
            let pending = try #require(await registry.agentMessagePending(
                for: target, until: .now + .seconds(3)))
            #expect(pending.requestID == "per_secret")
            #expect(pending.pending == .answerablePermission(requestID: "per_secret"))
            #expect(pending.noticeID == "per_secret")
            #expect(!String(describing: pending).contains("/etc/passwd"))
            try await registry.release(ticket)
        } catch {
            await registry.shutdown()
            throw error
        }
        await registry.shutdown()
    }

    @Test func answerQuestionPostsTheProviderEnvelopeOnceToTheExactRoot() async throws {
        let fixture = try OpenCodeServiceFixture.make(
            mode: "wire", version: "2.2.5", sseHold: true,
            pendingForm: peerQuestionFormJSON(session: "ses_root"),
            formReplyStatus: "204")
        let host = UUID()
        let socket = FileManager.default.temporaryDirectory.appendingPathComponent("mh-\(UUID().uuidString).sock")
        let registry = OpenCodeServiceRegistry(hostGeneration: host, agentMessageSocket: socket)
        await registry.setRegistrationWindowForTesting(.seconds(5))
        do {
            let (target, ticket) = try await bindTarget(fixture, registry: registry, host: host)
            let answers = try #require(AgentMessagingQuestionAnswers(fields: [
                "0": .text("Blue"), "1": .choices(["Fast", "Write a test"]),
            ]))
            // Closed admission is a definite refusal before the single POST.
            await #expect(throws: OpenCodeAgentAnswerError.notPending) {
                _ = try await registry.answerAgentMessage(
                    .question(requestID: "frm_q", fields: answers),
                    to: target,
                    admission: { .closed },
                    until: .now + .seconds(3))
            }
            #expect(try fixture.events().filter { $0.hasPrefix("interrupt:") }.isEmpty)
            let acceptance = try await registry.answerAgentMessage(
                .question(requestID: "frm_q", fields: answers),
                to: target,
                admission: { .open },
                until: .now + .seconds(3))
            #expect(acceptance == .accepted)
            let path = "/api/session/ses_root/form/frm_q/reply"
            #expect(try fixture.events().filter { $0 == "interrupt:\(path)" }.count == 1)
            let body = try #require(try fixture.events().first { $0.hasPrefix("reply-body:\(path):") })
            let json = try #require(try JSONSerialization.jsonObject(
                with: Data(body.dropFirst("reply-body:\(path):".count).utf8)) as? [String: Any])
            #expect(Set(json.keys) == ["answer"])
            let answer = try #require(json["answer"] as? [String: Any])
            #expect(Set(answer.keys) == ["q0", "q1"])
            #expect(answer["q0"] as? String == "Blue")
            #expect((answer["q1"] as? [Any])?.compactMap { $0 as? String } == ["Fast", "Write a test"])

            // The provider still lists the form. A second CLI attempt must not
            // POST again; it gets the existing submitted receipt.
            await #expect(throws: OpenCodeAgentAnswerError.alreadySubmitted) {
                _ = try await registry.answerAgentMessage(
                    .question(requestID: "frm_q", fields: answers),
                    to: target,
                    admission: { .open },
                    until: .now + .seconds(3))
            }
            #expect(try fixture.events().filter { $0 == "interrupt:\(path)" }.count == 1)
            try await registry.release(ticket)
        } catch {
            await registry.shutdown()
            throw error
        }
        await registry.shutdown()
    }

    @Test func answerPermissionUsesOnceOrRejectOnlyAndMapsMissingToNotPending() async throws {
        let fixture = try OpenCodeServiceFixture.make(
            mode: "wire", version: "2.2.5", sseHold: true,
            pendingPermission: peerPermissionJSON(id: "per_secret", action: "read", resources: ["/etc/passwd"]),
            permissionReplyStatus: "204")
        let host = UUID()
        let socket = FileManager.default.temporaryDirectory.appendingPathComponent("mh-\(UUID().uuidString).sock")
        let registry = OpenCodeServiceRegistry(hostGeneration: host, agentMessageSocket: socket)
        await registry.setRegistrationWindowForTesting(.seconds(5))
        do {
            let (target, ticket) = try await bindTarget(fixture, registry: registry, host: host)
            let acceptance = try await registry.answerAgentMessage(
                .permission(requestID: "per_secret", decision: .once),
                to: target,
                permissionAnswersEnabled: { true },
                until: .now + .seconds(3))
            #expect(acceptance == .accepted)
            let path = "/api/session/ses_root/permission/per_secret/reply"
            #expect(try fixture.events().filter { $0 == "interrupt:\(path)" }.count == 1)
            let body = try #require(try fixture.events().first { $0.hasPrefix("reply-body:\(path):") })
            #expect(body == #"reply-body:\#(path):{"decision":"once"}"#)
            #expect(!body.contains("always"))
            try await registry.release(ticket)
        } catch {
            await registry.shutdown()
            throw error
        }
        await registry.shutdown()

        let missing = try OpenCodeServiceFixture.make(
            mode: "wire", version: "2.2.5", sseHold: true,
            pendingPermission: peerPermissionJSON(id: "per_pwd", action: "shell", resources: ["pwd"]),
            permissionReplyStatus: "404")
        let missingHost = UUID()
        let missingSocket = FileManager.default.temporaryDirectory.appendingPathComponent("mh-\(UUID().uuidString).sock")
        let missingRegistry = OpenCodeServiceRegistry(hostGeneration: missingHost, agentMessageSocket: missingSocket)
        await missingRegistry.setRegistrationWindowForTesting(.seconds(5))
        do {
            let (target, ticket) = try await bindTarget(missing, registry: missingRegistry, host: missingHost)
            await #expect(throws: OpenCodeAgentAnswerError.notPending) {
                _ = try await missingRegistry.answerAgentMessage(
                    .permission(requestID: "per_pwd", decision: .reject),
                    to: target,
                    permissionAnswersEnabled: { true },
                    until: .now + .seconds(3))
            }
            let path = "/api/session/ses_root/permission/per_pwd/reply"
            #expect(try missing.events().filter { $0 == "interrupt:\(path)" }.count == 1)
            try await missingRegistry.release(ticket)
        } catch {
            await missingRegistry.shutdown()
            throw error
        }
        await missingRegistry.shutdown()
    }

    @Test func settledFormConflictAndAmbiguousReplyAreNotSuccess() async throws {
        let conflict = try OpenCodeServiceFixture.make(
            mode: "wire", version: "2.2.5", sseHold: true,
            pendingForm: peerQuestionFormJSON(session: "ses_root"),
            formReplyStatus: "409")
        let conflictHost = UUID()
        let conflictSocket = FileManager.default.temporaryDirectory.appendingPathComponent("mh-\(UUID().uuidString).sock")
        let conflictRegistry = OpenCodeServiceRegistry(hostGeneration: conflictHost, agentMessageSocket: conflictSocket)
        await conflictRegistry.setRegistrationWindowForTesting(.seconds(5))
        do {
            let (target, ticket) = try await bindTarget(conflict, registry: conflictRegistry, host: conflictHost)
            let answers = try #require(AgentMessagingQuestionAnswers(fields: [
                "0": .text("Blue"), "1": .choices(["Fast"]),
            ]))
            await #expect(throws: OpenCodeAgentAnswerError.notPending) {
                _ = try await conflictRegistry.answerAgentMessage(
                    .question(requestID: "frm_q", fields: answers),
                    to: target,
                    admission: { .open },
                    until: .now + .seconds(3))
            }
            #expect(try conflict.events().filter {
                $0 == "interrupt:/api/session/ses_root/form/frm_q/reply"
            }.count == 1)
            // A known settled provider request keeps the existing receipt and
            // never posts again.
            await #expect(throws: OpenCodeAgentAnswerError.notPending) {
                _ = try await conflictRegistry.answerAgentMessage(
                    .question(requestID: "frm_q", fields: answers),
                    to: target,
                    admission: { .open },
                    until: .now + .seconds(3))
            }
            #expect(try conflict.events().filter {
                $0 == "interrupt:/api/session/ses_root/form/frm_q/reply"
            }.count == 1)
            try await conflictRegistry.release(ticket)
        } catch {
            await conflictRegistry.shutdown()
            throw error
        }
        await conflictRegistry.shutdown()

        let dropped = try OpenCodeServiceFixture.make(
            mode: "wire", version: "2.2.5", sseHold: true,
            pendingForm: peerQuestionFormJSON(session: "ses_root"),
            formReplyStatus: "drop")
        let droppedHost = UUID()
        let droppedSocket = FileManager.default.temporaryDirectory.appendingPathComponent("mh-\(UUID().uuidString).sock")
        let droppedRegistry = OpenCodeServiceRegistry(hostGeneration: droppedHost, agentMessageSocket: droppedSocket)
        await droppedRegistry.setRegistrationWindowForTesting(.seconds(5))
        do {
            let (target, ticket) = try await bindTarget(dropped, registry: droppedRegistry, host: droppedHost)
            let answers = try #require(AgentMessagingQuestionAnswers(fields: [
                "0": .text("Blue"), "1": .choices(["Fast"]),
            ]))
            await #expect(throws: OpenCodeAgentAnswerError.outcomeUnknown) {
                _ = try await droppedRegistry.answerAgentMessage(
                    .question(requestID: "frm_q", fields: answers),
                    to: target,
                    admission: { .open },
                    until: .now + .seconds(3))
            }
            #expect(try dropped.events().filter {
                $0 == "interrupt:/api/session/ses_root/form/frm_q/reply"
            }.count == 1)
            let snapshot = try dropped.snapshot()
            let unrelated = try await droppedRegistry.reserve(
                requestID: UUID(), acquire: acquire(snapshot, host: droppedHost),
                snapshot: snapshot, at: .now)
            #expect(unrelated.serviceGeneration == ticket.serviceGeneration)
            try await droppedRegistry.release(unrelated)
            // Even when the provider still lists the form, an unknown outcome
            // survives release of an unrelated rootless lease.
            await #expect(throws: OpenCodeAgentAnswerError.outcomeUnknown) {
                _ = try await droppedRegistry.answerAgentMessage(
                    .question(requestID: "frm_q", fields: answers),
                    to: target,
                    admission: { .open },
                    until: .now + .seconds(3))
            }
            #expect(try dropped.events().filter {
                $0 == "interrupt:/api/session/ses_root/form/frm_q/reply"
            }.count == 1)
            try await droppedRegistry.release(ticket)
        } catch {
            await droppedRegistry.shutdown()
            throw error
        }
        await droppedRegistry.shutdown()
    }

    @Test func answerRevalidatesTheLiveLeaseRootAndMembershipBeforeOnePost() async throws {
        let fixture = try OpenCodeServiceFixture.make(
            mode: "wire", version: "2.2.5", sseHold: true,
            pendingForm: peerQuestionFormJSON(session: "ses_root"))
        let host = UUID()
        let socket = FileManager.default.temporaryDirectory.appendingPathComponent("mh-\(UUID().uuidString).sock")
        let registry = OpenCodeServiceRegistry(hostGeneration: host, agentMessageSocket: socket)
        await registry.setRegistrationWindowForTesting(.seconds(5))
        do {
            let (target, ticket) = try await bindTarget(fixture, registry: registry, host: host)
            let answers = try #require(AgentMessagingQuestionAnswers(fields: [
                "0": .text("Blue"), "1": .choices(["Fast"]),
            ]))
            await #expect(throws: OpenCodeAgentAnswerError.notPending) {
                _ = try await registry.answerAgentMessage(
                    .question(requestID: "frm_q", fields: answers),
                    to: target,
                    admission: {
                        do { try await registry.release(ticket) }
                        catch { Issue.record("fixture release failed: \(error)") }
                        return .open
                    },
                    until: .now + .seconds(3))
            }
            #expect(try !fixture.events().contains {
                $0.hasPrefix("interrupt:/api/session/ses_root/form/")
            })
            await #expect(throws: OpenCodeAgentAnswerError.notPending) {
                _ = try await registry.answerAgentMessage(
                    .question(requestID: "frm_q", fields: answers),
                    to: target,
                    admission: { .open },
                    until: .now + .seconds(1))
            }
            #expect(try !fixture.events().contains {
                $0.hasPrefix("interrupt:/api/session/ses_root/form/")
            })
        } catch {
            await registry.shutdown()
            throw error
        }
        await registry.shutdown()
    }

    @Test func waitingOpenCodeNoticeUsesPeerEnvelopeAndMessageRoute() async throws {
        let fixture = try OpenCodeServiceFixture.make(mode: "wire", version: "2.2.5", sseHold: true)
        let host = UUID()
        let socket = FileManager.default.temporaryDirectory.appendingPathComponent("mh-\(UUID().uuidString).sock")
        let registry = OpenCodeServiceRegistry(hostGeneration: host, agentMessageSocket: socket)
        await registry.setRegistrationWindowForTesting(.seconds(5))
        do {
            let (target, ticket) = try await bindTarget(fixture, registry: registry, host: host)
            let terminalID = ticket.launch.terminalID
            let entry = AgentMessagingCatalogueEntry(
                terminalID: terminalID,
                peer: .init(terminalID: terminalID.rawValue.uuidString,
                            shortID: "wa1t3r00", name: "Idle OpenCode",
                            harness: .opencode, directory: target.directory,
                            status: .idle, availability: .receivesNow))
            let notice = AgentMessagingWaitNoticeText.message(for: entry)
            #expect(notice.contains("Idle OpenCode"))
            #expect(notice.contains("wa1t3r00"))
            #expect(notice.contains("agents list --json"))
            #expect(notice.contains("agents answer wa1t3r00"))
            let envelope = try AgentMessagingCatalogue.peerMessage(sender: entry, message: notice)
            #expect(envelope.contains(#""name":"Idle OpenCode""#))
            #expect(envelope.contains(#""shortID":"wa1t3r00""#))

            // An idle OpenCode target still receives the fixed notice through
            // the same provider-role message route as ordinary peer messages.
            let acceptance = try await registry.submitAgentMessage(
                envelope, to: target, admission: { .open },
                until: .now + .seconds(3))
            #expect(acceptance == .accepted)
            let path = "/api/session/ses_root/" + OpenCodeAgentMessageRoute.peer
            #expect(try fixture.events().filter { $0 == "interrupt:\(path)" }.count == 1)
            try await registry.release(ticket)
        } catch {
            await registry.shutdown()
            throw error
        }
        await registry.shutdown()
    }

    private func bindTarget(
        _ fixture: OpenCodeServiceFixture,
        registry: OpenCodeServiceRegistry,
        host: UUID
    ) async throws -> (OpenCodeAgentMessageTarget, OpenCodeServiceTicket) {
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
        return (target, ticket)
    }

    private func peerQuestionFormJSON(session: String) -> String {
        """
        {
          "id": "frm_q", "sessionID": "\(session)", "title": "Questions",
          "metadata": {"kind": "question", "tool": {"id": "tool_q", "messageID": "msg_q"}},
          "fields": [
            {
              "key": "q0", "title": "Color", "description": "Pick a color", "type": "string",
              "options": [{"value": "Red", "label": "Red"}, {"value": "Blue", "label": "Blue"}],
              "custom": true
            },
            {
              "key": "q1", "title": "Tags", "description": "Pick tags", "type": "multiselect",
              "options": [{"value": "Fast", "label": "Fast"}, {"value": "Careful", "label": "Careful"}],
              "custom": true
            }
          ]
        }
        """
    }

    private func peerPermissionJSON(id: String, action: String, resources: [String]) -> String {
        let encoded = resources.map { "\"\($0)\"" }.joined(separator: ",")
        return """
        {"id":"\(id)","sessionID":"ses_root","action":"\(action)","resources":[\(encoded)],"save":[],"source":{"type":"tool","id":"tool_1","messageID":"msg_1"}}
        """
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
