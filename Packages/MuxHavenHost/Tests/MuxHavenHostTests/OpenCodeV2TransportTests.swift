// DRAFT ONLY — ignored SDD scratch. Do not copy into the test target until the
// Task 2 full-suite gate has passed, Task 2 is committed, and the controller
// authorizes promotion. This file is not named, placed or compiled as a test.
//
// Intended destination:
// Packages/MuxHavenHost/Tests/MuxHavenHostTests/OpenCodeV2TransportTests.swift
//
// Every request goes through URLProtocol; no socket, provider, account or Host is
// touched. Fixtures are per-test ports with locked queues, so parallel tests do
// not share request state. Query assertions decode form-style, so a literal "+"
// must be percent-encoded as %2B rather than relying on Foundation's URL parsing.

import Foundation
import MuxHavenCore
@testable import MuxHavenHost
import Testing

#if !canImport(FoundationNetworking)
@Suite(.timeLimit(.minutes(1)))
struct OpenCodeV2TransportTests {
    // MARK: Authentication

    @Test func requestsCarryBasicAuthAndNeverLogPassword() async throws {
        let port = 12501
        let password = "synthetic+secret & 界"
        let (transport, fixture, session) = makeTransport(port: port, password: password)
        defer { session.invalidateAndCancel() }
        fixture.enqueue("GET", "/api/info", .json(#"{"version":"2.2.0"}"#))
        fixture.enqueue("GET", "/api/agent", .json(#"{"location":{"directory":"/work"},"data":[]}"#))
        fixture.enqueue("GET", "/api/session/ses_a/permission", .json(#"{"data":[]}"#))

        let version = try await transport.info()
        #expect(version == "2.2.0")
        _ = try await transport.agents(location: OpenCodeLocationContext(owner: .home, directory: "/work"))
        _ = try await transport.permissions(session: HarnessSessionID("ses_a"))

        let expected = "Basic " + Data(("opencode:" + password).utf8).base64EncodedString()
        #expect(fixture.requests.count == 3)
        for request in fixture.requests {
            #expect(request.header("Authorization") == expected)
            #expect(!request.url.absoluteString.contains(password))
        }
        #expect(!String(describing: transport).contains(password))
        #expect(!String(reflecting: transport).contains(password))
        let endpoint = OpenCodeServiceEndpoint(url: URL(string: "http://127.0.0.1:\(port)")!, password: password)
        #expect(!endpoint.description.contains(password))
        #expect(!endpoint.debugDescription.contains(password))
    }

    // MARK: Session actions

    @Test func interruptSendsResumeTrueQueryAndNoBody() async throws {
        let port = 12502
        let (transport, fixture, session) = makeTransport(port: port)
        defer { session.invalidateAndCancel() }
        fixture.enqueue("POST", "/api/session/ses_a/interrupt", .json(#"{"interrupted":true}"#))

        let result = try await transport.perform(.interrupt, session: HarnessSessionID("ses_a"))
        #expect(result == nil)
        let request = try #require(fixture.requests.first)
        #expect(fixture.requests.count == 1)
        #expect(request.method == "POST")
        #expect(request.url.path == "/api/session/ses_a/interrupt")
        #expect(formValue("resume", in: request.url) == "true")
        #expect(queryNames(request.url) == ["resume"])
        #expect(request.body == nil)
    }

    @Test func createNestsLocationAndForkUnwrapsData() async throws {
        let port = 12503
        let (transport, fixture, session) = makeTransport(port: port)
        defer { session.invalidateAndCancel() }
        let directory = "/work/café + tea & 界"
        fixture.enqueue("POST", "/api/session", .json(
            "{\"data\":\(sessionInfo(id: "ses_created", directory: directory))}"
        ))
        fixture.enqueue("POST", "/api/session/ses_parent/fork", .json(
            "{\"data\":\(sessionInfo(id: "ses_fork", parentID: "ses_parent", directory: directory))}"
        ))

        let created = try await transport.create(location: location(directory: directory))
        #expect(created == HarnessSessionID("ses_created"))
        let forked = try await transport.perform(.fork(before: "msg_1"), session: HarnessSessionID("ses_parent"))
        #expect(forked == HarnessSessionID("ses_fork"))

        #expect(fixture.requests.count == 2)
        let createRequest = fixture.requests[0]
        #expect(createRequest.method == "POST")
        #expect(createRequest.url.path == "/api/session")
        #expect(queryNames(createRequest.url).isEmpty)
        let createBody = try bodyObject(createRequest)
        #expect(Set(createBody.keys) == ["location"])
        let createLocation = try #require(createBody["location"] as? [String: Any])
        #expect(Set(createLocation.keys) == ["directory"])
        #expect(createLocation["directory"] as? String == directory)

        let forkRequest = fixture.requests[1]
        #expect(forkRequest.method == "POST")
        #expect(forkRequest.url.path == "/api/session/ses_parent/fork")
        let forkBody = try bodyObject(forkRequest)
        #expect(Set(forkBody.keys) == ["before"])
        #expect(forkBody["before"] as? String == "msg_1")
    }

    @Test func formReplyWrapsAnswerAndPreservesOptionValues() async throws {
        let port = 12504
        let (transport, fixture, session) = makeTransport(port: port)
        defer { session.invalidateAndCancel() }
        fixture.enqueue("POST", "/api/session/ses_a/form/frm_1/reply", .noContent())

        let action = OpenCodeConversationAction.replyForm(id: "frm_1", values: [
            "note": .text("literal + 100% & 界"),
            "mode": .choices(["fast", "careful"]),
            "confirm": .bool(true),
        ])
        let result = try await transport.perform(action, session: HarnessSessionID("ses_a"))
        #expect(result == nil)
        let request = try #require(fixture.requests.first)
        #expect(fixture.requests.count == 1)
        #expect(request.method == "POST")
        #expect(request.url.path == "/api/session/ses_a/form/frm_1/reply")
        let body = try bodyObject(request)
        #expect(Set(body.keys) == ["answer"])
        let answer = try #require(body["answer"] as? [String: Any])
        #expect(Set(answer.keys) == ["note", "mode", "confirm"])
        #expect(answer["note"] as? String == "literal + 100% & 界")
        #expect((answer["mode"] as? [Any])?.compactMap { $0 as? String } == ["fast", "careful"])
        #expect(answer["confirm"] as? Bool == true)
    }

    @Test func peerPendingReadsTheSessionFormAndPermissionWrappers() async throws {
        let (transport, fixture, session) = makeTransport(port: 12670)
        defer { session.invalidateAndCancel() }
        fixture.enqueue("GET", "/api/session/ses_root/form", .json("""
        {"data":[{
          "id":"frm_q","sessionID":"ses_root","title":"Questions",
          "metadata":{"kind":"question"},
          "fields":[{"key":"q0","title":"Color","description":"Pick a color","type":"string",
            "options":[{"value":"Red","label":"Red"},{"value":"Blue","label":"Blue"}],
            "custom":true}]
        }]}
        """))
        fixture.enqueue("GET", "/api/session/ses_root/permission", .json("""
        {"data":[
          {"id":"per_pwd","sessionID":"ses_root","action":"shell","resources":["pwd"],"save":[]},
          {"id":"per_secret","sessionID":"ses_root","action":"read","resources":["/etc/passwd"],"save":[]}
        ]}
        """))

        let forms = try await transport.peerPendingForms(session: HarnessSessionID("ses_root"), until: .now + .seconds(10))
        #expect(forms.map(\.id) == ["frm_q"])
        #expect(forms.first?.fields.first?.question == "Pick a color")
        let permissions = try await transport.peerPendingPermissions(session: HarnessSessionID("ses_root"), until: .now + .seconds(10))
        #expect(permissions.count == 2)
        #expect(permissions[0] == .answerable(OpenCodeAgentMessagePermission(
            requestID: "per_pwd", session: HarnessSessionID("ses_root"))))
        #expect(permissions[1] == .answerable(OpenCodeAgentMessagePermission(
            requestID: "per_secret", session: HarnessSessionID("ses_root"))))
        #expect(!String(describing: permissions).contains("/etc/passwd"))

        #expect(fixture.requests.map { "\($0.method) \($0.url.path)" } == [
            "GET /api/session/ses_root/form",
            "GET /api/session/ses_root/permission",
        ])
        let expected = "Basic " + Data(("opencode:" + "synthetic-password").utf8).base64EncodedString()
        #expect(fixture.requests.allSatisfy { $0.header("Authorization") == expected })
    }

    @Test func peerPendingStopsAtTheFirstAnswerableQuestionWithoutReadingPermissions() async throws {
        let (transport, fixture, session) = makeTransport(port: 12671)
        defer { session.invalidateAndCancel() }
        fixture.enqueue("GET", "/api/session/ses_root/form", .json("""
        {"data":[{
          "id":"frm_q","sessionID":"ses_root","title":"Questions",
          "metadata":{"kind":"question"},
          "fields":[{"key":"q0","description":"Pick","type":"string","custom":true}]
        }]}
        """))

        let pending = try await transport.peerPending(session: HarnessSessionID("ses_root"), until: .now + .seconds(10))
        #expect(pending?.requestID == "frm_q")
        #expect(pending?.pending?.kind == .question)
        #expect(fixture.requests.map { "\($0.method) \($0.url.path)" } == [
            "GET /api/session/ses_root/form",
        ])
    }

    @Test func peerPendingFallsBackToEveryPermissionWithoutProviderDetail() async throws {
        let (safeTransport, safeFixture, safeSession) = makeTransport(port: 12672)
        defer { safeSession.invalidateAndCancel() }
        safeFixture.enqueue("GET", "/api/session/ses_root/form", .json(#"{"data":[]}"#))
        safeFixture.enqueue("GET", "/api/session/ses_root/permission", .json("""
        {"data":[{"id":"per_git","sessionID":"ses_root","action":"shell","resources":["git status --short"]}]}
        """))
        let safePending = try await safeTransport.peerPending(session: HarnessSessionID("ses_root"), until: .now + .seconds(10))
        #expect(safePending?.pending == AgentMessagingPending.answerablePermission(requestID: "per_git"))

        let (allTransport, allFixture, allSession) = makeTransport(port: 12673)
        defer { allSession.invalidateAndCancel() }
        allFixture.enqueue("GET", "/api/session/ses_root/form", .json(#"{"data":[]}"#))
        allFixture.enqueue("GET", "/api/session/ses_root/permission", .json("""
        {"data":[{"id":"per_secret","sessionID":"ses_root","action":"read","resources":["/etc/passwd"]}]}
        """))
        let allPending = try await allTransport.peerPending(session: HarnessSessionID("ses_root"), until: .now + .seconds(10))
        #expect(allPending?.requestID == "per_secret")
        #expect(allPending?.pending == AgentMessagingPending.answerablePermission(requestID: "per_secret"))
        #expect(!String(describing: allPending).contains("/etc/passwd"))
    }

    @Test func forkOmitsBeforeWhenNil() async throws {
        let port = 12512
        let (transport, fixture, session) = makeTransport(port: port)
        defer { session.invalidateAndCancel() }
        fixture.enqueue("POST", "/api/session/ses_parent/fork", .json(
            "{\"data\":\(sessionInfo(id: "ses_fork", parentID: "ses_parent"))}"
        ))

        let forked = try await transport.perform(.fork(before: nil), session: HarnessSessionID("ses_parent"))
        #expect(forked == HarnessSessionID("ses_fork"))
        let request = try #require(fixture.requests.first)
        #expect(request.url.path == "/api/session/ses_parent/fork")
        let body = try bodyObject(request)
        #expect(body.isEmpty)
    }

    @Test func forkPassesBefore() async throws {
        let port = 12513
        let (transport, fixture, session) = makeTransport(port: port)
        defer { session.invalidateAndCancel() }
        fixture.enqueue("POST", "/api/session/ses_parent/fork", .json(
            "{\"data\":\(sessionInfo(id: "ses_fork", parentID: "ses_parent"))}"
        ))

        _ = try await transport.perform(.fork(before: "msg_9"), session: HarnessSessionID("ses_parent"))
        let request = try #require(fixture.requests.first)
        let body = try bodyObject(request)
        #expect(Set(body.keys) == ["before"])
        #expect(body["before"] as? String == "msg_9")
    }

    @Test func sendCommitsStagedRevertFirst() async throws {
        let port = 12514
        let (transport, fixture, session) = makeTransport(port: port)
        defer { session.invalidateAndCancel() }
        fixture.enqueue("GET", "/api/session/ses_a", .json(
            "{\"data\":\(sessionInfo(id: "ses_a", stagedRevert: true))}"
        ))
        fixture.enqueue("POST", "/api/session/ses_a/revert/commit", .noContent())
        fixture.enqueue("POST", "/api/session/ses_a/prompt", .json(#"{"data":{"id":"ses_a"}}"#))

        let literal = "send literal + 100% & 界"
        let result = try await transport.perform(
            .send(text: literal, files: [], requestID: UUID()),
            session: HarnessSessionID("ses_a")
        )
        #expect(result == nil)
        #expect(fixture.requests.map { "\($0.method) \($0.url.path)" } == [
            "GET /api/session/ses_a",
            "POST /api/session/ses_a/revert/commit",
            "POST /api/session/ses_a/prompt",
        ])
        #expect(queryNames(fixture.requests[0].url).isEmpty)
        #expect(fixture.requests[1].body == nil)
        let prompt = try bodyObject(fixture.requests[2])
        #expect(Set(prompt.keys) == ["text", "delivery"])
        #expect(prompt["text"] as? String == literal)
        // Upstream defaults an omitted delivery to steer. The GUI's send is a queued
        // admission even while idle; the provider processes that queue at the next
        // idle boundary, so the field is explicit rather than relying on the default.
        #expect(prompt["delivery"] as? String == "queue")
    }

    @Test func agentMessagePeerRouteIsTextOnlySteerWithoutCommittingRevert() async throws {
        let (transport, fixture, session) = makeTransport(port: 12661)
        defer { session.invalidateAndCancel() }
        let peerPath = "/api/session/ses_a/" + OpenCodeAgentMessageRoute.peer
        fixture.enqueue("GET", "/api/session/ses_a", .json(
            "{\"data\":\(sessionInfo(id: "ses_a", directory: "/work"))}"
        ))
        fixture.enqueue("POST", peerPath, .json(#"{"data":{"id":"ses_a"}}"#))

        let result = try await transport.submitAgentMessage(
            .init(text: "peer envelope + 界", session: HarnessSessionID("ses_a"), directory: "/work"),
            admission: { .open },
            until: .now + .seconds(2)
        )

        #expect(result == .accepted)
        #expect(fixture.requests.map { "\($0.method) \($0.url.path)" } == [
            "GET /api/session/ses_a",
            "POST \(peerPath)",
        ])
        #expect(!fixture.requests.contains { $0.url.path.contains("revert") })
        let prompt = try bodyObject(fixture.requests[1])
        #expect(Set(prompt.keys) == ["text", "delivery"])
        #expect(prompt["text"] as? String == "peer envelope + 界")
        // The default is steer on the pinned versions; it is before the next
        // model call and never an interrupt of the in-flight provider request.
        #expect(prompt["delivery"] as? String == "steer")
        #expect(fixture.requests[1].timeoutInterval > 0)
        #expect(fixture.requests[1].timeoutInterval <= 2)
    }

    @Test func agentMessagePromptClosedAdmissionMakesNoPost() async throws {
        let (transport, fixture, session) = makeTransport(port: 12662)
        defer { session.invalidateAndCancel() }
        fixture.enqueue("GET", "/api/session/ses_a", .json(
            "{\"data\":\(sessionInfo(id: "ses_a", directory: "/work"))}"
        ))
        let admission = AdmissionRecorder(.closed)

        await #expect(throws: OpenCodeServiceError.unavailable) {
            _ = try await transport.submitAgentMessage(
                .init(text: "blocked", session: HarnessSessionID("ses_a"), directory: "/work"),
                admission: { await admission.next() },
                until: .now + .seconds(2)
            )
        }
        #expect(await admission.count() == 1)
        #expect(fixture.requests.map { "\($0.method) \($0.url.path)" } == ["GET /api/session/ses_a"])
    }

    @Test func agentMessagePromptRejectsAMovedRootBeforeAdmission() async throws {
        let (transport, fixture, session) = makeTransport(port: 12663)
        defer { session.invalidateAndCancel() }
        fixture.enqueue("GET", "/api/session/ses_a", .json(
            "{\"data\":\(sessionInfo(id: "ses_a", directory: "/other"))}"
        ))
        let admission = AdmissionRecorder(.open)

        await #expect(throws: OpenCodeServiceError.invalidRequest) {
            _ = try await transport.submitAgentMessage(
                .init(text: "peer", session: HarnessSessionID("ses_a"), directory: "/work"),
                admission: { await admission.next() },
                until: .now + .seconds(2)
            )
        }
        #expect(await admission.count() == 0)
        #expect(fixture.requests.map { "\($0.method) \($0.url.path)" } == ["GET /api/session/ses_a"])
    }

    @Test func agentMessagePromptDoesNotRetryARejectedPost() async throws {
        let (transport, fixture, session) = makeTransport(port: 12664)
        defer { session.invalidateAndCancel() }
        let peerPath = "/api/session/ses_a/" + OpenCodeAgentMessageRoute.peer
        fixture.enqueue("GET", "/api/session/ses_a", .json(
            "{\"data\":\(sessionInfo(id: "ses_a", directory: "/work"))}"
        ))
        fixture.enqueue("POST", peerPath, .json(#"{"error":"rejected"}"#, status: 500))

        await #expect(throws: OpenCodeV2TransportError.httpStatus(500)) {
            _ = try await transport.submitAgentMessage(
                .init(text: "peer", session: HarnessSessionID("ses_a"), directory: "/work"),
                admission: { .open },
                until: .now + .seconds(2)
            )
        }
        #expect(fixture.requests.map { "\($0.method) \($0.url.path)" } == [
            "GET /api/session/ses_a",
            "POST \(peerPath)",
        ])
    }

    @Test func agentMessagePromptReportsUnknownAfterADispatchedTransportFailure() async throws {
        let (transport, fixture, session) = makeTransport(port: 12761)
        defer { session.invalidateAndCancel() }
        let peerPath = "/api/session/ses_a/" + OpenCodeAgentMessageRoute.peer
        fixture.enqueue("GET", "/api/session/ses_a", .json(
            "{\"data\":\(sessionInfo(id: "ses_a", directory: "/work"))}"
        ))
        // The POST reaches the fake endpoint, then the connection fails. The
        // provider may already have accepted the text, so this is neither a
        // refusal nor a safe retry.
        fixture.enqueue("POST", peerPath, .failure(URLError(.networkConnectionLost)))

        await #expect(throws: OpenCodeAgentMessageError.outcomeUnknown) {
            _ = try await transport.submitAgentMessage(
                .init(text: "peer", session: HarnessSessionID("ses_a"), directory: "/work"),
                admission: { .open },
                until: .now + .seconds(2)
            )
        }
        #expect(fixture.requests.map { "\($0.method) \($0.url.path)" } == [
            "GET /api/session/ses_a",
            "POST \(peerPath)",
        ])
    }

    @Test func agentMessagePromptPreflightTransportFailureIsADefiniteRefusal() async throws {
        let (transport, fixture, session) = makeTransport(port: 12762)
        defer { session.invalidateAndCancel() }
        // The root read is before the dispatch boundary: no text can have left
        // the Host, so this must stay a definite refusal, not an unknown outcome.
        fixture.enqueue("GET", "/api/session/ses_a", .failure(URLError(.cannotConnectToHost)))

        await #expect(throws: OpenCodeServiceError.unavailable) {
            _ = try await transport.submitAgentMessage(
                .init(text: "peer", session: HarnessSessionID("ses_a"), directory: "/work"),
                admission: { .open },
                until: .now + .seconds(2)
            )
        }
        #expect(fixture.requests.map { "\($0.method) \($0.url.path)" } == [
            "GET /api/session/ses_a",
        ])
    }

    @Test func agentMessagePromptBoundsTheResponseDeadline() async throws {
        let (transport, fixture, session) = makeTransport(port: 12665)
        defer { session.invalidateAndCancel() }
        let peerPath = "/api/session/ses_a/" + OpenCodeAgentMessageRoute.peer
        fixture.enqueue("GET", "/api/session/ses_a", .json(
            "{\"data\":\(sessionInfo(id: "ses_a", directory: "/work"))}"
        ))
        fixture.enqueue("POST", peerPath, .sse([], finish: false))

        // A full-suite scheduling stall must not turn this bounded-deadline
        // assertion into a false timeout. The verified property is that the
        // request timeout is derived from the caller deadline and stays bounded.
        let deadline = ContinuousClock.now + .seconds(30)
        let result = try await transport.submitAgentMessage(
            .init(text: "peer", session: HarnessSessionID("ses_a"), directory: "/work"),
            admission: { .open },
            until: deadline
        )
        // Headers are the provider acknowledgement; the response body is not
        // awaited or treated as completion evidence, so this returns promptly.
        #expect(result == .accepted)
        #expect(fixture.requests.count == 2)
        let prompt = try #require(fixture.requests.last)
        #expect(prompt.timeoutInterval > 0)
        #expect(prompt.timeoutInterval <= 30)
    }

    @Test func agentMessagePromptRejectsAnExpiredDeadlineBeforeAnyRequest() async throws {
        let (transport, fixture, session) = makeTransport(port: 12667)
        defer { session.invalidateAndCancel() }

        await #expect(throws: OpenCodeServiceError.startupTimedOut) {
            _ = try await transport.submitAgentMessage(
                .init(text: "peer", session: HarnessSessionID("ses_a"), directory: "/work"),
                admission: { .open },
                until: .now - .seconds(1)
            )
        }
        #expect(fixture.requests.isEmpty)
    }

    @Test func sessionAncestryReadsOnlyTheExactParentChain() async throws {
        let (transport, fixture, session) = makeTransport(port: 12666)
        defer { session.invalidateAndCancel() }
        fixture.enqueue("GET", "/api/session/ses_child", .json(
            "{\"data\":\(sessionInfo(id: "ses_child", parentID: "ses_parent", directory: "/work"))}"
        ))
        fixture.enqueue("GET", "/api/session/ses_parent", .json(
            "{\"data\":\(sessionInfo(id: "ses_parent", parentID: "ses_root", directory: "/work"))}"
        ))
        fixture.enqueue("GET", "/api/session/ses_root", .json(
            "{\"data\":\(sessionInfo(id: "ses_root", directory: "/work"))}"
        ))

        let ancestry = try await transport.sessionAncestry(
            HarnessSessionID("ses_child"), directory: "/work", until: .now + .seconds(2))

        #expect(ancestry.root == HarnessSessionID("ses_root"))
        #expect(ancestry.directory == "/work")
        #expect(fixture.requests.map(\.url.path) == [
            "/api/session/ses_child",
            "/api/session/ses_parent",
            "/api/session/ses_root",
        ])
    }

    @Test func legacyMentionRejectedBeforeRevertCommitOrPrompt() async throws {
        let port = 12620
        let (transport, fixture, session) = makeTransport(port: port)
        defer { session.invalidateAndCancel() }
        // Script the exact mutating send path: a legacy mention must be rejected
        // before even reading session state, staging a revert commit, or prompting.
        fixture.enqueue("GET", "/api/session/ses_a", .json(
            "{\"data\":\(sessionInfo(id: "ses_a", stagedRevert: true))}"
        ))
        fixture.enqueue("POST", "/api/session/ses_a/revert/commit", .noContent())
        fixture.enqueue("POST", "/api/session/ses_a/prompt", .json(#"{"data":{"id":"ses_a"}}"#))

        for mention in ["legacy mention", ""] {
            let action = OpenCodeConversationAction.send(
                text: "blocked",
                files: [OpenCodePromptFile(
                    uri: "file:///synthetic/notes.txt",
                    name: "notes.txt",
                    description: "Synthetic notes",
                    mention: mention
                )],
                requestID: UUID()
            )
            await #expect(throws: OpenCodeV2TransportError.unsupportedLegacyMention) {
                _ = try await transport.perform(action, session: HarnessSessionID("ses_a"))
            }
        }
        #expect(fixture.requests.isEmpty)
    }

    @Test func nilMentionSendPreservesAttachmentFields() async throws {
        let port = 12621
        let (transport, fixture, session) = makeTransport(port: port)
        defer { session.invalidateAndCancel() }
        fixture.enqueue("GET", "/api/session/ses_a", .json(
            "{\"data\":\(sessionInfo(id: "ses_a"))}"
        ))
        fixture.enqueue("POST", "/api/session/ses_a/prompt", .json(#"{"data":{"id":"ses_a"}}"#))

        let file = OpenCodePromptFile(
            uri: "file:///work/source%20file.swift",
            name: "source file.swift",
            description: "literal + 100% & 界",
            mention: nil
        )
        _ = try await transport.perform(
            .send(text: "explain", files: [file], requestID: UUID()),
            session: HarnessSessionID("ses_a")
        )
        #expect(fixture.requests.map { "\($0.method) \($0.url.path)" } == [
            "GET /api/session/ses_a",
            "POST /api/session/ses_a/prompt",
        ])
        let prompt = try bodyObject(fixture.requests[1])
        let files = try #require(prompt["files"] as? [[String: Any]])
        #expect(files.count == 1)
        #expect(files[0]["uri"] as? String == file.uri)
        #expect(files[0]["name"] as? String == file.name)
        #expect(files[0]["description"] as? String == file.description)
        #expect(files[0]["mention"] == nil)
    }

    @Test func performMapsRemainingActionsToPinnedRoutes() async throws {
        let port = 12520
        let (transport, fixture, session) = makeTransport(port: port)
        defer { session.invalidateAndCancel() }
        fixture.enqueue("POST", "/api/session/ses_a/background", .noContent())
        fixture.enqueue("POST", "/api/session/ses_a/compact", .json(#"{"data":{}}"#))
        fixture.enqueue("POST", "/api/session/ses_a/permission/per_1/reply", .noContent())
        fixture.enqueue("POST", "/api/session/ses_a/permission/per_2/reply", .noContent())
        fixture.enqueue("DELETE", "/api/session/ses_a/form/frm_1", .noContent())
        fixture.enqueue("DELETE", "/api/session/ses_a/revert", .noContent())
        fixture.enqueue("POST", "/api/session/ses_a/agent", .noContent())
        fixture.enqueue("POST", "/api/session/ses_a/model", .noContent(), .noContent())
        fixture.enqueue("POST", "/api/session/ses_a/command", .noContent())
        fixture.enqueue("DELETE", "/api/session/ses_a/inbox/msg_q1", .noContent())
        fixture.enqueue("PATCH", "/api/session/ses_a/inbox/msg_q2", .noContent())

        let target = HarnessSessionID("ses_a")
        let actions: [OpenCodeConversationAction] = [
            .background,
            .compact,
            .replyPermission(id: "per_1", decision: .always, message: "remember"),
            .replyPermission(id: "per_2", decision: .reject, message: nil),
            .cancelForm(id: "frm_1"),
            .clearRevert,
            .selectAgent("build"),
            .selectModel(providerID: "provider", modelID: "model", variant: "xhigh"),
            .selectModel(providerID: "provider", modelID: "model", variant: nil),
            .runCommand(name: "init", arguments: "--fast"),
            .cancelQueued(id: "msg_q1"),
            .steerQueued(id: "msg_q2"),
        ]
        for action in actions {
            #expect(try await transport.perform(action, session: target) == nil)
        }
        #expect(try await transport.perform(.showSession(HarnessSessionID("ses_child")), session: target) == nil)

        #expect(fixture.requests.count == 12)
        #expect(fixture.requests.map { "\($0.method) \($0.url.path)" } == [
            "POST /api/session/ses_a/background",
            "POST /api/session/ses_a/compact",
            "POST /api/session/ses_a/permission/per_1/reply",
            "POST /api/session/ses_a/permission/per_2/reply",
            "DELETE /api/session/ses_a/form/frm_1",
            "DELETE /api/session/ses_a/revert",
            "POST /api/session/ses_a/agent",
            "POST /api/session/ses_a/model",
            "POST /api/session/ses_a/model",
            "POST /api/session/ses_a/command",
            "DELETE /api/session/ses_a/inbox/msg_q1",
            "PATCH /api/session/ses_a/inbox/msg_q2",
        ])
        #expect(fixture.requests.allSatisfy { queryNames($0.url).isEmpty })
        #expect(fixture.requests[0].body == nil)
        #expect(try bodyObject(fixture.requests[1]).isEmpty)
        let firstPermission = try bodyObject(fixture.requests[2])
        #expect(firstPermission["decision"] as? String == "always")
        #expect(firstPermission["message"] as? String == "remember")
        let secondPermission = try bodyObject(fixture.requests[3])
        #expect(Set(secondPermission.keys) == ["decision"])
        #expect(secondPermission["decision"] as? String == "reject")
        #expect(fixture.requests[4].body == nil)
        #expect(fixture.requests[5].body == nil)
        #expect(try bodyObject(fixture.requests[6])["agent"] as? String == "build")

        let model = try bodyObject(fixture.requests[7])
        let modelValue = try #require(model["model"] as? [String: Any])
        #expect(modelValue["providerID"] as? String == "provider")
        #expect(modelValue["id"] as? String == "model")
        #expect(modelValue["variant"] as? String == "xhigh")
        let modelWithoutVariant = try bodyObject(fixture.requests[8])
        let plainModel = try #require(modelWithoutVariant["model"] as? [String: Any])
        #expect(Set(plainModel.keys) == ["providerID", "id"])
        #expect(plainModel["variant"] == nil)

        let command = try bodyObject(fixture.requests[9])
        #expect(command["name"] as? String == "init")
        #expect(command["text"] as? String == "--fast")
        #expect(fixture.requests[10].body == nil)
        let steer = try bodyObject(fixture.requests[11])
        #expect(Set(steer.keys) == ["delivery"])
        #expect(steer["delivery"] as? String == "steer")
    }

    @Test func revertInterruptsAndWaitsOnlyWhenRunning() async throws {
        let port = 12521
        let (transport, fixture, session) = makeTransport(port: port)
        defer { session.invalidateAndCancel() }
        fixture.enqueue("GET", "/api/session/active",
            .json(#"{"data":{"ses_a":{"type":"running"}}}"#),
            .json(#"{"data":{}}"#))
        fixture.enqueue("POST", "/api/session/ses_a/interrupt", .json(#"{"interrupted":true}"#))
        fixture.enqueue("POST", "/api/experimental/session/ses_a/wait", .noContent())
        fixture.enqueue("POST", "/api/session/ses_a/revert/stage",
            .json(#"{"data":{"messageID":"msg_1"}}"#),
            .json(#"{"data":{"messageID":"msg_1"}}"#))

        let target = HarnessSessionID("ses_a")
        #expect(try await transport.perform(.revert(messageID: "msg_1"), session: target) == nil)
        #expect(try await transport.perform(.revert(messageID: "msg_1"), session: target) == nil)

        #expect(fixture.requests.map { "\($0.method) \($0.url.path)" } == [
            "GET /api/session/active",
            "POST /api/session/ses_a/interrupt",
            "POST /api/experimental/session/ses_a/wait",
            "POST /api/session/ses_a/revert/stage",
            "GET /api/session/active",
            "POST /api/session/ses_a/revert/stage",
        ])
        #expect(queryNames(fixture.requests[1].url).isEmpty)
        #expect(fixture.requests[1].body == nil)
        #expect(fixture.requests[2].body == nil)
        #expect(try bodyObject(fixture.requests[3])["messageID"] as? String == "msg_1")
        #expect(try bodyObject(fixture.requests[5])["messageID"] as? String == "msg_1")
    }

    @Test func setEnvironmentSendsVariables() async throws {
        let port = 12522
        let (transport, fixture, session) = makeTransport(port: port)
        defer { session.invalidateAndCancel() }
        fixture.enqueue("PUT", "/api/session/ses_a/environment", .noContent())
        let variables = ["PATH": "/synthetic/bin", "HOME": "/synthetic/home"]

        try await transport.setEnvironment(HarnessSessionID("ses_a"), variables)
        let request = try #require(fixture.requests.first)
        #expect(fixture.requests.count == 1)
        #expect(request.method == "PUT")
        #expect(request.url.path == "/api/session/ses_a/environment")
        #expect(queryNames(request.url).isEmpty)
        let body = try bodyObject(request)
        #expect(Set(body.keys) == ["variables"])
        #expect(body["variables"] as? [String: String] == variables)
    }

    @Test func inboxAdmitsOnlyUserQueueTextPrompts() async throws {
        let port = 12523
        let (transport, fixture, session) = makeTransport(port: port)
        defer { session.invalidateAndCancel() }
        fixture.enqueue("GET", "/api/session/ses_a/inbox", .json("""
        {"data":[
          {"id":"msg_u","type":"user","sessionID":"ses_a","delivery":"queue",
           "time":{"created":1},"payload":{"text":"first"}},
          {"id":"msg_v","type":"user","sessionID":"ses_a","delivery":"queue",
           "time":{"created":2},"payload":{"text":"second"}},
          {"id":"msg_s","type":"synthetic","sessionID":"ses_a","delivery":"queue",
           "time":{"created":3},"payload":{"text":"synthetic"}},
          {"id":"msg_steer","type":"user","sessionID":"ses_a","delivery":"steer",
           "time":{"created":4},"payload":{"text":"steer"}},
          {"id":"msg_missing","type":"user","sessionID":"ses_a",
           "time":{"created":5},"payload":{"text":"missing"}},
          {"id":"msg_null","type":"user","sessionID":"ses_a","delivery":null,
           "time":{"created":6},"payload":{"text":"null"}},
          {"id":"msg_unknown","type":"user","sessionID":"ses_a","delivery":"later",
           "time":{"created":7},"payload":{"text":"unknown"}},
          {"id":"msg_notext","type":"user","sessionID":"ses_a","delivery":"queue",
           "time":{"created":8},"payload":{}},
          {"id":"msg_c","type":"compaction","sessionID":"ses_a","delivery":"queue",
           "time":{"created":9},"payload":{}},
          {"id":"msg_m","type":"move","sessionID":"ses_a","delivery":"queue",
           "time":{"created":10},"payload":{"location":{"directory":"/work"},"projectID":"prj_1"}}
        ]}
        """))

        let queued = try await transport.inbox(HarnessSessionID("ses_a"))
        #expect(queued == [
            OpenCodeQueuedPrompt(id: "msg_u", text: "first"),
            OpenCodeQueuedPrompt(id: "msg_v", text: "second"),
        ])
        let request = try #require(fixture.requests.first)
        #expect(fixture.requests.count == 1)
        #expect(request.url.path == "/api/session/ses_a/inbox")
        #expect(queryNames(request.url).isEmpty)
    }

    @Test func inboxMalformedTypeFailsInsteadOfBeingCoerced() async throws {
        let port = 12533
        let (transport, fixture, session) = makeTransport(port: port)
        defer { session.invalidateAndCancel() }
        fixture.enqueue("GET", "/api/session/ses_a/inbox", .json("""
        {"data":[
          {"id":"msg_bad","type":17,"sessionID":"ses_a","delivery":"queue",
           "time":{"created":1},"payload":{"text":"not user"}}
        ]}
        """))

        let failure: (any Error)?
        do {
            _ = try await transport.inbox(HarnessSessionID("ses_a"))
            failure = nil
        } catch {
            failure = error
        }
        let error = try #require(failure)
        #expect(error is DecodingError)
    }

    @Test func agentModelAndCommandOptionsDecodeAtBoundary() async throws {
        let port = 12524
        let (transport, fixture, session) = makeTransport(port: port)
        defer { session.invalidateAndCancel() }
        let location = OpenCodeLocationContext(owner: .home, directory: "/work")
        fixture.enqueue("GET", "/api/agent", .json("""
        {"location":{"directory":"/work"},"data":[{"id":"build","name":"Build","color":"#4EC9B0"}]}
        """))
        fixture.enqueue("GET", "/api/model", .json("""
        {"location":{"directory":"/work"},"data":[{
          "id":"catalog_model","modelID":"claude","providerID":"anthropic","name":"Claude",
          "variants":[{"id":"xhigh"},{"id":"fast"}]
        }]}
        """))
        fixture.enqueue("GET", "/api/command", .json("""
        {"location":{"directory":"/work"},"data":[{"name":"init","description":"Initialize"}]}
        """))
        fixture.enqueue("POST", "/api/session/ses_a/model", .noContent())

        let agents = try await transport.agents(location: location)
        let models = try await transport.models(location: location)
        let commands = try await transport.commands(location: location)
        let selected = try #require(models.first)
        _ = try await transport.perform(
            .selectModel(providerID: selected.providerID, modelID: selected.id, variant: "xhigh"),
            session: HarnessSessionID("ses_a")
        )

        #expect(agents == [OpenCodeAgentOption(name: "build", colour: 0x4EC9B0)])
        #expect(models.count == 1)
        #expect(models.first?.providerID == "anthropic")
        #expect(models.first?.id == "catalog_model")
        #expect(models.first?.name == "Claude")
        #expect(models.first?.variants == ["xhigh", "fast"])
        #expect(commands == [OpenCodeCommandOption(name: "init", description: "Initialize")])
        #expect(fixture.requests.map(\.url.path) == [
            "/api/agent", "/api/model", "/api/command", "/api/session/ses_a/model",
        ])
        #expect(fixture.requests.prefix(3).allSatisfy {
            formValue("location[directory]", in: $0.url) == "/work"
        })
        let selection = try bodyObject(fixture.requests[3])
        let model = try #require(selection["model"] as? [String: Any])
        #expect(model["providerID"] as? String == "anthropic")
        #expect(model["id"] as? String == "catalog_model")
        #expect(model["variant"] as? String == "xhigh")
    }

    // MARK: Location-scoped reads

    @Test func allLocationReadsEncodeExplicitDirectory() async throws {
        let port = 12505
        let (transport, fixture, session) = makeTransport(port: port)
        defer { session.invalidateAndCancel() }
        let first = OpenCodeLocationContext(owner: .home, directory: "/work/alpha")
        let second = OpenCodeLocationContext(
            owner: .session(HarnessSessionID("ses_other")),
            directory: "/work/café + tea & 界"
        )
        for location in [first, second] {
            fixture.enqueue("GET", "/api/agent", .json(
                "{\"location\":{\"directory\":\(quote(location.directory))},\"data\":[]}"
            ))
            fixture.enqueue("GET", "/api/model", .json(
                "{\"location\":{\"directory\":\(quote(location.directory))},\"data\":[]}"
            ))
            fixture.enqueue("GET", "/api/command", .json(
                "{\"location\":{\"directory\":\(quote(location.directory))},\"data\":[]}"
            ))
            fixture.enqueue("GET", "/api/form", .json(
                "{\"location\":{\"directory\":\(quote(location.directory))},\"data\":[]}"
            ))
            fixture.enqueue("GET", "/api/fs/find", .json(
                "{\"location\":{\"directory\":\(quote(location.directory))},"
                    + "\"data\":[{\"path\":\"src/file.swift\",\"type\":\"file\"}]}"
            ))
        }

        let search = "needle+ value & 界"
        for location in [first, second] {
            _ = try await transport.agents(location: location)
            _ = try await transport.models(location: location)
            _ = try await transport.commands(location: location)
            _ = try await transport.globalForms(location: location)
            let files = try await transport.findFiles(query: search, location: location)
            #expect(files == ["src/file.swift"])
        }

        #expect(fixture.requests.count == 10)
        #expect(fixture.requests.allSatisfy { $0.url.path != "/api/location" })
        for path in ["/api/agent", "/api/model", "/api/command", "/api/form"] {
            let matching = fixture.requests.filter { $0.url.path == path }
            #expect(matching.count == 2)
            #expect(matching.map { formValue("location[directory]", in: $0.url) } == [first.directory, second.directory])
            for request in matching {
                #expect(queryNames(request.url).contains("location[directory]"))
                #expect(!queryNames(request.url).contains("directory"))
                #expect(!queryNames(request.url).contains("location"))
            }
        }

        let finds = fixture.requests.filter { $0.url.path == "/api/fs/find" }
        #expect(finds.count == 2)
        #expect(finds.map { formValue("location[directory]", in: $0.url) } == [first.directory, second.directory])
        #expect(finds.map { formValue("query", in: $0.url) } == [search, search])
        for request in finds {
            #expect(queryNames(request.url).contains("query"))
            #expect(!queryNames(request.url).contains("directory"))
            #expect(!queryNames(request.url).contains("location"))
        }
    }

    @Test func locationResolvesFromOwnSessionInfoWithoutDefault() async throws {
        let port = 12518
        let (transport, fixture, session) = makeTransport(port: port)
        defer { session.invalidateAndCancel() }
        let directory = "/work/child café + tea & 界"
        fixture.enqueue("GET", "/api/session/ses_child", .json(
            "{\"data\":\(sessionInfo(id: "ses_child", parentID: "ses_root", directory: directory))}"
        ))

        let resolved = try await transport.location(HarnessSessionID("ses_child"))
        #expect(resolved == OpenCodeLocationContext(
            owner: .session(HarnessSessionID("ses_child")),
            directory: directory
        ))
        let request = try #require(fixture.requests.first)
        #expect(fixture.requests.count == 1)
        #expect(request.url.path == "/api/session/ses_child")
        #expect(queryNames(request.url).isEmpty)
        #expect(fixture.requests.allSatisfy { $0.url.path != "/api/location" })
    }

    // MARK: Session-scoped request lists

    @Test func sessionRequestReadsUseMemberIDAndUnwrapData() async throws {
        let port = 12506
        let (transport, fixture, session) = makeTransport(port: port)
        defer { session.invalidateAndCancel() }
        fixture.enqueue("GET", "/api/session/ses_member_a/permission", .json("""
        {"data":[{
          "id":"per_1","sessionID":"ses_member_a","action":"bash",
          "resources":["git status"],"save":["git status"]
        }]}
        """))
        fixture.enqueue("GET", "/api/session/ses_member_b/form", .json("""
        {"data":[{
          "id":"frm_1","sessionID":"ses_member_b","title":"Profile",
          "fields":[{"key":"name","type":"string"}]
        }]}
        """))

        let permissions = try await transport.permissions(session: HarnessSessionID("ses_member_a"))
        let forms = try await transport.forms(session: HarnessSessionID("ses_member_b"))

        #expect(permissions == [OpenCodePendingPermission(
            id: "per_1", sessionID: HarnessSessionID("ses_member_a"),
            title: "bash", body: "git status", allowAlways: true
        )])
        #expect(forms.count == 1)
        #expect(forms.first?.id == "frm_1")
        #expect(forms.first?.owner == OpenCodeFormOwner.session(HarnessSessionID("ses_member_b")))

        #expect(fixture.requests.map(\.url.path) == [
            "/api/session/ses_member_a/permission",
            "/api/session/ses_member_b/form",
        ])
        for request in fixture.requests {
            #expect(queryNames(request.url).isEmpty)
            #expect(!queryNames(request.url).contains("location[directory]"))
            #expect(!queryNames(request.url).contains("directory"))
        }
        #expect(fixture.requests.allSatisfy { !$0.url.path.hasPrefix("/api/permission/request") })
        #expect(fixture.requests.allSatisfy { $0.url.path != "/api/form" })
    }

    @Test func globalFormsFiltersOutSessionAndUnknownOwners() async throws {
        let port = 12507
        let (transport, fixture, session) = makeTransport(port: port)
        defer { session.invalidateAndCancel() }
        fixture.enqueue("GET", "/api/form", .json("""
        {"location":{"directory":"/work"},"data":[
          {"id":"frm_global_a","sessionID":"global","title":"A","fields":[{"key":"x","type":"string"}]},
          {"id":"frm_session","sessionID":"ses_a","title":"S","fields":[{"key":"x","type":"string"}]},
          {"id":"frm_unknown","sessionID":"team-7","title":"U","fields":[{"key":"x","type":"string"}]},
          {"id":"frm_global_b","sessionID":"global","title":"B","fields":[{"key":"x","type":"string"}]}
        ]}
        """))

        let forms = try await transport.globalForms(location: location(directory: "/work"))
        #expect(forms.map(\.id) == ["frm_global_a", "frm_global_b"])
        #expect(forms.allSatisfy { $0.owner == .global })
        let request = try #require(fixture.requests.first)
        #expect(fixture.requests.count == 1)
        #expect(request.url.path == "/api/form")
        #expect(formValue("location[directory]", in: request.url) == "/work")
        #expect(!fixture.requests.contains { $0.url.path.hasPrefix("/api/session/") })
    }

    // MARK: History and family

    @Test func messagesUse100DescThenCursorWithoutOrder() async throws {
        let port = 12508
        let (transport, fixture, session) = makeTransport(port: port)
        defer { session.invalidateAndCancel() }
        let nextCursor = "older+ page & 界"
        let previousCursor = "newer+ page & 界"
        fixture.enqueue("GET", "/api/session/ses_a/message", .json(messagePageJSON(
            [systemMessageJSON(id: "msg_3", created: 3000, text: "three"),
             systemMessageJSON(id: "msg_2", created: 2000, text: "two")],
            previous: nil, next: nextCursor
        )))
        fixture.enqueue("GET", "/api/session/ses_a/message", .json(messagePageJSON(
            [systemMessageJSON(id: "msg_1", created: 1000, text: "one")],
            previous: previousCursor, next: nil
        )))

        let first = try await transport.messages(HarnessSessionID("ses_a"), cursor: nil, limit: 100)
        #expect(first.messages.map(\.id) == ["msg_2", "msg_3"])
        #expect(first.next == nextCursor)
        #expect(first.previous == nil)

        let second = try await transport.messages(
            HarnessSessionID("ses_a"), cursor: try #require(first.next), limit: 100
        )
        #expect(second.messages.map(\.id) == ["msg_1"])
        #expect(second.next == nil)
        #expect(second.previous == previousCursor)

        #expect(fixture.requests.count == 2)
        let firstRequest = fixture.requests[0]
        #expect(firstRequest.url.path == "/api/session/ses_a/message")
        #expect(formValue("limit", in: firstRequest.url) == "100")
        #expect(formValue("order", in: firstRequest.url) == "desc")
        #expect(formValue("cursor", in: firstRequest.url) == nil)

        let secondRequest = fixture.requests[1]
        #expect(formValue("limit", in: secondRequest.url) == "100")
        #expect(formValue("order", in: secondRequest.url) == nil)
        #expect(formValue("cursor", in: secondRequest.url) == nextCursor)
    }

    @Test func familyWalkIncludesPagedChildrenAndAncestors() async throws {
        let port = 12509
        let (transport, fixture, session) = makeTransport(port: port)
        defer { session.invalidateAndCancel() }
        fixture.enqueue("GET", "/api/session/ses_child", .json(
            "{\"data\":\(sessionInfo(id: "ses_child", parentID: "ses_root", directory: "/work/child"))}"
        ))
        fixture.enqueue("GET", "/api/session/ses_root", .json(
            "{\"data\":\(sessionInfo(id: "ses_root", directory: "/work"))}"
        ))
        let nextCursor = "child+page /2 & 界"
        fixture.respond { request in
            guard request.url.path == "/api/session" else { return nil }
            switch (formValue("parentID", in: request.url), formValue("cursor", in: request.url)) {
            case ("ses_root", nil):
                return TransportFixture.Reply.json(childrenPageJSON(
                    [sessionInfo(id: "ses_child", parentID: "ses_root", directory: "/work/child")],
                    next: nextCursor
                ))
            case ("ses_root", let cursor) where cursor == nextCursor:
                return TransportFixture.Reply.json(childrenPageJSON([], next: nil))
            case (nil, let cursor) where cursor == nextCursor:
                // The list cursor already carries the parent filter; the pinned
                // client omits parentID on subsequent pages.
                return TransportFixture.Reply.json(childrenPageJSON([], next: nil))
            case ("ses_child", nil):
                // The repeated child exercises the visited set; a walk without one
                // would request ses_child's children again.
                return TransportFixture.Reply.json(childrenPageJSON([
                    sessionInfo(id: "ses_grandchild", parentID: "ses_child", directory: "/work/grandchild"),
                    sessionInfo(id: "ses_child", parentID: "ses_root", directory: "/work/child"),
                ], next: nil))
            case ("ses_grandchild", nil):
                return TransportFixture.Reply.json(childrenPageJSON([], next: nil))
            default:
                return TransportFixture.Reply.json(#"{"error":"unexpected family query"}"#, status: 404)
            }
        }

        let family = try await transport.sessionFamily(HarnessSessionID("ses_child"))
        #expect(family.sorted { $0.id < $1.id }.map { "\($0.id):\($0.parentID ?? "nil")" } == [
            "ses_child:ses_root",
            "ses_grandchild:ses_child",
            "ses_root:nil",
        ])

        let ancestorReads = fixture.requests.filter {
            $0.url.path == "/api/session/ses_child" || $0.url.path == "/api/session/ses_root"
        }
        #expect(ancestorReads.map(\.url.path).sorted() == [
            "/api/session/ses_child",
            "/api/session/ses_root",
        ])

        let listRequests = fixture.requests.filter { $0.url.path == "/api/session" }
        #expect(listRequests.count == 4)
        #expect(listRequests.allSatisfy { formValue("limit", in: $0.url) == "200" })
        #expect(listRequests.filter { formValue("parentID", in: $0.url) == "ses_root" }.count == 1)
        #expect(listRequests.filter { formValue("parentID", in: $0.url) == "ses_child" }.count == 1)
        #expect(listRequests.filter { formValue("parentID", in: $0.url) == "ses_grandchild" }.count == 1)
        #expect(listRequests.compactMap { formValue("cursor", in: $0.url) } == [nextCursor])
        let cursorPages = listRequests.filter { formValue("cursor", in: $0.url) != nil }
        #expect(cursorPages.count == 1)
        #expect(cursorPages.allSatisfy { formValue("parentID", in: $0.url) == nil })
    }

    @Test func familyRepeatedCursorThrowsInsteadOfLooping() async throws {
        let port = 12525
        let (transport, fixture, session) = makeTransport(port: port)
        defer { session.invalidateAndCancel() }
        fixture.enqueue("GET", "/api/session/ses_root", .json(
            "{\"data\":\(sessionInfo(id: "ses_root"))}"
        ))
        let cursor = "repeat+ cursor & 界"
        fixture.enqueue("GET", "/api/session",
            .json(childrenPageJSON(
                [sessionInfo(id: "ses_child", parentID: "ses_root")],
                next: cursor
            )),
            .json(childrenPageJSON([], next: cursor)),
            .json(#"{"error":"repeated cursor was not rejected"}"#, status: 500))

        let failure: (any Error)?
        do {
            _ = try await transport.sessionFamily(HarnessSessionID("ses_root"))
            failure = nil
        } catch {
            failure = error
        }
        let error = try #require(failure)
        #expect(error as? OpenCodeV2TransportError == .repeatedCursor)
        let listRequests = fixture.requests.filter { $0.url.path == "/api/session" }
        #expect(listRequests.count == 2)
        #expect(formValue("cursor", in: listRequests[1].url) == cursor)
    }

    @Test func activeMapDecodesObjectValues() async throws {
        let port = 12510
        let (transport, fixture, session) = makeTransport(port: port)
        defer { session.invalidateAndCancel() }
        fixture.enqueue("GET", "/api/session/active", .json("""
        {"data":{
          "ses_running_a":{"type":"running"},
          "ses_running_b":{"type":"running"}
        }}
        """))

        let active = try await transport.active()
        #expect(active == ["ses_running_a", "ses_running_b"])
        let request = try #require(fixture.requests.first)
        #expect(fixture.requests.count == 1)
        #expect(request.url.path == "/api/session/active")
        #expect(queryNames(request.url).isEmpty)
    }

    @Test func sessionContextCarriesLocationAndRevertBoundary() async throws {
        let (transport, fixture, session) = makeTransport(port: 12530)
        defer { session.invalidateAndCancel() }
        let info = sessionInfo(id: "ses_a", parentID: nil, directory: "/work/a")
        fixture.enqueue("GET", "/api/session/ses_a", .json("{\"data\":\(info.dropLast()),\"revert\":{\"messageID\":\"msg_r\"}}}"))
        fixture.enqueue("GET", "/api/session/ses_a", .json("{\"data\":\(info)}"))

        let staged = try await transport.sessionContext(HarnessSessionID("ses_a"))
        #expect(staged.revertMessageID == "msg_r")
        #expect(staged.location.directory == "/work/a")
        let cleared = try await transport.sessionContext(HarnessSessionID("ses_a"))
        #expect(cleared.revertMessageID == nil)
    }

    @Test func messageReadReturnsWholeMessage() async throws {
        let (transport, fixture, session) = makeTransport(port: 12531)
        defer { session.invalidateAndCancel() }
        fixture.enqueue("GET", "/api/session/ses_a/message/msg_a", .json("""
        {"data":{"id":"msg_a","type":"assistant","time":{"created":1},
          "agent":"build","model":{"id":"model","providerID":"provider"},
          "content":[{"type":"text","text":"whole"}]}}
        """))
        let message = try await transport.message(HarnessSessionID("ses_a"), messageID: "msg_a")
        #expect(message.id == "msg_a")
        #expect(fixture.requests.count == 1)
    }

    @Test func refreshNeverReachesTheProvider() async throws {
        let (transport, fixture, session) = makeTransport(port: 12532)
        defer { session.invalidateAndCancel() }
        let result = try await transport.perform(
            .refresh(sessionID: HarnessSessionID("ses_a"), selectionGeneration: 1), session: HarnessSessionID("ses_a"))
        #expect(result == nil)
        #expect(fixture.requests.isEmpty)
    }

    @Test func toolDetailReadsContainingMessageOnly() async throws {
        let port = 12511
        let (transport, fixture, session) = makeTransport(port: port)
        defer { session.invalidateAndCancel() }
        fixture.enqueue("GET", "/api/session/ses_a/message/msg_a", .json("""
        {"data":{
          "id":"msg_a","type":"assistant","time":{"created":1},
          "agent":"build","model":{"id":"model","providerID":"provider"},
          "content":[{
            "type":"tool","id":"tool_1","name":"read","time":{"created":2},
            "state":{"status":"completed","input":{"path":"a"},
                     "content":[{"type":"text","text":"one"}]}
          }]
        }}
        """))

        let detail = try await transport.toolDetail(
            HarnessSessionID("ses_a"), messageID: "msg_a", toolID: "tool_1"
        )
        #expect(detail.input == #"{"path":"a"}"#)
        #expect(detail.content == [.text("one")])
        #expect(detail.error == nil)
        let request = try #require(fixture.requests.first)
        #expect(fixture.requests.count == 1)
        #expect(request.method == "GET")
        #expect(request.url.path == "/api/session/ses_a/message/msg_a")
        #expect(queryNames(request.url).isEmpty)
        #expect(!request.url.path.contains("/tool"))
    }

    // MARK: Events

    @Test func eventStreamYieldsDecodedEvents() async throws {
        let port = 12515
        let (transport, fixture, session) = makeTransport(port: port)
        defer { session.invalidateAndCancel() }
        fixture.enqueue("GET", "/api/event", .sse([
            sseFrame(#"{"id":"evt_start","created":1000,"type":"session.execution.started","data":{"sessionID":"ses_a"}}"#),
            Data("data: {not json\n\n".utf8),
            sseFrame(#"{"id":"evt_delta","created":2000,"type":"session.text.delta","data":{"sessionID":"ses_a","assistantMessageID":"msg_a","ordinal":0,"delta":"Hi"}}"#),
        ], finish: true))

        var events: [OpenCodeV2Event] = []
        for try await inbound in transport.events() {
            if case .event(let event) = inbound {
                events.append(event)
            }
        }
        #expect(events.map(\.id) == ["evt_start", "evt_delta"])
        #expect(events.first?.data == .execution(OpenCodeV2ExecutionEvent(
            sessionID: "ses_a", outcome: .started, error: nil, reason: nil
        )))
        #expect(events.last?.sessionID == "ses_a")
        let request = try #require(fixture.requests.first)
        #expect(fixture.requests.count == 1)
        #expect(request.method == "GET")
        #expect(request.url.path == "/api/event")
    }

    @Test func oversizedEventYieldsOverflow() async throws {
        let port = 12516
        let (transport, fixture, session) = makeTransport(port: port)
        defer { session.invalidateAndCancel() }
        fixture.enqueue("GET", "/api/event", .sse([
            oversizedSSEFrame(),
            sseFrame(#"{"id":"evt_after","created":2000,"type":"session.execution.succeeded","data":{"sessionID":"ses_a"}}"#),
        ], finish: true))

        let stream = transport.events()
        var iterator = stream.makeAsyncIterator()
        guard let baseline = try await iterator.next(), case .activity = baseline else {
            Issue.record("expected the accepted-handshake activity receipt")
            return
        }
        guard let first = try await iterator.next(), case .overflow = first else {
            Issue.record("expected overflow for the oversized frame")
            return
        }
        guard let second = try await iterator.next(), case .event(let event) = second else {
            Issue.record("expected the valid event after the discarded frame")
            return
        }
        #expect(event.id == "evt_after")
        #expect(event.sessionID == "ses_a")
        guard let third = try await iterator.next() else {
            return
        }
        Issue.record("stream ended before EOF: \(third)")
    }

    @Test func cancellingWhilePausedAfterOverflowStopsReader() async throws {
        let port = 12529
        let (transport, fixture, session) = makeTransport(port: port)
        fixture.enqueue("GET", "/api/event", .sse([
            oversizedSSEFrame(),
            sseFrame(#"{"id":"evt_after","created":2000,"type":"session.execution.succeeded","data":{"sessionID":"ses_a"}}"#),
        ], finish: false))

        let overflowArrived = EventLatch()
        let consumerFinished = EventLatch()
        let pause = PauseGate()
        let consumer = Task {
            defer { consumerFinished.signal() }
            do {
                let stream = transport.events()
                var iterator = stream.makeAsyncIterator()
                guard let baseline = try await iterator.next(), case .activity = baseline else {
                    return
                }
                guard let first = try await iterator.next(), case .overflow = first else {
                    return
                }
                overflowArrived.signal()
                await withTaskCancellationHandler {
                    await withCheckedContinuation { pause.install($0) }
                } onCancel: {
                    pause.resume()
                }
            } catch {
                Issue.record("event consumer failed unexpectedly: \(error)")
            }
        }

        var bodyFailure: (any Error)?
        do {
            // One readiness watchdog covers the ordered request -> overflow ->
            // pause sequence. The events, not the clock, decide readiness.
            try await waitForCausalSequence(
                [
                    (event: fixture.requestArrivals, name: "event request arrival"),
                    (event: overflowArrived.events, name: "overflow delivery"),
                    (event: pause.installedEvents, name: "paused consumer"),
                ],
                named: "readiness (request, overflow, pause)",
                watchdog: .seconds(20)
            )
            #expect(fixture.stopCount == 0)
            consumer.cancel()
            try await waitForCausalEvent(
                fixture.stopArrivals,
                named: "request stop",
                watchdog: .seconds(10)
            )
            #expect(fixture.stopCount > 0)
        } catch {
            bodyFailure = error
        }

        // Every exit releases the test-owned pause independently of whether the
        // consumer observed cancellation, invalidates the URLSession, and then
        // observes consumer completion through a bounded causal latch.
        consumer.cancel()
        pause.resume()
        session.invalidateAndCancel()

        var completionFailure: CausalWaitError?
        do {
            try await waitForCausalEvent(
                consumerFinished.events,
                named: "consumer completion after cancellation",
                watchdog: .seconds(10)
            )
            // The latch can only fire at the end of the consumer body, so this
            // join cannot wait on cancellation-unresponsive consumer work.
            await consumer.value
        } catch let error as CausalWaitError {
            completionFailure = error
        } catch {
            completionFailure = .timedOut("consumer completion after cancellation: \(error)")
        }

        if let bodyFailure {
            if let completionFailure {
                Issue.record("consumer settlement failed after \(bodyFailure): \(completionFailure)")
            }
            throw bodyFailure
        }
        if let completionFailure {
            throw completionFailure
        }
    }

    @Test func cancellingEventConsumerStopsTheRequest() async throws {
        let port = 12519
        let (transport, fixture, session) = makeTransport(port: port)
        defer { session.invalidateAndCancel() }
        fixture.enqueue("GET", "/api/event", .sse([
            sseFrame(#"{"id":"evt_start","created":1000,"type":"session.execution.started","data":{"sessionID":"ses_a"}}"#),
        ], finish: false))

        let eventReceived = EventLatch()
        let consumerFinished = EventLatch()
        let consumer = Task {
            defer { consumerFinished.signal() }
            do {
                for try await inbound in transport.events() {
                    if case .event = inbound {
                        eventReceived.signal()
                        #expect(fixture.stopCount == 0, "The request stopped before the consumer broke out of the stream")
                        break
                    }
                }
            } catch {}
        }
        do {
            // The request arrival and event delivery are the readiness oracle; the
            // watchdog only bounds a path that never produces them. Under a loaded
            // suite the reader task can be scheduled after a fixed poll budget.
            try await waitForCausalSequence(
                [
                    (event: fixture.requestArrivals, name: "event request arrival"),
                    (event: eventReceived.events, name: "event delivery"),
                ],
                named: "readiness (request, event)",
                watchdog: .seconds(20)
            )
            #expect(fixture.requests.count == 1)
            // Leaving the sequence on the expected event must tear the open
            // request down without cancelling the consumer task.
            try await waitForCausalEvent(
                fixture.stopArrivals,
                named: "request stop after consumer break",
                watchdog: .seconds(10)
            )
            #expect(fixture.stopCount > 0)
            try await waitForCausalEvent(
                consumerFinished.events,
                named: "consumer completion after break",
                watchdog: .seconds(10)
            )
            await consumer.value
        } catch {
            consumer.cancel()
            session.invalidateAndCancel()
            let settlement = await settleCancelledConsumer(
                consumer,
                finished: consumerFinished,
                named: "consumer completion after cancellation"
            )
            if let settlement {
                Issue.record("consumer settlement failed after \(error): \(settlement)")
            }
            throw error
        }
    }

    @Test func alreadyCancelledEventConsumerDoesNotInstallAWait() async throws {
        let port = 12526
        let (transport, fixture, session) = makeTransport(port: port)
        defer { session.invalidateAndCancel() }
        fixture.enqueue("GET", "/api/event", .sse([], finish: false))

        let started = BoolFlag(), returned = BoolFlag()
        let consumer = Task {
            started.set()
            let stream = transport.events()
            var iterator = stream.makeAsyncIterator()
            // Cancellation arrives before the first next() reaches the sink.
            _ = try? await Task.sleep(for: .milliseconds(20))
            _ = try? await iterator.next()
            returned.set()
        }
        try await waitUntil { started.isSet }
        consumer.cancel()
        try await waitUntil { returned.isSet }
        if returned.isSet {
            await consumer.value
        }
    }

    @Test func cancellingQuietEventConsumerStopsReader() async throws {
        let port = 12527
        let (transport, fixture, session) = makeTransport(port: port)
        defer { session.invalidateAndCancel() }
        fixture.enqueue("GET", "/api/event", .sse([], finish: false))

        let handshakeReceived = EventLatch()
        let exited = BoolFlag()
        let consumerFinished = EventLatch()
        let consumer = Task {
            defer {
                exited.set()
                consumerFinished.signal()
            }
            var sawHandshake = false
            do {
                for try await inbound in transport.events() {
                    guard case .activity = inbound, !sawHandshake else { continue }
                    sawHandshake = true
                    handshakeReceived.signal()
                }
            } catch {
                if !Task.isCancelled {
                    Issue.record("quiet event consumer failed unexpectedly: \(error)")
                }
            }
        }
        do {
            // The accepted handshake activity, not request arrival alone, proves
            // the reader reached its open-stream wait before cancellation.
            try await waitForCausalEvent(
                handshakeReceived.events,
                named: "quiet event handshake activity",
                watchdog: .seconds(20)
            )
            #expect(fixture.requests.count == 1)
            // Neither the request nor the consumer may stop before cancellation;
            // otherwise the later stop receipt is not causally the cancellation.
            #expect(fixture.stopCount == 0)
            #expect(!exited.isSet, "The quiet consumer exited before cancellation")
            consumer.cancel()
            try await waitForCausalEvent(
                fixture.stopArrivals,
                named: "request stop after consumer cancellation",
                watchdog: .seconds(10)
            )
            #expect(fixture.stopCount > 0)
        } catch {
            consumer.cancel()
            session.invalidateAndCancel()
            let settlement = await settleCancelledConsumer(
                consumer,
                finished: consumerFinished,
                named: "consumer completion after cancellation"
            )
            if let settlement {
                Issue.record("consumer settlement failed after \(error): \(settlement)")
            }
            throw error
        }
        if let settlement = await settleCancelledConsumer(
            consumer,
            finished: consumerFinished,
            named: "consumer completion after cancellation"
        ) {
            throw settlement
        }
    }

    @Test func officialRegistrationProvidesOneNonEventReceipt() async throws {
        let (transport, fixture, session) = makeTransport(port: 12553)
        defer { session.invalidateAndCancel() }
        let connected = #"{"id":"evt_connected","type":"server.connected","data":{}}"#
        fixture.enqueue("GET", "/api/event", .sse([
            sseFrame(#"{"id":"invalid","type":"server.connected","data":{}}"#),
            sseFrame(#"{"id":"evt_nonempty","type":"server.connected","data":{"unexpected":1}}"#),
            sseFrame(connected), sseFrame(connected),
            sseFrame(#"{"id":"evt_start","created":1,"type":"session.execution.started","data":{"sessionID":"ses_a"}}"#),
        ], finish: true))
        var handshakeReceipts = 0
        var registrations = 0
        var eventIDs: [String] = []
        for try await inbound in transport.events() {
            switch inbound {
            case .event(let event): eventIDs.append(event.id)
            case .activity: handshakeReceipts += 1
            case .registered:
                #expect(eventIDs.isEmpty, "registration must precede typed execution evidence")
                registrations += 1
            case .overflow: Issue.record("control validation must not overflow this fixture")
            }
        }
        #expect(handshakeReceipts == 1)
        #expect(registrations == 1)
        #expect(eventIDs == ["evt_start"])
        #expect(OpenCodeV2Decoding.event(Data(connected.utf8)) == nil)
    }

    @Test func lateAcknowledgementCannotRegisterAfterAnEventStreamGap() async throws {
        let (transport, fixture, session) = makeTransport(port: 12554)
        defer { session.invalidateAndCancel() }
        let connected = sseFrame(#"{"id":"evt_connected","type":"server.connected","data":{}}"#)
        fixture.enqueue("GET", "/api/event", .sse([oversizedSSEFrame(), connected], finish: true))
        fixture.enqueue("GET", "/api/event", .sse([connected], finish: true))

        var gappedRegistrations = 0
        var overflows = 0
        for try await inbound in transport.events() {
            if case .registered = inbound { gappedRegistrations += 1 }
            if case .overflow = inbound { overflows += 1 }
        }
        #expect(gappedRegistrations == 0)
        #expect(overflows == 1)

        var freshRegistrations = 0
        for try await inbound in transport.events() {
            if case .registered = inbound { freshRegistrations += 1 }
        }
        #expect(freshRegistrations == 1)
    }

    @Test func exactRootLogFloorCapturesOnlyTheValidatedSyncedMarker() async throws {
        let (transport, fixture, session) = makeTransport(port: 12560)
        defer { session.invalidateAndCancel() }
        fixture.enqueue("GET", "/api/experimental/session/ses_a/log", .sse([
            sseFrame(#"{"id":"evt_replay","created":1,"type":"session.execution.started","data":{"sessionID":"ses_a"},"durable":{"aggregateID":"ses_a","seq":1,"version":1}}"#),
            sseFrame(#"{"type":"log.synced","aggregateID":"ses_a","seq":7}"#),
        ], finish: true))

        // The pinned production contract uses a bounded one-shot read; the test
        // budget must match TestDeadline.progress so a healthy run under full-suite
        // scheduling pressure cannot mistake latency for an invalid response.
        let floor = try await transport.durableFloor(HarnessSessionID("ses_a"), until: .now + TestDeadline.progress)
        #expect(floor.sequence == 7)
        let request = try #require(fixture.requests.first)
        #expect(request.method == "GET")
        #expect(request.url.path == "/api/experimental/session/ses_a/log")
        #expect(formValue("follow", in: request.url) == "false")
    }

    @Test func emptyLogMarkerOmitsTheSequenceAndIsNotAFabricatedZero() async throws {
        let (transport, fixture, session) = makeTransport(port: 12561)
        defer { session.invalidateAndCancel() }
        fixture.enqueue("GET", "/api/experimental/session/ses_a/log", .sse([
            sseFrame(#"{"type":"log.synced","aggregateID":"ses_a"}"#),
        ], finish: true))
        // Same bounded-read budget as the positive marker case: a healthy run must
        // not fail on full-suite scheduling latency.
        let floor = try await transport.durableFloor(HarnessSessionID("ses_a"), until: .now + TestDeadline.progress)
        #expect(floor.sequence == nil)
    }

    @Test(arguments: [
        #"[{"type":"log.synced","aggregateID":"ses_other","seq":7}]"#,
        #"[{"type":"log.synced","aggregateID":"ses_a","seq":"7"}]"#,
        #"[{"type":"log.synced","aggregateID":"ses_a","seq":-1}]"#,
        #"[{"type":"log.synced","aggregateID":"ses_a","seq":7,"extra":true}]"#,
        #"[{"type":"log.synced","aggregateID":"ses_a","seq":7},{"type":"log.synced","aggregateID":"ses_a","seq":8}]"#,
        #"[{"type":"session.execution.started","data":{}}]"#,
    ]) func unprovenOrForeignLogMarkerCannotEstablishAFloor(payload: String) async throws {
        let port = 12562
        let (transport, fixture, session) = makeTransport(port: port)
        defer { session.invalidateAndCancel() }
        let object = try JSONSerialization.jsonObject(with: Data(payload.utf8))
        let frames = try (object as? [Any] ?? []).map { value -> Data in
            let data = try JSONSerialization.data(withJSONObject: value)
            return sseFrame(String(decoding: data, as: UTF8.self))
        }
        fixture.enqueue("GET", "/api/experimental/session/ses_a/log", .sse(frames, finish: true))
        await #expect(throws: (any Error).self) {
            _ = try await transport.durableFloor(HarnessSessionID("ses_a"), until: .now + .seconds(2))
        }
    }

    @Test func logFloorRequiresAnAuthenticatedStreamResponse() async throws {
        let (transport, fixture, session) = makeTransport(port: 12563)
        defer { session.invalidateAndCancel() }
        fixture.enqueue("GET", "/api/experimental/session/ses_a/log", .json(#"{"error":"missing"}"#, status: 404))
        await #expect(throws: OpenCodeV2TransportError.invalidResponse) {
            _ = try await transport.durableFloor(HarnessSessionID("ses_a"), until: .now + .seconds(2))
        }
    }

    @Test func sustainedBurstWithStalledConsumerDoesNotSilentlyDropEvents() async throws {
        let port = 12528
        let (transport, fixture, session) = makeTransport(port: port)
        defer { session.invalidateAndCancel() }
        let total = 1_000
        fixture.enqueue("GET", "/api/event", .sse((0..<total).map { index in
            sseFrame(#"{"id":"evt_burst_\#(index)","created":1000,"type":"session.execution.started","data":{"sessionID":"ses_a"}}"#)
        }, finish: true))

        // P2-3: this pins the no-silent-loss invariant for a stalled consumer.
        // Whether the final policy is backpressure or observable
        // overflow/disconnect is pending the thinker recommendation; do not add
        // an arbitrary queue cap here.
        var received = 0
        var overflow = false
        var disconnected = false
        do {
            for try await inbound in transport.events() {
                switch inbound {
                case .event:
                    received += 1
                case .activity, .registered:
                    break
                case .overflow:
                    overflow = true
                }
                if received == 1 {
                    try await Task.sleep(for: .milliseconds(200))
                }
            }
        } catch {
            disconnected = true
        }
        #expect(overflow || disconnected || received == total)
    }

    // MARK: Failures

    @Test func non2xxThrowsTypedError() async throws {
        let port = 12517
        let password = "synthetic-secret"
        let (transport, fixture, session) = makeTransport(port: port, password: password)
        defer { session.invalidateAndCancel() }
        fixture.enqueue("GET", "/api/info", .json(#"{"error":"unauthorized"}"#, status: 401))

        let failure: (any Error)?
        do {
            _ = try await transport.info()
            failure = nil
        } catch {
            failure = error
        }
        let error = try #require(failure)
        #expect(error is OpenCodeV2TransportError)
        #expect(!String(describing: error).contains(password))
        #expect(fixture.requests.count == 1)
    }
}

// MARK: - Fixture

/// URLSession has no bytes API on FoundationNetworking. The production transport
/// is likewise macOS-facing; Linux builds compile no transport tests.
///
/// Lock ownership: every mutable property is guarded by `lock`. URLProtocol calls
/// arrive on arbitrary URLSession threads; tests read recorded state through the
/// locked getters. The handler runs outside the lock and must not mutate this object.
private final class TransportFixture: @unchecked Sendable {
    struct Reply: Sendable {
        var status: Int
        var headers: [String: String]
        var body: Data
        var stream: [Data]?
        var finish: Bool
        var failure: URLError?

        static func json(_ text: String, status: Int = 200) -> Reply {
            Reply(
                status: status,
                headers: ["Content-Type": "application/json"],
                body: Data(text.utf8),
                stream: nil,
                finish: true
            )
        }

        static func noContent() -> Reply {
            Reply(status: 204, headers: [:], body: Data(), stream: nil, finish: true)
        }

        static func sse(_ chunks: [Data], finish: Bool) -> Reply {
            Reply(
                status: 200,
                headers: ["Content-Type": "text/event-stream"],
                body: Data(),
                stream: chunks,
                finish: finish
            )
        }

        /// A transport failure after the fake endpoint accepted the request.
        static func failure(_ error: URLError) -> Reply {
            Reply(status: 200, headers: [:], body: Data(), stream: nil, finish: false,
                  failure: error)
        }
    }

    private let lock = NSLock()
    private let expectedAuthorization: String
    private let requestArrived = EventLatch()
    private let stopped = EventLatch()
    private var queues: [String: [Reply]] = [:]
    private var recorded: [RecordedRequest] = []
    private var handler: (@Sendable (RecordedRequest) -> Reply?)?
    private var stops = 0

    init(password: String) {
        expectedAuthorization = "Basic " + Data(("opencode:" + password).utf8).base64EncodedString()
    }

    var requests: [RecordedRequest] { lock.withLock { recorded } }
    var stopCount: Int { lock.withLock { stops } }
    var requestArrivals: AsyncStream<Void> { requestArrived.events }
    var stopArrivals: AsyncStream<Void> { stopped.events }

    func enqueue(_ method: String, _ path: String, _ replies: Reply...) {
        lock.withLock {
            queues["\(method) \(path)", default: []].append(contentsOf: replies)
        }
    }

    func respond(using handler: @escaping @Sendable (RecordedRequest) -> Reply?) {
        lock.withLock { self.handler = handler }
    }

    func receive(_ request: RecordedRequest) -> Reply {
        let (handler, unauthorized) = lock.withLock {
            recorded.append(request)
            return (self.handler, request.header("Authorization") != expectedAuthorization)
        }
        requestArrived.signal()
        if unauthorized {
            return .json(#"{"error":"unauthorized"}"#, status: 401)
        }
        if let handler, let reply = handler(request) {
            return reply
        }
        return lock.withLock {
            let key = "\(request.method) \(request.url.path)"
            guard var queue = queues[key], !queue.isEmpty else {
                return .json(#"{"error":"unscripted"}"#, status: 404)
            }
            let reply = queue.removeFirst()
            queues[key] = queue
            return reply
        }
    }

    func stop() {
        lock.withLock { stops += 1 }
        stopped.signal()
    }
}

private actor AdmissionRecorder {
    private let decision: OpenCodeAgentMessageAdmission
    private var calls = 0

    init(_ decision: OpenCodeAgentMessageAdmission) {
        self.decision = decision
    }

    func next() -> OpenCodeAgentMessageAdmission {
        calls += 1
        return decision
    }

    func count() -> Int { calls }
}

private struct RecordedRequest: Sendable {
    let method: String
    let url: URL
    let headers: [String: String]
    let body: Data?
    let timeoutInterval: TimeInterval

    func header(_ name: String) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

/// Per-port registry. Tests use unique ports, so parallel suites cannot pop each
/// other's queued replies. `lock` guards the dictionary for URLProtocol threads.
private final class TransportFixtures: @unchecked Sendable {
    static let shared = TransportFixtures()
    private let lock = NSLock()
    private var values: [Int: TransportFixture] = [:]

    func install(_ fixture: TransportFixture, port: Int) {
        lock.withLock { values[port] = fixture }
    }

    func fixture(for port: Int) -> TransportFixture? {
        lock.withLock { values[port] }
    }
}

/// URLProtocol is not Sendable. Instances are created per task by URLSession; they
/// only read the locked registry and call its locked methods, so no instance state
/// crosses threads.
private final class TransportURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let port = url.port,
              let fixture = TransportFixtures.shared.fixture(for: port) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let recorded = RecordedRequest(
            method: request.httpMethod ?? "GET",
            url: url,
            headers: request.allHTTPHeaderFields ?? [:],
            body: Self.bodyData(request),
            timeoutInterval: request.timeoutInterval
        )
        let reply = fixture.receive(recorded)
        if let failure = reply.failure {
            client?.urlProtocol(self, didFailWithError: failure)
            return
        }
        let response = HTTPURLResponse(
            url: url,
            statusCode: reply.status,
            httpVersion: "HTTP/1.1",
            headerFields: reply.headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !reply.body.isEmpty {
            client?.urlProtocol(self, didLoad: reply.body)
        }
        if let chunks = reply.stream {
            for chunk in chunks {
                client?.urlProtocol(self, didLoad: chunk)
            }
            if reply.finish {
                client?.urlProtocolDidFinishLoading(self)
            }
        } else {
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {
        guard let port = request.url?.port else { return }
        TransportFixtures.shared.fixture(for: port)?.stop()
    }

    private static func bodyData(_ request: URLRequest) -> Data? {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(contentsOf: buffer[0..<count])
        }
        return data
    }
}

/// Lock-guarded one-way flag used by the cancellation tests.
private final class BoolFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

/// One-way buffered event latch. A signal that arrives before the waiter is
/// retained, so a fast production path cannot race the test's wait.
private struct EventLatch: Sendable {
    let events: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation

    init() {
        let pair = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        events = pair.stream
        continuation = pair.continuation
    }

    func signal() {
        continuation.yield()
    }

    func finish() {
        continuation.finish()
    }
}

/// Holds a paused consumer until cancellation resumes it.
private final class PauseGate: @unchecked Sendable {
    private let lock = NSLock()
    private let didInstall = EventLatch()
    private var waiter: CheckedContinuation<Void, Never>?
    private var resumed = false

    var installedEvents: AsyncStream<Void> { didInstall.events }

    func install(_ continuation: CheckedContinuation<Void, Never>) {
        lock.lock()
        let resumeImmediately = resumed
        if !resumeImmediately {
            waiter = continuation
        }
        lock.unlock()
        if resumeImmediately {
            continuation.resume()
        }
        didInstall.signal()
    }

    func resume() {
        lock.lock()
        resumed = true
        let waiter = self.waiter
        self.waiter = nil
        lock.unlock()
        waiter?.resume()
    }
}

private func oversizedSSEFrame() -> Data {
    Data("data: ".utf8) + Data(repeating: 0x78, count: 1_048_577) + Data("\n\n".utf8)
}

// MARK: - Helpers

private func makeTransport(
    port: Int,
    password: String = "synthetic-password"
) -> (OpenCodeV2HTTPTransport, TransportFixture, URLSession) {
    let fixture = TransportFixture(password: password)
    TransportFixtures.shared.install(fixture, port: port)
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [TransportURLProtocol.self]
    let session = URLSession(configuration: configuration)
    let endpoint = OpenCodeServiceEndpoint(
        url: URL(string: "http://127.0.0.1:\(port)")!,
        password: password
    )
    return (OpenCodeV2HTTPTransport(endpoint: endpoint, session: session), fixture, session)
}

private func location(directory: String) -> OpenCodeLocationContext {
    OpenCodeLocationContext(owner: .home, directory: directory)
}

/// Session.Info fields needed by `Session.Info` decoding, with only the values
/// this transport consumes varying.
private func sessionInfo(
    id: String,
    parentID: String? = nil,
    directory: String = "/work",
    stagedRevert: Bool = false
) -> String {
    var fields = [
        "\"id\":\(quote(id))",
        #""projectID":"prj_synthetic""#,
        #""cost":0"#,
        #""tokens":{"input":0,"output":0,"reasoning":0,"cache":{"read":0,"write":0}}"#,
        #""time":{"created":1000,"updated":1000}"#,
        "\"location\":{\"directory\":\(quote(directory))}",
    ]
    if let parentID {
        fields.append("\"parentID\":\(quote(parentID))")
    }
    if stagedRevert {
        fields.append(#""revert":{"messageID":"msg_staged"}"#)
    }
    return "{\(fields.joined(separator: ","))}"
}

private func childrenPageJSON(_ sessions: [String], next: String?) -> String {
    "{\"data\":[\(sessions.joined(separator: ","))],"
        + "\"cursor\":{\"previous\":null,\"next\":\(jsonLiteral(next))}}"
}

private func messagePageJSON(_ messages: [String], previous: String?, next: String?) -> String {
    "{\"data\":[\(messages.joined(separator: ","))],"
        + "\"cursor\":{\"previous\":\(jsonLiteral(previous)),\"next\":\(jsonLiteral(next))}}"
}

private func systemMessageJSON(id: String, created: Int, text: String) -> String {
    "{\"id\":\(quote(id)),\"type\":\"system\",\"time\":{\"created\":\(created)},\"text\":\(quote(text))}"
}

private func sseFrame(_ json: String) -> Data {
    Data("data: \(json)\n\n".utf8)
}

private func jsonLiteral(_ value: String?) -> String {
    value.map(quote) ?? "null"
}

/// Synthetic fixture strings never contain quotes or backslashes.
private func quote(_ value: String) -> String {
    "\"\(value)\""
}

private func bodyObject(_ request: RecordedRequest) throws -> [String: Any] {
    let data = try #require(request.body)
    let object = try JSONSerialization.jsonObject(with: data)
    return try #require(object as? [String: Any])
}

/// Form-encoded decoding. `+` is a space, so a literal plus must be `%2B`;
/// `&` splits fields only before percent-decoding.
private func formValue(_ name: String, in url: URL?) -> String? {
    guard let query = url?.query else { return nil }
    for pair in query.split(separator: "&", omittingEmptySubsequences: false) {
        let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        guard let rawName = parts.first, formDecode(String(rawName)) == name else { continue }
        return formDecode(parts.count == 2 ? String(parts[1]) : "")
    }
    return nil
}

private func queryNames(_ url: URL?) -> Set<String> {
    guard let query = url?.query else { return [] }
    return Set(query.split(separator: "&", omittingEmptySubsequences: false).compactMap { pair in
        guard let raw = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).first else {
            return nil
        }
        return formDecode(String(raw))
    })
}

private func formDecode(_ raw: String) -> String {
    let spaced = raw.replacingOccurrences(of: "+", with: " ")
    return spaced.removingPercentEncoding ?? spaced
}

private func waitUntil(
    _ condition: @escaping @Sendable () -> Bool,
    sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    let deadline = ContinuousClock.now + .seconds(2)
    while !condition(), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(condition(), sourceLocation: sourceLocation)
}

private enum CausalWaitError: Error, Sendable {
    case endedBeforeArrival(String)
    case timedOut(String)
}

/// Waits for an event produced by the production path or its fixture. The
/// watchdog bounds a broken path; it is not a throughput budget for work that
/// precedes the event.
private func waitForCausalEvent(
    _ events: AsyncStream<Void>,
    named name: String,
    watchdog: Duration
) async throws {
    try await withThrowingTaskGroup(of: Void.self) { group in
        group.addTask {
            var iterator = events.makeAsyncIterator()
            guard await iterator.next() != nil else {
                throw CausalWaitError.endedBeforeArrival(name)
            }
        }
        group.addTask {
            try await Task.sleep(for: watchdog)
            throw CausalWaitError.timedOut(name)
        }
        defer { group.cancelAll() }
        try await group.next()
    }
}

/// Waits for ordered causal events under one shared watchdog. Each event is
/// still the oracle; the watchdog only bounds a path that never produces it.
private func waitForCausalSequence(
    _ steps: [(event: AsyncStream<Void>, name: String)],
    named name: String,
    watchdog: Duration
) async throws {
    try await withThrowingTaskGroup(of: Void.self) { group in
        group.addTask {
            for step in steps {
                var iterator = step.event.makeAsyncIterator()
                guard await iterator.next() != nil else {
                    throw CausalWaitError.endedBeforeArrival(step.name)
                }
            }
        }
        group.addTask {
            try await Task.sleep(for: watchdog)
            throw CausalWaitError.timedOut(name)
        }
        defer { group.cancelAll() }
        try await group.next()
    }
}

/// Cancels a test consumer, then bounds the join on the consumer's own
/// end-of-body latch. A watchdog failure never waits on cancellation-unresponsive
/// work: the caller still owns cancellation, session invalidation and any gate
/// release, so cleanup happens before this settlement attempt.
private func settleCancelledConsumer(
    _ consumer: Task<Void, Never>,
    finished: EventLatch,
    named name: String,
    watchdog: Duration = .seconds(10)
) async -> CausalWaitError? {
    consumer.cancel()
    do {
        try await waitForCausalEvent(finished.events, named: name, watchdog: watchdog)
    } catch let failure as CausalWaitError {
        return failure
    } catch {
        return .timedOut("\(name): \(error)")
    }
    // The latch fires at the end of the consumer body, so this join cannot wait
    // on work that ignores cancellation.
    await consumer.value
    return nil
}

/// Test-only ordering seam for the post-watchdog outcome consult. The readiness
/// helper announces that the watchdog selected the timeout path and then waits
/// for a permit before reading the recorded outcome. The covering witness uses
/// the arrival and permit to place its real `record` before that read without a
/// sleep or a scheduler assumption.
private struct OutcomeConsultBarrier: Sendable {
    let arrivals = EventLatch()
    private let permits = EventLatch()

    func arriveAndWait() async {
        arrivals.signal()
        // A cancelled waiter must still leave the barrier; the permit is also
        // signalled by every witness cleanup path.
        await withTaskCancellationHandler {
            var iterator = permits.events.makeAsyncIterator()
            _ = await iterator.next()
        } onCancel: {
            permits.signal()
        }
    }

    func release() { permits.signal() }
}

/// One public-stream consumer receipt. The expected event is the only readiness
/// success; an unexpected structured inbound, EOF and a non-cancellation error are
/// terminal outcomes, so none of them can masquerade as an open-stream absence.
private final class PublicStreamReceipt: @unchecked Sendable {
    enum Outcome: Equatable, Sendable {
        case expected
        case unexpected
        case ended
        case failed
    }

    private let lock = NSLock()
    private let latch = EventLatch()
    private let notificationDeferred: Bool
    private let outcomeConsultBarrier: OutcomeConsultBarrier?
    private let outcomeChecks = EventLatch()
    private var didSignalOutcomeCheck = false
    private var notificationPending = false
    private var stored: Outcome?
    private var storedError: (any Error)?

    /// The default stores the outcome and immediately signals the latch, matching
    /// the consumer in the readiness test. `notificationDeferred` is a test-only
    /// ordering seam: the outcome is still stored first and the latch is still
    /// signalled, but delivery waits for `deliverNotification()`. That makes the
    /// real outcome-recorded-before-notification interleaving deterministic
    /// instead of depending on scheduler timing. `outcomeConsultBarrier` is a
    /// second test-only seam used by the covering witness to hold the
    /// post-watchdog consult until its record has completed; receipts without a
    /// barrier keep the unchanged default path.
    init(
        notificationDeferred: Bool = false,
        outcomeConsultBarrier: OutcomeConsultBarrier? = nil
    ) {
        self.notificationDeferred = notificationDeferred
        self.outcomeConsultBarrier = outcomeConsultBarrier
    }

    var arrivals: AsyncStream<Void> { latch.events }

    /// Test-only signal for the first outcome read. It lets a test order a record
    /// after the readiness check's pre-wait read without a sleep or poll.
    var outcomeCheckArrivals: AsyncStream<Void> { outcomeChecks.events }

    var outcome: Outcome? {
        let (value, signal) = lock.withLock { () -> (Outcome?, Bool) in
            let signal = !didSignalOutcomeCheck
            didSignalOutcomeCheck = true
            return (stored, signal)
        }
        if signal { outcomeChecks.signal() }
        return value
    }

    var error: (any Error)? { lock.withLock { storedError } }

    func record(_ outcome: Outcome, error: (any Error)? = nil) {
        let first = lock.withLock { () -> Bool in
            guard stored == nil else { return false }
            stored = outcome
            storedError = error
            if notificationDeferred { notificationPending = true }
            return true
        }
        if first && !notificationDeferred { latch.signal() }
    }

    /// Delivers the notification held by `notificationDeferred`. The normal path
    /// signals directly from `record`; both paths remain record-then-notify.
    func deliverNotification() {
        let pending = lock.withLock { () -> Bool in
            guard notificationPending else { return false }
            notificationPending = false
            return true
        }
        if pending { latch.signal() }
    }

    /// Called by the readiness helper immediately before the post-watchdog
    /// outcome consult. The default receipt has no barrier and returns without
    /// additional work; only the covering witness installs one.
    func awaitPostWatchdogOutcomeConsult() async {
        guard let outcomeConsultBarrier else { return }
        await outcomeConsultBarrier.arriveAndWait()
    }

    /// Releases the post-watchdog consult permit. Safe to call repeatedly and
    /// from every failure path so a held waiter always settles.
    func releasePostWatchdogOutcomeConsult() {
        outcomeConsultBarrier?.release()
    }

    func finish() { latch.finish() }
}

private enum PublicStreamReadinessFailure: Error, Equatable, CustomStringConvertible {
    case timedOut(String)
    case endedBeforeArrival(String)
    case unexpectedReceipt(String)
    case streamError(String)

    var description: String {
        switch self {
        case .timedOut(let name): "public stream readiness timed out: \(name)"
        case .endedBeforeArrival(let name): "public stream ended before \(name)"
        case .unexpectedReceipt(let name): "public stream delivered an unexpected receipt before \(name)"
        case .streamError(let name): "public stream failed before \(name)"
        }
    }
}

/// Applies an outcome the consumer already recorded. Returns `true` when the
/// expected event arrived; a terminal outcome throws its exact classification.
/// `false` means no outcome exists yet, so the caller must still establish
/// absence through the watchdog.
private func applyRecordedPublicStreamOutcome(
    _ receipt: PublicStreamReceipt,
    named name: String
) throws -> Bool {
    switch receipt.outcome {
    case .expected:
        return true
    case .unexpected:
        throw PublicStreamReadinessFailure.unexpectedReceipt(name)
    case .ended:
        throw PublicStreamReadinessFailure.endedBeforeArrival(name)
    case .failed:
        throw PublicStreamReadinessFailure.streamError(name)
    case nil:
        return false
    }
}

/// A timeout is the only expected-absence result. EOF, transport failure and an
/// unexpected structured receipt remain terminal failures even when their latch
/// notification is delayed past the watchdog. The recorded outcome is consulted
/// before the wait and again after every wake-up, so the task-group race cannot
/// downgrade a terminal outcome to absence.
private func waitForPublicStreamEvent(
    _ receipt: PublicStreamReceipt,
    named name: String,
    watchdog: Duration
) async throws {
    if try applyRecordedPublicStreamOutcome(receipt, named: name) { return }
    do {
        try await waitForCausalEvent(receipt.arrivals, named: name, watchdog: watchdog)
    } catch let failure as CausalWaitError {
        switch failure {
        case .timedOut:
            // The task group may select the watchdog after the consumer recorded
            // an outcome but before its notification became visible. The
            // optional test barrier holds this consult until the covering
            // witness has observed the timeout and completed its real record.
            await receipt.awaitPostWatchdogOutcomeConsult()
            if try applyRecordedPublicStreamOutcome(receipt, named: name) { return }
            throw PublicStreamReadinessFailure.timedOut(name)
        case .endedBeforeArrival:
            if try applyRecordedPublicStreamOutcome(receipt, named: name) { return }
            throw PublicStreamReadinessFailure.endedBeforeArrival(name)
        }
    }
    if try applyRecordedPublicStreamOutcome(receipt, named: name) { return }
    throw PublicStreamReadinessFailure.endedBeforeArrival(name)
}

enum PublicStreamAbsenceMode: String, CaseIterable, Sendable {
    case open
    case eof
    case error
    case unexpected

    var port: Int {
        switch self {
        case .open: 12604
        case .eof: 12605
        case .error: 12606
        case .unexpected: 12607
        }
    }

    /// The open-stream control keeps the deliberately short absence bound. The
    /// terminal controls observe their actual receipt under the bounded causal
    /// guard; they must never be accepted because the watchdog expired first.
    var watchdog: Duration {
        self == .open ? .milliseconds(50) : .seconds(10)
    }
}

/// Expected terminal classification for the covering negative controls.
private func expectedPublicStreamFailure(
    for outcome: PublicStreamReceipt.Outcome
) -> PublicStreamReadinessFailure? {
    switch outcome {
    case .ended: .endedBeforeArrival("evt_start")
    case .failed: .streamError("evt_start")
    case .unexpected: .unexpectedReceipt("evt_start")
    case .expected: nil
    }
}

@Suite(.timeLimit(.minutes(1)))
struct OpenCodeV2TransportR2Tests {
    // MARK: Handoff cancellation and terminal outcome

    @Test func alreadyCanceledConsumerDoesNotRegisterAtHandoff() async throws {
        let handoff = OpenCodeEventHandoff()
        let gate = CancellationInsensitiveGate()

        let consumer = Task { () -> OpenCodeV2Inbound? in
            await gate.wait()
            return try await handoff.next()
        }
        await gate.waitForRegistration()
        consumer.cancel()
        gate.release()

        let result = try await consumer.value
        #expect(result == nil)
        #expect(await handoff.awaitDemand() == false)
    }

    @Test func cancellationBeforeRegistrationResolvesImmediately() async throws {
        let handoff = OpenCodeEventHandoff()
        handoff.cancel()

        let result = try await handoff.next()
        #expect(result == nil)
        #expect(await handoff.awaitDemand() == false)
    }

    @Test func registrationBeforeCancellationCompletesWithoutFurtherDemand() async throws {
        let handoff = OpenCodeEventHandoff()
        let consumer = Task { try await handoff.next() }

        // Consuming the demand is the synchronization proof that next() registered.
        #expect(await handoff.awaitDemand() == true)
        consumer.cancel()
        let result = try await consumer.value
        #expect(result == nil)
        #expect(await handoff.awaitDemand() == false)
    }

    @Test func failedHandshakeCompletedReaderBeforeFirstNextThrowsExactError() async throws {
        let port = 12601
        let fixture = R2HTTPFixture.install(port: port)
        fixture.reply = .response(
            status: 200,
            contentType: "application/json",
            body: Data("{}".utf8)
        )
        let session = makeR2Session()
        defer { session.invalidateAndCancel() }
        let handoff = OpenCodeEventHandoff()
        let request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/event")!)

        let reader = Task {
            await OpenCodeEventReader.run(
                handoff: handoff,
                session: session,
                request: request
            )
        }
        _ = handoff.install(reader: reader)
        await reader.value

        let failure = await captureR2Error {
            _ = try await handoff.next()
        }
        #expect(failure as? OpenCodeV2TransportError == .invalidResponse)
        #expect(await handoff.awaitDemand() == false)

        // A canceled next resolves nil even though a failure is recorded; a later
        // uncanceled caller must still observe the recorded error. The gate proves
        // cancellation happened before next() was called.
        let gate = CancellationInsensitiveGate()
        let canceled = Task { () -> OpenCodeV2Inbound? in
            await gate.wait()
            return try await handoff.next()
        }
        await gate.waitForRegistration()
        canceled.cancel()
        gate.release()
        let canceledResult = try await canceled.value
        #expect(canceledResult == nil)
        let laterFailure = await captureR2Error {
            _ = try await handoff.next()
        }
        #expect(laterFailure as? OpenCodeV2TransportError == .invalidResponse)
    }

    // MARK: Demand-driven parser input

    @Test func controlledByteSourceDeliversExactEventsPerDemand() async throws {
        let firstFrame = executionFrame(id: "evt_one", event: "started")
        let secondFrame = executionFrame(id: "evt_two", event: "succeeded")
        let source = ControlledByteSource(frames: [firstFrame, secondFrame])
        let handoff = OpenCodeEventHandoff()
        let reader = Task {
            await OpenCodeEventReader.run(handoff: handoff, bytes: ControlledByteSequence(source: source))
        }
        _ = handoff.install(reader: reader)

        source.grant(firstFrame.count)
        let first = try await handoff.next()
        #expect(r2EventID(first) == "evt_one")
        #expect(source.pullCount == firstFrame.count)
        #expect(source.unauthorizedPulls == 0)

        // No demand and no permits exist here. An over-reading parser records an
        // unauthorized pull and cannot deliver the second event.
        source.grant(secondFrame.count)
        let second = try await handoff.next()
        #expect(r2EventID(second) == "evt_two")
        #expect(source.unauthorizedPulls == 0)

        handoff.cancel()
        reader.cancel()
        await reader.value
        #expect(source.unauthorizedPulls == 0)
    }

    @Test func controlledByteSourceOverflowPausesThenDeliversSuccess() async throws {
        let oversized = oversizedFrame()
        let valid = executionFrame(id: "evt_after", event: "succeeded")
        let source = ControlledByteSource(frames: [oversized, valid])
        let handoff = OpenCodeEventHandoff()
        let reader = Task {
            await OpenCodeEventReader.run(handoff: handoff, bytes: ControlledByteSequence(source: source))
        }
        _ = handoff.install(reader: reader)

        // The first byte beyond the existing 1 MiB frame cap satisfies demand 1.
        // Remaining frame bytes are not permitted until the test grants demand 2.
        let trigger = 1_048_577
        source.grant(trigger)
        let first = try await handoff.next()
        #expect(r2IsOverflow(first))
        #expect(source.pullCount == trigger)
        #expect(source.unauthorizedPulls == 0)

        source.grant(oversized.count - trigger + valid.count)
        let second = try await handoff.next()
        #expect(r2EventID(second) == "evt_after")
        #expect(source.unauthorizedPulls == 0)

        handoff.cancel()
        reader.cancel()
        await reader.value
        #expect(source.unauthorizedPulls == 0)
    }

    @Test func sseCommentDeliversBoundedActivityReceipt() async throws {
        let comment = Data(": heartbeat\n\n".utf8)
        let event = executionFrame(id: "evt_after", event: "started")
        let source = ControlledByteSource(frames: [comment, event])
        let handoff = OpenCodeEventHandoff()
        let reader = Task {
            await OpenCodeEventReader.run(handoff: handoff, bytes: ControlledByteSequence(source: source))
        }
        _ = handoff.install(reader: reader)

        source.grant(comment.count)
        let first = await boundedNextInbound(handoff)
        guard case .activity = first else {
            Issue.record("an SSE comment must surface as a bounded activity receipt")
            handoff.cancel()
            reader.cancel()
            await reader.value
            return
        }
        // The activity is delivered at the comment line terminator; the blank-line
        // separator is not consumed until the next demand.
        #expect(source.pullCount == comment.count - 1)
        #expect(source.unauthorizedPulls == 0)

        source.grant(comment.count - source.pullCount + event.count)
        let second = await boundedNextInbound(handoff)
        #expect(r2EventID(second) == "evt_after")
        #expect(source.unauthorizedPulls == 0)

        handoff.cancel()
        reader.cancel()
        await reader.value
    }

    @Test func acceptedHandshakeDeliversInitialActivityReceipt() async throws {
        let port = 12608
        let fixture = R2HTTPFixture.install(port: port)
        fixture.reply = .sse([], finish: false)
        let (transport, session) = makeR2Transport(port: port)
        defer { session.invalidateAndCancel() }
        let stream = transport.events()
        var iterator = stream.makeAsyncIterator()
        do {
            try await waitForCausalEvent(fixture.requestArrivals,
                named: "public stream subscription request", watchdog: .seconds(10))
        } catch {
            session.invalidateAndCancel()
            throw error
        }
        let first = try await iterator.next()
        guard case .activity = first else {
            Issue.record("an accepted authenticated stream must report an activity receipt")
            session.invalidateAndCancel()
            return
        }
        withExtendedLifetime(stream) {}
        session.invalidateAndCancel()
        try await waitR2Until { fixture.stopCount > 0 }
    }

    @Test func commentActivityDoesNotBypassDemandOrPayloadLimits() async throws {
        // A single oversized comment frame is bounded by the existing frame cap and
        // surfaces as overflow, never as an accepted activity receipt.
        let oversized = Data(": ".utf8) + Data(repeating: 0x78, count: 1_048_577) + Data("\n\n".utf8)
        let source = ControlledByteSource(frames: [oversized])
        let handoff = OpenCodeEventHandoff()
        let reader = Task {
            await OpenCodeEventReader.run(handoff: handoff, bytes: ControlledByteSequence(source: source))
        }
        _ = handoff.install(reader: reader)

        source.grant(1_048_577)
        let first = await boundedNextInbound(handoff)
        #expect(r2IsOverflow(first))
        #expect(source.unauthorizedPulls == 0)

        handoff.cancel()
        reader.cancel()
        await reader.value
    }

    @Test func cancelingDemandPausedReaderReleasesItWithoutUnauthorizedPulls() async throws {
        let frame = executionFrame(id: "evt_one", event: "started")
        let source = ControlledByteSource(frames: [frame])
        let handoff = OpenCodeEventHandoff()
        let reader = Task {
            await OpenCodeEventReader.run(handoff: handoff, bytes: ControlledByteSequence(source: source))
        }
        _ = handoff.install(reader: reader)

        source.grant(frame.count)
        let first = try await handoff.next()
        #expect(r2EventID(first) == "evt_one")
        #expect(source.pullCount == frame.count)

        // No further demand: the reader must be suspended in awaitDemand, not
        // pulling more bytes.
        handoff.cancel()
        await reader.value
        #expect(source.pullCount == frame.count)
        #expect(source.unauthorizedPulls == 0)
    }

    // MARK: Public stream cleanup and overflow continuity

    @Test func independentlyRetainedPublicStreamStopsHTTPAfterConsumerCancel() async throws {
        let port = 12602
        let fixture = R2HTTPFixture.install(port: port)
        fixture.reply = .sse([executionFrame(id: "evt_start", event: "started")], finish: false)
        let (transport, session) = makeR2Transport(port: port)
        defer { session.invalidateAndCancel() }

        let stream = transport.events()
        let received = EventLatch()
        let consumer = Task {
            do {
                for try await inbound in stream {
                    if case .event(let event) = inbound, event.id == "evt_start" {
                        received.signal()
                    }
                }
            } catch {}
        }
        do {
            try await waitForCausalEvent(received.events, named: "evt_start consumer receipt", watchdog: .seconds(10))
            consumer.cancel()
            // The stream remains retained by this test while HTTP cleanup happens.
            try await waitR2Until { fixture.stopCount > 0 }
            withExtendedLifetime(stream) {}
            session.invalidateAndCancel()
            await consumer.value
        } catch {
            consumer.cancel()
            session.invalidateAndCancel()
            await consumer.value
            throw error
        }
    }

    @Test(arguments: PublicStreamAbsenceMode.allCases)
    func absentPublicStreamEventClassification(mode: PublicStreamAbsenceMode) async throws {
        let port = mode.port
        let fixture = R2HTTPFixture.install(port: port)
        switch mode {
        case .open, .eof:
            fixture.reply = .sse([], finish: mode == .eof)
        case .error:
            // A real transport failure: the handshake response is not an event stream.
            fixture.reply = .response(status: 200, contentType: "application/json", body: Data("{}".utf8))
        case .unexpected:
            fixture.reply = .sse([executionFrame(id: "evt_other", event: "started")], finish: false)
        }
        let (transport, session) = makeR2Transport(port: port)
        let stream = transport.events()
        let receipt = PublicStreamReceipt()
        let consumer = Task {
            defer { receipt.finish() }
            do {
                for try await inbound in stream {
                    // Liveness receipts are not provider events and never satisfy or
                    // contaminate the payload readiness oracle.
                    if case .activity = inbound { continue }
                    if case .event(let event) = inbound, event.id == "evt_start" {
                        receipt.record(.expected)
                    } else {
                        receipt.record(.unexpected)
                    }
                }
                // Cleanup cancellation ends the stream normally; only an uncancelled
                // end is EOF evidence for the readiness classification.
                if !Task.isCancelled { receipt.record(.ended) }
            } catch {
                // A cancellation caused by this test's cleanup is not a transport
                // failure. Every other error is recorded so it cannot become absence.
                if !Task.isCancelled { receipt.record(.failed, error: error) }
            }
        }
        do {
            // A deliberately short absence phase is only meaningful once this owned
            // request reached the fixture; otherwise cleanup can cancel it before HTTP
            // starts and the stop receipt would be absent for an unrelated reason.
            try await waitForCausalEvent(fixture.requestArrivals,
                named: "public stream subscription request", watchdog: .seconds(10))
            do {
                try await waitForPublicStreamEvent(receipt, named: "evt_start", watchdog: mode.watchdog)
                Issue.record("A missing evt_start must not satisfy readiness: \(mode.rawValue)")
            } catch let failure as PublicStreamReadinessFailure {
                switch mode {
                case .open:
                    #expect(failure == .timedOut("evt_start"))
                case .eof:
                    #expect(failure == .endedBeforeArrival("evt_start"))
                case .error:
                    #expect(failure == .streamError("evt_start"))
                    #expect(receipt.error as? OpenCodeV2TransportError == .invalidResponse)
                case .unexpected:
                    #expect(failure == .unexpectedReceipt("evt_start"))
                }
            }
        } catch {
            consumer.cancel()
            session.invalidateAndCancel()
            await consumer.value
            throw error
        }
        consumer.cancel()
        session.invalidateAndCancel()
        await consumer.value
        withExtendedLifetime(stream) {}
        try await waitR2Until { fixture.stopCount > 0 }
    }

    @Test(arguments: [
        PublicStreamReceipt.Outcome.ended,
        .failed,
        .unexpected,
    ])
    fileprivate func recordedPublicStreamOutcomeSurvivesUndeliveredNotification(
        outcome: PublicStreamReceipt.Outcome
    ) async throws {
        let receipt = PublicStreamReceipt(notificationDeferred: true)
        defer { receipt.finish() }
        let expected = try #require(expectedPublicStreamFailure(for: outcome))
        receipt.record(outcome, error: outcome == .failed ? OpenCodeV2TransportError.invalidResponse : nil)
        do {
            try await waitForPublicStreamEvent(receipt, named: "evt_start", watchdog: .milliseconds(250))
            Issue.record("A recorded \(outcome) must not satisfy readiness")
        } catch let failure as PublicStreamReadinessFailure {
            #expect(failure == expected)
        }
        if outcome == .failed {
            #expect(receipt.error as? OpenCodeV2TransportError == .invalidResponse)
        }
        receipt.deliverNotification()
    }

    @Test(arguments: [
        PublicStreamReceipt.Outcome.ended,
        .failed,
        .unexpected,
    ])
    fileprivate func publicStreamOutcomeRecordedBeforeWatchdogObservationKeepsClassification(
        outcome: PublicStreamReceipt.Outcome
    ) async throws {
        let consultBarrier = OutcomeConsultBarrier()
        let receipt = PublicStreamReceipt(
            notificationDeferred: true,
            outcomeConsultBarrier: consultBarrier
        )
        defer {
            receipt.finish()
            receipt.releasePostWatchdogOutcomeConsult()
        }
        let expected = try #require(expectedPublicStreamFailure(for: outcome))
        let waiter = Task {
            try await waitForPublicStreamEvent(receipt, named: "evt_start", watchdog: .seconds(1))
        }
        do {
            // The readiness check reads the receipt before waiting. Waiting for
            // that read orders the record after it, so the held notification
            // cannot wake the waiter and the watchdog is its only wake-up.
            try await waitForCausalEvent(receipt.outcomeCheckArrivals,
                named: "pre-wait outcome check", watchdog: .seconds(1))
            // The second boundary is record -> post-watchdog consult. The
            // barrier arrival proves the watchdog fired and reached the consult,
            // and the permit is not released until `record` has completed, so
            // the consult cannot read nil before this record. Both waits are
            // bounded failure watchdogs; neither is a timing assumption.
            try await waitForCausalEvent(consultBarrier.arrivals.events,
                named: "post-watchdog outcome consult", watchdog: .seconds(5))
            receipt.record(outcome, error: outcome == .failed ? OpenCodeV2TransportError.invalidResponse : nil)
            receipt.releasePostWatchdogOutcomeConsult()
            do {
                try await waiter.value
                Issue.record("A recorded \(outcome) must not satisfy readiness")
            } catch let failure as PublicStreamReadinessFailure {
                #expect(failure == expected)
            }
        } catch {
            waiter.cancel()
            receipt.deliverNotification()
            receipt.releasePostWatchdogOutcomeConsult()
            _ = await waiter.result
            throw error
        }
        receipt.deliverNotification()
        _ = await waiter.result
    }

    @Test func publicOverflowThenValidStructuredExecutionSucceeds() async throws {
        let port = 12603
        let fixture = R2HTTPFixture.install(port: port)
        fixture.reply = .sse([
            oversizedFrame(),
            executionFrame(id: "evt_after", event: "succeeded"),
        ], finish: false)
        let (transport, session) = makeR2Transport(port: port)
        defer { session.invalidateAndCancel() }

        let stream = transport.events()
        var iterator = stream.makeAsyncIterator()
        // The accepted handshake reports its own bounded activity receipt first.
        guard let baseline = try await iterator.next(), case .activity = baseline else {
            Issue.record("expected the accepted-handshake activity receipt")
            return
        }
        guard let first = try await iterator.next(), case .overflow = first else {
            Issue.record("expected overflow")
            return
        }
        guard let second = try await iterator.next(), case .event(let event) = second else {
            Issue.record("expected the later execution event")
            return
        }
        #expect(event.id == "evt_after")
        #expect(event.data == .execution(OpenCodeV2ExecutionEvent(
            sessionID: "ses_a",
            outcome: .succeeded,
            error: nil,
            reason: nil
        )))
        withExtendedLifetime(stream) {}
    }

    @Test func cancelingDemandPausedOverflowReaderReleasesIt() async throws {
        let oversized = oversizedFrame()
        let valid = executionFrame(id: "evt_after", event: "succeeded")
        let source = ControlledByteSource(frames: [oversized, valid])
        let handoff = OpenCodeEventHandoff()
        let reader = Task {
            await OpenCodeEventReader.run(handoff: handoff, bytes: ControlledByteSequence(source: source))
        }
        _ = handoff.install(reader: reader)

        let trigger = 1_048_577
        source.grant(trigger)
        let first = try await handoff.next()
        #expect(r2IsOverflow(first))
        #expect(source.pullCount == trigger)

        // Overflow satisfied demand 1. No further demand is granted; cancellation
        // while the reader is paused must release it without another pull.
        handoff.cancel()
        await reader.value
        #expect(source.pullCount == trigger)
        #expect(source.unauthorizedPulls == 0)
    }
}

// MARK: - Controlled byte input

private enum R2ByteError: Error, Equatable {
    case unauthorizedPull
}

/// Test-only external byte source. A pull without a granted permit is recorded
/// as an unauthorized pull and fails the reader, so an over-reading parser cannot
/// silently consume frames.
private final class ControlledByteSource: @unchecked Sendable {
    private let lock = NSLock()
    private let bytes: [UInt8]
    private var index = 0
    private var permits = 0
    private var pulls = 0
    private var unauthorized = 0

    init(frames: [Data]) {
        bytes = frames.flatMap { Array($0) }
    }

    var pullCount: Int { lock.withLock { pulls } }
    var unauthorizedPulls: Int { lock.withLock { unauthorized } }

    func grant(_ count: Int) {
        lock.withLock { permits += count }
    }

    func nextByte() throws -> UInt8? {
        let result: (UInt8?, Bool) = lock.withLock {
            pulls += 1
            guard permits > 0 else {
                unauthorized += 1
                return (nil, false)
            }
            permits -= 1
            guard index < bytes.count else { return (nil, true) }
            let byte = bytes[index]
            index += 1
            return (byte, true)
        }
        guard result.1 else { throw R2ByteError.unauthorizedPull }
        return result.0
    }
}

private struct ControlledByteSequence: AsyncSequence {
    typealias Element = UInt8
    typealias Failure = any Error

    let source: ControlledByteSource

    func makeAsyncIterator() -> Iterator {
        Iterator(source: source)
    }

    struct Iterator: AsyncIteratorProtocol {
        let source: ControlledByteSource

        mutating func next() async throws -> UInt8? {
            try source.nextByte()
        }
    }
}

// MARK: - URLProtocol fixture

private final class R2HTTPFixture: @unchecked Sendable {
    enum Reply: Sendable {
        case response(status: Int, contentType: String, body: Data)
        case sse([Data], finish: Bool)
    }

    static let registry = R2HTTPRegistry()
    let port: Int
    private let lock = NSLock()
    private let requestArrived = EventLatch()
    private var storedReply: Reply?
    private var stops = 0

    /// Actual URLProtocol request receipt, not elapsed time. The negative controls
    /// start their deliberately short absence phase only after this fires.
    var requestArrivals: AsyncStream<Void> { requestArrived.events }

    init(port: Int) {
        self.port = port
    }

    var reply: Reply? {
        get { lock.withLock { storedReply } }
        set { lock.withLock { storedReply = newValue } }
    }

    var stopCount: Int { lock.withLock { stops } }

    func stop() { lock.withLock { stops += 1 } }

    @discardableResult
    static func install(port: Int) -> R2HTTPFixture {
        let fixture = R2HTTPFixture(port: port)
        registry.install(fixture)
        return fixture
    }

    func receive(_ request: URLRequest) -> Reply? {
        requestArrived.signal()
        if request.url?.path == "/api/event" { return reply }
        return reply
    }
}

private final class R2HTTPRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Int: R2HTTPFixture] = [:]

    func install(_ fixture: R2HTTPFixture) {
        lock.withLock { values[fixture.port] = fixture }
    }

    func fixture(for port: Int) -> R2HTTPFixture? {
        lock.withLock { values[port] }
    }
}

private final class R2HTTPProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let port = url.port,
              let fixture = R2HTTPFixture.registry.fixture(for: port),
              let reply = fixture.receive(request) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        switch reply {
        case .response(let status, let contentType, let body):
            let response = HTTPURLResponse(
                url: url,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": contentType]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !body.isEmpty {
                client?.urlProtocol(self, didLoad: body)
            }
            client?.urlProtocolDidFinishLoading(self)
        case .sse(let chunks, let finish):
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/event-stream"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for chunk in chunks {
                client?.urlProtocol(self, didLoad: chunk)
            }
            if finish {
                client?.urlProtocolDidFinishLoading(self)
            }
        }
    }

    override func stopLoading() {
        guard let port = request.url?.port else { return }
        R2HTTPFixture.registry.fixture(for: port)?.stop()
    }
}

// MARK: - Test support

/// Cancellation-insensitive gate. The consumer waits until the test releases it,
/// after cancellation; this bypasses AsyncThrowingStream's cancelled-next shortcut.
private final class CancellationInsensitiveGate: @unchecked Sendable {
    private let lock = NSLock()
    private var waiter: CheckedContinuation<Void, Never>?
    private var registrationWaiter: CheckedContinuation<Void, Never>?
    private var released = false

    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if released {
                lock.unlock()
                continuation.resume()
            } else {
                waiter = continuation
                let registration = registrationWaiter
                registrationWaiter = nil
                lock.unlock()
                registration?.resume()
            }
        }
    }

    func waitForRegistration() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if waiter != nil || released {
                lock.unlock()
                continuation.resume()
            } else {
                registrationWaiter = continuation
                lock.unlock()
            }
        }
    }

    func release() {
        lock.lock()
        released = true
        let waiter = self.waiter
        self.waiter = nil
        lock.unlock()
        waiter?.resume()
    }
}

private func makeR2Session() -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [R2HTTPProtocol.self]
    return URLSession(configuration: configuration)
}

private func makeR2Transport(port: Int) -> (OpenCodeV2HTTPTransport, URLSession) {
    let session = makeR2Session()
    let endpoint = OpenCodeServiceEndpoint(
        url: URL(string: "http://127.0.0.1:\(port)")!,
        password: "synthetic-password"
    )
    return (OpenCodeV2HTTPTransport(endpoint: endpoint, session: session), session)
}

private func captureR2Error(_ operation: () async throws -> Void) async -> (any Error)? {
    do {
        try await operation()
        return nil
    } catch {
        return error
    }
}

private func r2EventID(_ inbound: OpenCodeV2Inbound?) -> String? {
    guard let inbound, case .event(let event) = inbound else { return nil }
    return event.id
}

/// Bounded wait for one inbound receipt. `nil` means no receipt arrived (or the
/// stream ended) and is always a test failure when an inbound is expected. Ordering
/// remains established by the controlled demand/permit gates, not by this watchdog.
private func boundedNextInbound(
    _ handoff: OpenCodeEventHandoff,
    watchdog: Duration = .seconds(3)
) async -> OpenCodeV2Inbound? {
    await withTaskGroup(of: OpenCodeV2Inbound?.self) { group in
        group.addTask {
            do { return try await handoff.next() } catch { return nil }
        }
        group.addTask {
            try? await Task.sleep(for: watchdog)
            return nil
        }
        let first = await group.next() ?? nil
        group.cancelAll()
        return first
    }
}

private func r2IsOverflow(_ inbound: OpenCodeV2Inbound?) -> Bool {
    guard let inbound, case .overflow = inbound else { return false }
    return true
}

private func executionFrame(id: String, event: String) -> Data {
    let body = #"{"id":"\#(id)","created":1000,"type":"session.execution.\#(event)","data":{"sessionID":"ses_a"}}"#
    return Data("data: \(body)\n\n".utf8)
}

private func oversizedFrame() -> Data {
    Data("data: ".utf8) + Data(repeating: 0x78, count: 1_048_577) + Data("\n\n".utf8)
}

/// Bounded completion detector, not ordering. Ordering is established by the
/// controlled demand/permit gates above.
private func waitR2Until(
    _ condition: @escaping @Sendable () -> Bool,
    sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    let deadline = ContinuousClock.now + .seconds(2)
    while !condition(), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(condition(), sourceLocation: sourceLocation)
}

#else
// Linux has no URLSession.bytes(for:); the production transport is macOS-facing.
@Suite("OpenCode v2 transport unavailable on FoundationNetworking")
struct OpenCodeV2TransportUnavailableTests {
    @Test func transportTestsRequireDarwin() {
        #expect(Bool(true))
    }
}
#endif
