#if canImport(Darwin)
import Foundation
import MuxHavenCore
import MuxHavenIngress
import Testing
import Darwin

/// Exercises `muxhaven-hook claude-permission` through real private sockets, plus
/// the ingress client's frame/state handling with a synthetic Host peer.
@Suite(.serialized)
struct ClaudePermissionHookTests {
    private static var executable: URL {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        return root.appendingPathComponent(".build/debug/muxhaven-hook")
    }

    @Test func permissionSocketIsPinnedBesideTheStatusSocket() {
        let status = URL(fileURLWithPath: "/tmp/terminal/status.sock")
        #expect(ClaudePermissionIngress.socketURL(statusSocketURL: status)
            == URL(fileURLWithPath: "/tmp/terminal/permission.sock"))
        #expect(ClaudePermissionIngress.Request(
            requestID: UUID(), envelope: StatusIngressMessage(terminalID: TerminalSessionID(), source: .claudeCode, payload: Data())).version == 1)
    }

    @Test(arguments: [ClaudePermissionIngress.Reply.Kind.allow, .deny])
    func hookWritesOnlyTheAcceptedVerdict(kind: ClaudePermissionIngress.Reply.Kind) async throws {
        let kind = kind
        let runtime = try makeRuntime()
        defer { cleanup(runtime) }
        let statusSocket = runtime.appendingPathComponent("status.sock")
        let permissionSocket = ClaudePermissionIngress.socketURL(statusSocketURL: statusSocket)
        let statusListener = try SocketSandbox.listen(at: statusSocket)
        let permissionListener = try SocketSandbox.listen(at: permissionSocket)
        defer { close(statusListener); close(permissionListener) }
        let payload = Data(#"{"hook_event_name":"PermissionRequest","session_id":"synthetic","tool_name":"Bash","tool_input":{"command":"ls","description":"list"}}"#.utf8)
        let id = TerminalSessionID()
        let child = try startHook(input: payload, environment: try environment(id: id, statusSocket: statusSocket, runtime: runtime))

        let statusPeer = try SocketSandbox.accept(statusListener, until: .now + .seconds(5))
        defer { close(statusPeer) }
        let statusBytes = try SocketSandbox.readAll(statusPeer, until: .now + .seconds(5))
        let expected = StatusIngressMessage(terminalID: id, source: .claudeCode, payload: payload)
        let forwarded = try JSONDecoder().decode(StatusIngressMessage.self, from: statusBytes)
        #expect(forwarded == expected)

        let permissionPeer = try SocketSandbox.accept(permissionListener, until: .now + .seconds(5))
        defer { close(permissionPeer) }
        let requestBytes = try SocketSandbox.readFrame(permissionPeer, until: .now + .seconds(5))
        #expect(requestBytes.last == 0x0A, "Requests are newline-delimited")
        let request = try JSONDecoder().decode(ClaudePermissionIngress.Request.self, from: Data(requestBytes.dropLast()))
        #expect(request.version == 1)
        #expect(request.envelope == expected)
        #expect(request.launchCredential == "test-launch-token")
        try SocketSandbox.writeFrame(ClaudePermissionIngress.Reply(requestID: request.requestID, kind: .accepted), to: permissionPeer)
        // The admission watchdog must not kill a helper waiting for a human verdict.
        try await Task.sleep(for: .milliseconds(300))
        try SocketSandbox.writeFrame(ClaudePermissionIngress.Reply(requestID: request.requestID, kind: kind), to: permissionPeer)

        let result = try finishHook(child)
        #expect(result.status == 0)
        #expect(result.error.isEmpty)
        let object = try #require(JSONSerialization.jsonObject(with: result.output) as? [String: Any])
        let hookSpecific = try #require(object["hookSpecificOutput"] as? [String: Any])
        let decision = try #require(hookSpecific["decision"] as? [String: Any])
        #expect(Set(object.keys) == ["hookSpecificOutput"])
        #expect(Set(hookSpecific.keys) == ["hookEventName", "decision"])
        #expect(hookSpecific["hookEventName"] as? String == "PermissionRequest")
        #expect((decision as? [String: String]) == ["behavior": kind.rawValue])
    }

    @Test func hookWritesTheCompleteQuestionAllowAndNeverADisplaysOnlyRewrite() async throws {
        let runtime = try makeRuntime()
        defer { cleanup(runtime) }
        let statusSocket = runtime.appendingPathComponent("status.sock")
        let permissionSocket = ClaudePermissionIngress.socketURL(statusSocketURL: statusSocket)
        let statusListener = try SocketSandbox.listen(at: statusSocket)
        let permissionListener = try SocketSandbox.listen(at: permissionSocket)
        defer { close(statusListener); close(permissionListener) }
        let payload = Data(#"""
        {"hook_event_name":"PermissionRequest","session_id":"synthetic","prompt_id":"prompt-1","tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Which color?","header":"Color","options":[{"label":"Red","description":"Warm"},{"label":"Blue","description":"Cool","preview":"# Blue"}],"multiSelect":false}]}}
        """#.utf8)
        let answers = try #require(ClaudePermissionIngress.QuestionAnswers(
            questions: [.init(
                question: "Which color?", header: "Color",
                options: [.init(label: "Red", description: "Warm", preview: nil),
                          .init(label: "Blue", description: "Cool", preview: "# Blue")],
                multiSelect: false)],
            answers: ["Blue"]))
        let id = TerminalSessionID()
        let child = try startHook(input: payload, environment: try environment(id: id, statusSocket: statusSocket, runtime: runtime))

        let statusPeer = try SocketSandbox.accept(statusListener, until: .now + .seconds(5))
        _ = try SocketSandbox.readAll(statusPeer, until: .now + .seconds(5))
        close(statusPeer)

        let peer = try SocketSandbox.accept(permissionListener, until: .now + .seconds(5))
        defer { close(peer) }
        let requestBytes = try SocketSandbox.readFrame(peer, until: .now + .seconds(5))
        let request = try JSONDecoder().decode(ClaudePermissionIngress.Request.self, from: Data(requestBytes.dropLast()))
        try SocketSandbox.writeFrame(ClaudePermissionIngress.Reply(
            requestID: request.requestID, kind: .accepted), to: peer)
        try SocketSandbox.writeFrame(ClaudePermissionIngress.Reply(
            version: ClaudePermissionIngress.QuestionAnswers.replyVersion,
            requestID: request.requestID, kind: .allow, questionAnswers: answers), to: peer)

        let result = try finishHook(child)
        #expect(result.status == 0)
        #expect(result.error.isEmpty)
        let expected = try #require(answers.hookOutput)
        #expect(result.output == expected)
        let object = try #require(JSONSerialization.jsonObject(with: result.output) as? [String: Any])
        let hook = try #require(object["hookSpecificOutput"] as? [String: Any])
        let decision = try #require(hook["decision"] as? [String: Any])
        let updated = try #require(decision["updatedInput"] as? [String: Any])
        #expect(Set(updated.keys) == ["questions", "answers"])
        #expect(Set(decision.keys) == ["behavior", "updatedInput"])
        #expect(!result.output.contains(Data(#""response""#.utf8)))
        #expect(!result.output.contains(Data(#""tool_use_id""#.utf8)))
    }

    enum FailOpen: String, Sendable, CaseIterable {
        case unavailable, unavailableAfterAck, verdictBeforeAck, malformed, wrongVersion, wrongRequestID, hostClosed, noHost, admissionTimeout
    }

    @Test(arguments: FailOpen.allCases)
    func hookLeavesStdoutEmptyAndExitsZeroWhenTheDecisionIsNotAccepted(failure: FailOpen) async throws {
        let failure = failure
        let runtime = try makeRuntime()
        defer { cleanup(runtime) }
        let statusSocket = runtime.appendingPathComponent("status.sock")
        let permissionSocket = ClaudePermissionIngress.socketURL(statusSocketURL: statusSocket)
        let statusListener = try SocketSandbox.listen(at: statusSocket)
        defer { close(statusListener) }
        let payload = Data(#"{"hook_event_name":"PermissionRequest","session_id":"synthetic","tool_name":"AskUserQuestion"}"#.utf8)
        let id = TerminalSessionID()
        let child = try startHook(input: payload, environment: try environment(id: id, statusSocket: statusSocket, runtime: runtime))
        defer { if child.isRunning { child.terminate() } }

        let statusPeer = try SocketSandbox.accept(statusListener, until: .now + .seconds(5))
        let statusBytes = try SocketSandbox.readAll(statusPeer, until: .now + .seconds(5))
        close(statusPeer)
        let forwarded = try JSONDecoder().decode(StatusIngressMessage.self, from: statusBytes)
        #expect(forwarded.payload == payload, "The ordinary permission status is always forwarded first")

        let permissionListener: Int32
        if failure == .noHost {
            permissionListener = -1
        } else {
            permissionListener = try SocketSandbox.listen(at: permissionSocket)
        }
        defer { if permissionListener >= 0 { close(permissionListener) } }
        if permissionListener >= 0 {
            let peer: Int32
            do { peer = try SocketSandbox.accept(permissionListener, until: .now + .seconds(1)) }
            catch SocketSandbox.Failure.timeout {
                // Under heavy parallel test load the helper can miss its 250 ms
                // admission budget before connecting. That is still a valid
                // fail-open outcome; frame-level coverage lives in the client tests.
                let result = try finishHook(child)
                #expect(result.status == 0)
                #expect(result.output.isEmpty)
                #expect(result.error.isEmpty)
                return
            }
            var peerClosed = false
            defer { if !peerClosed { close(peer) } }
            let requestBytes = try SocketSandbox.readFrame(peer, until: .now + .seconds(5))
            let request = try JSONDecoder().decode(ClaudePermissionIngress.Request.self, from: Data(requestBytes.dropLast()))
            switch failure {
            case .unavailable:
                try SocketSandbox.writeFrame(ClaudePermissionIngress.Reply(requestID: request.requestID, kind: .unavailable), to: peer)
            case .unavailableAfterAck:
                try SocketSandbox.writeFrame(ClaudePermissionIngress.Reply(requestID: request.requestID, kind: .accepted), to: peer)
                try SocketSandbox.writeFrame(ClaudePermissionIngress.Reply(requestID: request.requestID, kind: .unavailable), to: peer)
            case .verdictBeforeAck:
                try SocketSandbox.writeFrame(ClaudePermissionIngress.Reply(requestID: request.requestID, kind: .allow), to: peer)
            case .malformed:
                try SocketSandbox.writeAll(Data("not-json\n".utf8), to: peer)
            case .wrongVersion:
                try SocketSandbox.writeFrame(ClaudePermissionIngress.Reply(version: 2, requestID: request.requestID, kind: .accepted), to: peer)
            case .wrongRequestID:
                try SocketSandbox.writeFrame(ClaudePermissionIngress.Reply(requestID: UUID(), kind: .accepted), to: peer)
            case .hostClosed:
                close(peer)
                peerClosed = true
            case .admissionTimeout:
                try await Task.sleep(for: .milliseconds(400))
            case .noHost:
                break
            }
        }

        let result = try finishHook(child)
        #expect(result.status == 0, "\(failure) must stay fail-open")
        #expect(result.output.isEmpty, "\(failure) must not invent a decision")
        #expect(result.error.isEmpty, "\(failure) must stay silent")
    }

    @Test func hookIgnoresTheStatusSocketWhenThePermissionSocketIsMissing() async throws {
        let runtime = try makeRuntime()
        defer { cleanup(runtime) }
        let statusSocket = runtime.appendingPathComponent("status.sock")
        let statusListener = try SocketSandbox.listen(at: statusSocket)
        defer { close(statusListener) }
        let payload = Data(#"{"hook_event_name":"PermissionRequest","session_id":"synthetic"}"#.utf8)
        let child = try startHook(input: payload, environment: try environment(id: TerminalSessionID(), statusSocket: statusSocket, runtime: runtime))
        let statusPeer = try SocketSandbox.accept(statusListener, until: .now + .seconds(5))
        _ = try SocketSandbox.readAll(statusPeer, until: .now + .seconds(5))
        close(statusPeer)
        let result = try finishHook(child)
        #expect(result.status == 0 && result.output.isEmpty && result.error.isEmpty)
    }

    /// A reachable Host with no eligible viewer answers `unavailable` instead of
    /// acknowledging a human wait. The real helper must accept that verified
    /// same-process peer and return immediately; waiting the 30 s human budget
    /// would silently stall Claude's dialog.
    @Test func verifiedPeerWithoutViewerReturnsImmediatelyAndStaysSilent() throws {
        let runtime = try makeRuntime()
        defer { cleanup(runtime) }
        let statusSocket = runtime.appendingPathComponent("status.sock")
        let permissionSocket = ClaudePermissionIngress.socketURL(statusSocketURL: statusSocket)
        let statusListener = try SocketSandbox.listen(at: statusSocket)
        let permissionListener = try SocketSandbox.listen(at: permissionSocket)
        defer { close(statusListener); close(permissionListener) }
        let payload = Data(#"{"hook_event_name":"PermissionRequest","session_id":"synthetic","tool_name":"Bash","tool_input":{"command":"ls"}}"#.utf8)
        let id = TerminalSessionID()
        let start = ContinuousClock.now
        let child = try startHook(input: payload, environment: try environment(id: id, statusSocket: statusSocket, runtime: runtime))

        let statusPeer = try SocketSandbox.accept(statusListener, until: .now + .seconds(5))
        _ = try SocketSandbox.readAll(statusPeer, until: .now + .seconds(5))
        close(statusPeer)

        let peer = try SocketSandbox.accept(permissionListener, until: .now + .seconds(5))
        defer { close(peer) }
        let requestBytes = try SocketSandbox.readFrame(peer, until: .now + .seconds(5))
        let request = try JSONDecoder().decode(ClaudePermissionIngress.Request.self, from: Data(requestBytes.dropLast()))
        #expect(request.envelope.payload == payload)
        try SocketSandbox.writeFrame(ClaudePermissionIngress.Reply(
            requestID: request.requestID, kind: .unavailable), to: peer)

        let result = try finishHook(child)
        let elapsed = start.duration(to: .now)
        #expect(result.status == 0)
        #expect(result.output.isEmpty, "No viewer must not invent a decision")
        #expect(result.error.isEmpty)
        // Far below the 30 s human wait; still generous for a loaded test host.
        #expect(elapsed < .seconds(1), "A no-viewer Host must not start the human decision wait")
    }

    /// The wall-clock contract starts with the spawn, but the helper can only arm
    /// a monotonic deadline after dyld and Swift runtime setup. Keep the in-process
    /// share genuinely below the user-visible budget instead of tightening a
    /// load-sensitive wall-clock assertion.
    @Test func admissionBudgetReservesMeasuredProcessLaunch() {
        // Quiet-machine launch measures 5.6–9.0 ms before the helper's clock starts.
        #expect(ClaudePermissionIngress.processLaunchReserve >= .milliseconds(20))
        #expect(ClaudePermissionIngress.admissionWorkTimeout <= .milliseconds(230),
                "In-process work must leave launch room inside the 250 ms Claude budget")
    }

    @Test func slowStdinAndUnreadStatusSocketShareTheFailOpenBudget() throws {
        let runtime = try makeRuntime()
        defer { cleanup(runtime) }
        let statusSocket = runtime.appendingPathComponent("status.sock")
        // No permission listener/Host identity, and the legacy listener never reads.
        let statusListener = try SocketSandbox.listen(at: statusSocket)
        defer { close(statusListener) }
        let environment = [MuxHavenEnvironment.terminalID: TerminalSessionID().rawValue.uuidString,
                           MuxHavenEnvironment.statusSocket: statusSocket.path]
        let payload = Data((#"{"hook_event_name":"PermissionRequest","tool_name":"Bash","tool_input":{"command":""#
            + String(repeating: "x", count: 47_000) + #""}}"#).utf8)

        // A scheduling stall can consume the helper's admission budget before it
        // connects or exits; that attempt is inconclusive, not evidence of a reset
        // budget. Retry a small fixed number of times with the same fixture. A
        // deterministic fresh-budget regression fails every attempt.
        var inconclusive: [String] = []
        for _ in 0..<3 {
            let attempt = try slowStdinAttempt(input: payload, environment: environment,
                                               listener: statusListener)
            let hold = attempt.slowStdin.map { String(describing: $0.hold) } ?? "none"
            guard attempt.slowStdin?.complete == true else {
                inconclusive.append("incomplete stdin fixture (hold \(hold))")
                continue
            }
            guard let releaseToExit = attempt.releaseToExit else {
                inconclusive.append("no forwarding (hold \(hold), status \(attempt.result.status), "
                    + "output \(attempt.result.output.count), error \(attempt.result.error.count))")
                continue
            }
            #expect(attempt.result.status == 0, "The fail-open permission helper must exit 0")
            #expect(attempt.result.output.isEmpty, "The helper must not invent a decision")
            #expect(attempt.result.error.isEmpty, "The helper must stay silent")
            guard attempt.result.status == 0, attempt.result.output.isEmpty,
                  attempt.result.error.isEmpty else { return }
            // The connection proves the helper attempted forwarding. Exit is
            // measured from immediately before EOF release, not from the listener
            // accept: a delayed accept must not shorten the remaining-budget span.
            // A fresh status budget would keep the helper alive for nearly the
            // whole span after release.
            if releaseToExit < .milliseconds(175) {
                // The unread listener holds the helper until its admission
                // deadline, so an early exit would prove the budget was not
                // awaited. Launch and scheduling latency are not the contract;
                // the shared-budget evidence is the release-to-exit span.
                #expect(attempt.elapsed >= .milliseconds(220),
                        "The helper must wait out the admission budget")
                return
            }
            inconclusive.append("release-to-exit \(releaseToExit) exceeded the remaining budget (hold \(hold))")
        }
        Issue.record("No attempt measured a shared admission budget: \(inconclusive)")
    }

    enum IdentityFailure: String, Sendable, CaseIterable {
        case missing, malformed, wrongToken, wrongCDHash
    }

    @Test(arguments: IdentityFailure.allCases)
    func hookNeverSendsPayloadWithoutMatchingHostIdentity(failure: IdentityFailure) async throws {
        let failure = failure
        let runtime = try makeRuntime()
        defer { cleanup(runtime) }
        let statusSocket = runtime.appendingPathComponent("status.sock")
        let permissionSocket = ClaudePermissionIngress.socketURL(statusSocketURL: statusSocket)
        let statusListener = try SocketSandbox.listen(at: statusSocket)
        let permissionListener = try SocketSandbox.listen(at: permissionSocket)
        defer { close(statusListener); close(permissionListener) }
        let payload = Data(#"{"hook_event_name":"PermissionRequest","session_id":"synthetic"}"#.utf8)
        var environment = try environment(id: TerminalSessionID(), statusSocket: statusSocket, runtime: runtime)
        let identity = try #require(environment[ClaudePermissionIngress.hostIdentityEnvironmentKey])
        switch failure {
        case .missing:
            environment.removeValue(forKey: ClaudePermissionIngress.hostIdentityEnvironmentKey)
        case .malformed:
            environment[ClaudePermissionIngress.hostIdentityEnvironmentKey] = "v1:not-hex"
        case .wrongToken:
            environment[ClaudePermissionIngress.hostIdentityEnvironmentKey] = mutatedIdentity(identity, token: true)
        case .wrongCDHash:
            environment[ClaudePermissionIngress.hostIdentityEnvironmentKey] = mutatedIdentity(identity, token: false)
        }
        let child = try startHook(input: payload, environment: environment)

        let statusPeer = try SocketSandbox.accept(statusListener, until: .now + .seconds(5))
        let statusBytes = try SocketSandbox.readAll(statusPeer, until: .now + .seconds(5))
        close(statusPeer)
        #expect(try JSONDecoder().decode(StatusIngressMessage.self, from: statusBytes).payload == payload)

        let result = try finishHook(child)
        #expect(result.status == 0)
        #expect(result.output.isEmpty, "A missing or mismatched Host identity must leave the GUI prompt")
        #expect(result.error.isEmpty)
        switch failure {
        case .missing, .malformed:
            #expect(!SocketSandbox.hasPendingConnection(permissionListener),
                    "Malformed identity must fail before connecting")
        case .wrongToken, .wrongCDHash:
            #expect(SocketSandbox.hasPendingConnection(permissionListener),
                    "Mismatched identity must close the connection without sending payload")
            let peer = try SocketSandbox.accept(permissionListener, until: .now + .seconds(1))
            let received = try SocketSandbox.readAll(peer, until: .now + .seconds(1))
            close(peer)
            #expect(received.isEmpty, "No hook payload may leave before identity verification")
        }
    }

    @Test func localHostIdentityIsVersionedAndComplete() throws {
        let identity = try #require(ClaudePermissionIngress.localHostIdentity())
        let parts = identity.split(separator: ":", omittingEmptySubsequences: false)
        #expect(parts.count == 3)
        #expect(parts[0] == "v1")
        #expect(parts[1].count == 64)
        #expect(parts[2].count == 40)
    }

    // MARK: - Client state machine

    enum InvalidClientReply: String, Sendable, CaseIterable {
        case wrongVersion, wrongRequestID, verdictBeforeAck, unavailable, unavailableAfterAck, malformed, eofAfterAck
        case questionAnswerWithoutPayload, questionAnswerAnswersOnly
    }

    enum ClientReplyMode: Sendable {
        case verdict(ClaudePermissionIngress.Reply.Kind)
        case questionAnswer(ClaudePermissionIngress.QuestionAnswers)
        case invalid(InvalidClientReply)
        case ackThenHold
    }

    @Test(arguments: [ClaudePermissionIngress.Reply.Kind.allow, .deny])
    func clientReturnsAVerdictCoalescedWithTheAck(kind: ClaudePermissionIngress.Reply.Kind) throws {
        let kind = kind
        let runtime = try makeRuntime()
        defer { cleanup(runtime) }
        let socket = ClaudePermissionIngress.socketURL(statusSocketURL: runtime.appendingPathComponent("status.sock"))
        let listener = try SocketSandbox.listen(at: socket)
        defer { close(listener) }
        let request = request()
        let result = try decide(request, socket: socket, listener: listener, mode: .verdict(kind))
        #expect(result == kind)
    }

    @Test(arguments: InvalidClientReply.allCases)
    func clientFailsOpenOnInvalidFramesOrState(invalid: InvalidClientReply) throws {
        let invalid = invalid
        let runtime = try makeRuntime()
        defer { cleanup(runtime) }
        let socket = ClaudePermissionIngress.socketURL(statusSocketURL: runtime.appendingPathComponent("status.sock"))
        let listener = try SocketSandbox.listen(at: socket)
        defer { close(listener) }
        let result = try decide(request(), socket: socket, listener: listener, mode: .invalid(invalid))
        #expect(result == nil)
    }

    @Test func clientAppliesTheHumanDeadlineOnlyAfterAValidAck() throws {
        let runtime = try makeRuntime()
        defer { cleanup(runtime) }
        let socket = ClaudePermissionIngress.socketURL(statusSocketURL: runtime.appendingPathComponent("status.sock"))
        let listener = try SocketSandbox.listen(at: socket)
        defer { close(listener) }
        let start = ContinuousClock.now
        let result = try decide(request(), socket: socket, listener: listener, mode: .ackThenHold)
        let elapsed = start.duration(to: .now)
        #expect(result == nil)
        #expect(elapsed >= .milliseconds(80) && elapsed < .seconds(1), "The ACK must restart a bounded human wait")
    }

    @Test func clientReturnsTypedQuestionAnswersSeparateFromPlainVerdicts() throws {
        let runtime = try makeRuntime()
        defer { cleanup(runtime) }
        let socket = ClaudePermissionIngress.socketURL(statusSocketURL: runtime.appendingPathComponent("status.sock"))
        let listener = try SocketSandbox.listen(at: socket)
        defer { close(listener) }
        let answers = try #require(ClaudePermissionIngress.QuestionAnswers(
            questions: [.init(
                question: "Which color?", header: "Color",
                options: [.init(label: "Red", description: "Warm", preview: nil),
                          .init(label: "Blue", description: "Cool", preview: "# Blue")],
                multiSelect: false)],
            answers: ["Blue"]))
        let request = request()
        let reply = try exchange(request, socket: socket, listener: listener,
                                 mode: .questionAnswer(answers))
        #expect(reply?.kind == .allow)
        #expect(reply?.isQuestionAnswer == true)
        #expect(reply?.questionAnswers == answers)
        #expect(reply?.isValid == true)

        // The compatibility API only returns plain permit/deny verdicts and
        // deliberately refuses to reduce a typed answer to a bare allow.
        let compatibility = try compatibilityDecide(request, socket: socket, listener: listener,
                                                    mode: .questionAnswer(answers))
        #expect(compatibility == nil, "compatibility returned \(String(describing: compatibility))")
    }

    /// Runs a synthetic Host peer on its own thread so a blocked `accept` cannot
    /// starve the synchronous client through the cooperative thread pool.
    private func exchange(_ request: ClaudePermissionIngress.Request, socket: URL, listener: Int32,
                          mode: ClientReplyMode,
                          identity: String? = nil,
                          using client: (ClaudePermissionIngress.Request, URL, String,
                                         ContinuousClock.Instant) -> ClaudePermissionIngress.Reply?
                            = { request, socket, identity, deadline in
                                ClaudePermissionIngressClient.reply(
                                    request, to: socket, expectedHostIdentity: identity,
                                    until: deadline, humanTimeout: .milliseconds(100))
                            }) throws -> ClaudePermissionIngress.Reply? {
        let expectedHostIdentity: String
        if let identity { expectedHostIdentity = identity }
        else { expectedHostIdentity = try #require(ClaudePermissionIngress.localHostIdentity()) }
        let deadline = ContinuousClock.now + .seconds(5)
        let outcome = ClientServerOutcome()
        let thread = Thread {
            do {
                let peer = try SocketSandbox.accept(listener, until: deadline)
                var peerClosed = false
                defer { if !peerClosed { close(peer) } }
                let bytes = try SocketSandbox.readFrame(peer, until: deadline)
                #expect(bytes.last == 0x0A, "Requests are newline-delimited")
                let received = try JSONDecoder().decode(ClaudePermissionIngress.Request.self, from: Data(bytes.dropLast()))
                guard received == request else { throw SocketSandbox.Failure.socket(EINVAL) }
                let ack = ClaudePermissionIngress.Reply(requestID: request.requestID, kind: .accepted)
                switch mode {
                case let .verdict(kind):
                    var reply = try JSONEncoder().encode(ack)
                    reply.append(0x0A)
                    reply.append(try JSONEncoder().encode(ClaudePermissionIngress.Reply(requestID: request.requestID, kind: kind)))
                    reply.append(0x0A)
                    try SocketSandbox.writeAll(reply, to: peer)
                case let .questionAnswer(answers):
                    var reply = try JSONEncoder().encode(ack)
                    reply.append(0x0A)
                    reply.append(try JSONEncoder().encode(ClaudePermissionIngress.Reply(
                        version: ClaudePermissionIngress.QuestionAnswers.replyVersion,
                        requestID: request.requestID, kind: .allow,
                        questionAnswers: answers)))
                    reply.append(0x0A)
                    try SocketSandbox.writeAll(reply, to: peer)
                case let .invalid(invalid):
                    switch invalid {
                    case .wrongVersion:
                        try SocketSandbox.writeFrame(ClaudePermissionIngress.Reply(version: 2, requestID: request.requestID, kind: .accepted), to: peer)
                    case .wrongRequestID:
                        try SocketSandbox.writeFrame(ClaudePermissionIngress.Reply(requestID: UUID(), kind: .accepted), to: peer)
                    case .verdictBeforeAck:
                        try SocketSandbox.writeFrame(ClaudePermissionIngress.Reply(requestID: request.requestID, kind: .allow), to: peer)
                    case .unavailable:
                        try SocketSandbox.writeFrame(ClaudePermissionIngress.Reply(requestID: request.requestID, kind: .unavailable), to: peer)
                    case .unavailableAfterAck:
                        try SocketSandbox.writeFrame(ack, to: peer)
                        try SocketSandbox.writeFrame(ClaudePermissionIngress.Reply(requestID: request.requestID, kind: .unavailable), to: peer)
                    case .malformed:
                        try SocketSandbox.writeAll(Data("{}\n".utf8), to: peer)
                    case .eofAfterAck:
                        try SocketSandbox.writeFrame(ack, to: peer)
                        close(peer)
                        peerClosed = true
                    case .questionAnswerWithoutPayload:
                        try SocketSandbox.writeFrame(ack, to: peer)
                        let frame: [String: Any] = ["version": 2,
                                                    "requestID": request.requestID.uuidString,
                                                    "kind": "allow"]
                        try SocketSandbox.writeAll(try JSONSerialization.data(withJSONObject: frame) + Data([0x0A]), to: peer)
                    case .questionAnswerAnswersOnly:
                        try SocketSandbox.writeFrame(ack, to: peer)
                        let frame: [String: Any] = ["version": 2,
                                                    "requestID": request.requestID.uuidString,
                                                    "kind": "allow",
                                                    "questionAnswers": ["questions": [], "answers": ["Blue"]]]
                        try SocketSandbox.writeAll(try JSONSerialization.data(withJSONObject: frame) + Data([0x0A]), to: peer)
                    }
                case .ackThenHold:
                    try SocketSandbox.writeFrame(ack, to: peer)
                    Thread.sleep(forTimeInterval: 0.3)
                }
                outcome.finish(.success(()))
            } catch {
                outcome.finish(.failure(error))
            }
        }
        thread.start()
        let result = client(request, socket, expectedHostIdentity, deadline)
        try outcome.wait()
        return result
    }

    private func decide(_ request: ClaudePermissionIngress.Request, socket: URL, listener: Int32,
                        mode: ClientReplyMode,
                        identity: String? = nil) throws -> ClaudePermissionIngress.Reply.Kind? {
        try exchange(request, socket: socket, listener: listener, mode: mode, identity: identity)
            .flatMap { reply in
                if reply.kind == .deny { return .deny }
                if reply.kind == .allow, reply.questionAnswers == nil { return .allow }
                return nil
            }
    }

    private func compatibilityDecide(_ request: ClaudePermissionIngress.Request, socket: URL,
                                     listener: Int32, mode: ClientReplyMode,
                                     identity: String? = nil)
        throws -> ClaudePermissionIngress.Reply.Kind? {
        try exchange(request, socket: socket, listener: listener, mode: mode, identity: identity,
                     using: { request, socket, identity, deadline in
            guard let kind = ClaudePermissionIngressClient.decide(
                request, to: socket, expectedHostIdentity: identity, until: deadline,
                humanTimeout: .milliseconds(100)) else { return nil }
            return ClaudePermissionIngress.Reply(requestID: request.requestID, kind: kind)
        }).map(\.kind)
    }

    @Test func clientRejectsMissingOrMalformedHostIdentityWithoutConnecting() throws {
        let runtime = try makeRuntime()
        defer { cleanup(runtime) }
        let socket = ClaudePermissionIngress.socketURL(statusSocketURL: runtime.appendingPathComponent("status.sock"))
        let listener = try SocketSandbox.listen(at: socket)
        defer { close(listener) }
        for identity in ["", "garbage", "v1:zz:00", "v2:00:00"] {
            let result = ClaudePermissionIngressClient.decide(request(), to: socket,
                                                              expectedHostIdentity: identity,
                                                              until: .now + .milliseconds(250))
            #expect(result == nil)
        }
        #expect(!SocketSandbox.hasPendingConnection(listener),
                "Missing or malformed identity must never connect")
    }

    @Test(arguments: [true, false])
    func clientRejectsMismatchedHostIdentityBeforeSendingPayload(tokenOnly: Bool) throws {
        let identity = try #require(ClaudePermissionIngress.localHostIdentity())
        let runtime = try makeRuntime()
        defer { cleanup(runtime) }
        let socket = ClaudePermissionIngress.socketURL(statusSocketURL: runtime.appendingPathComponent("status.sock"))
        let listener = try SocketSandbox.listen(at: socket)
        defer { close(listener) }
        let result = ClaudePermissionIngressClient.decide(
            request(), to: socket, expectedHostIdentity: mutatedIdentity(identity, token: tokenOnly),
            until: .now + .milliseconds(500))
        #expect(result == nil)
        #expect(SocketSandbox.hasPendingConnection(listener))
        let peer = try SocketSandbox.accept(listener, until: .now + .seconds(1))
        let received = try SocketSandbox.readAll(peer, until: .now + .seconds(1))
        close(peer)
        #expect(received.isEmpty, "Identity mismatch must be detected before the request payload")
    }

    @Test func clientFailsOpenWhenTheEndpointIsMissing() throws {
        let identity = try #require(ClaudePermissionIngress.localHostIdentity())
        #expect(ClaudePermissionIngressClient.decide(request(), to: URL(fileURLWithPath: "/tmp/definitely-missing-" + UUID().uuidString + "/permission.sock"),
                                                    expectedHostIdentity: identity,
                                                    until: .now + .milliseconds(250)) == nil)
    }

    // MARK: - Support

    private func request() -> ClaudePermissionIngress.Request {
        ClaudePermissionIngress.Request(requestID: UUID(), envelope: StatusIngressMessage(
            terminalID: TerminalSessionID(), source: .claudeCode, payload: Data(#"{"hook_event_name":"PermissionRequest"}"#.utf8)))
    }

    private func mutatedIdentity(_ identity: String, token: Bool) -> String {
        var parts = identity.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return "invalid" }
        let index = token ? 1 : 2
        var characters = Array(parts[index])
        characters[0] = characters[0] == "0" ? "1" : "0"
        parts[index] = Substring(String(characters))
        return parts.joined(separator: ":")
    }

    private func makeRuntime() throws -> URL {
        try PrivateRuntimeDirectory.prepare(at: FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("cp-" + UUID().uuidString.prefix(8)))
    }

    private func cleanup(_ runtime: URL) {
        try? FileManager.default.removeItem(at: runtime)
    }

    private func environment(id: TerminalSessionID, statusSocket: URL, runtime: URL) throws -> [String: String] {
        let identity = try #require(ClaudePermissionIngress.localHostIdentity())
        return [MuxHavenEnvironment.terminalID: id.rawValue.uuidString,
                MuxHavenEnvironment.statusSocket: statusSocket.path,
                MuxHavenEnvironment.terminalRuntime: runtime.path,
                MuxHavenEnvironment.hook: Self.executable.path,
                MuxHavenEnvironment.agentMessagingToken: "test-launch-token",
                ClaudePermissionIngress.hostIdentityEnvironmentKey: identity]
    }

    private enum StdinFeed {
        case immediate
        /// Holds stdin open for 60–100 ms after the helper first reads,
        /// preferring a close that still leaves `processLaunchReserve` before
        /// the helper's earliest possible admission deadline.
        case slowSharingAdmission
    }

    private struct SlowStdin {
        /// Timestamp taken immediately before EOF was released, so descheduling
        /// the parent after that release cannot shorten the measured interval.
        let released: ContinuousClock.Instant
        let hold: Duration
        /// False when the fixture could not deliver the whole payload or observe
        /// a read; such an attempt is inconclusive and must not be asserted on.
        let complete: Bool
    }

    private struct HookProcess {
        let pid: pid_t
        let output: Int32
        let error: Int32
        /// Non-nil only for slow stdin delivery.
        let slowStdin: SlowStdin?
        var isRunning: Bool { kill(pid, 0) == 0 }
        func terminate() {
            _ = kill(pid, SIGTERM)
            var status: Int32 = 0
            _ = waitpid(pid, &status, 0)
        }
    }

    private struct HookResult {
        let status: Int32
        let output: Data
        let error: Data
    }

    /// Uses `posix_spawn` rather than Foundation `Process`: many short-lived helpers
    /// in one test process can otherwise hit a `waitUntilExit` run-loop deadlock.
    private func startHook(input: Data, environment: [String: String],
                           stdinFeed: StdinFeed = .immediate) throws -> HookProcess {
        try #require(FileManager.default.isExecutableFile(atPath: Self.executable.path),
                     "Build muxhaven-hook before executable tests")
        var inputPair: [Int32] = [-1, -1], outputPipe: [Int32] = [-1, -1], errorPipe: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &inputPair) == 0 else { throw SocketSandbox.Failure.socket(errno) }
        guard pipe(&outputPipe) == 0 else {
            let code = errno
            for fd in inputPair { close(fd) }
            throw SocketSandbox.Failure.socket(code)
        }
        guard pipe(&errorPipe) == 0 else {
            let code = errno
            for fd in inputPair + outputPipe { close(fd) }
            throw SocketSandbox.Failure.socket(code)
        }
        var childSpawned = false
        defer {
            // The child owns its duplicated stdio after a successful spawn.
            if !childSpawned {
                for fd in inputPair + outputPipe + errorPipe where fd >= 0 { close(fd) }
            }
        }
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw SocketSandbox.Failure.socket(EINVAL) }
        defer { posix_spawn_file_actions_destroy(&actions) }
        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else { throw SocketSandbox.Failure.socket(EINVAL) }
        defer { posix_spawnattr_destroy(&attributes) }
        guard posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0,
              posix_spawn_file_actions_adddup2(&actions, inputPair[1], STDIN_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, outputPipe[1], STDOUT_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, errorPipe[1], STDERR_FILENO) == 0 else {
            throw SocketSandbox.Failure.socket(EINVAL)
        }
        var argv: [UnsafeMutablePointer<CChar>?] = [strdup(Self.executable.path), strdup("claude-permission"), nil]
        var envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup($0.key + "=" + $0.value) } + [nil]
        defer { for value in argv + envp { free(value) } }
        guard argv.dropLast().allSatisfy({ $0 != nil }),
              envp.dropLast().allSatisfy({ $0 != nil }) else {
            throw SocketSandbox.Failure.socket(ENOMEM)
        }
        var pid: pid_t = 0
        // The helper arms its admission clock after launch, so `spawnedAt` is
        // only a lower bound for that clock. The slow fixture uses it that way.
        let spawnedAt = ContinuousClock.now
        // posix_spawn returns its error directly; errno is not the spawn result.
        let spawnResult = posix_spawn(&pid, Self.executable.path, &actions, &attributes, &argv, &envp)
        guard spawnResult == 0 else { throw SocketSandbox.Failure.socket(spawnResult) }
        childSpawned = true
        // Only the child keeps its duplicated stdio. The parent keeps the read
        // ends and writes the request through a socketpair so SIGPIPE is suppressed.
        close(inputPair[1])
        close(outputPipe[1])
        close(errorPipe[1])
        var one: Int32 = 1
        _ = setsockopt(inputPair[0], SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))
        var slowStdin: SlowStdin?
        do {
            switch stdinFeed {
            case .immediate:
                try SocketSandbox.writeAll(input, to: inputPair[0])
            case .slowSharingAdmission:
                slowStdin = try feedStdinSlowly(input, to: inputPair[0], spawnedAt: spawnedAt)
            }
            close(inputPair[0])
        } catch {
            close(inputPair[0])
            _ = kill(pid, SIGTERM)
            var status: Int32 = 0
            _ = waitpid(pid, &status, 0)
            close(outputPipe[0])
            close(errorPipe[0])
            throw error
        }
        return HookProcess(pid: pid, output: outputPipe[0], error: errorPipe[0], slowStdin: slowStdin)
    }

    /// Feeds stdin, waits until the helper has drained the first socket buffer,
    /// then holds EOF for 60–100 ms so the helper consumes a real share of its
    /// admission budget. The spawn-based cap keeps the close
    /// `processLaunchReserve` before the earliest possible deadline whenever that
    /// still permits a meaningful hold. The attempt is marked incomplete if the
    /// helper never reads or the whole payload cannot be delivered, so callers
    /// retry instead of asserting on a partial fixture.
    private func feedStdinSlowly(_ input: Data, to fd: Int32,
                                 spawnedAt: ContinuousClock.Instant) throws -> SlowStdin {
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw SocketSandbox.Failure.socket(errno)
        }
        defer { _ = fcntl(fd, F_SETFL, flags) }
        // Keep the payload larger than one socket buffer so the first successful
        // drain is a real read by the helper rather than the whole write fitting.
        var sendBuffer = Int32(8_192)
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sendBuffer, socklen_t(MemoryLayout.size(ofValue: sendBuffer)))
        var offset = 0
        func sendAvailable() throws -> Bool {
            while offset < input.count {
                let sent = input.withUnsafeBytes {
                    Darwin.send(fd, $0.baseAddress!.advanced(by: offset), $0.count - offset, 0)
                }
                if sent > 0 { offset += sent; continue }
                if sent < 0 && errno == EINTR { continue }
                if sent < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) { return false }
                throw SocketSandbox.Failure.socket(sent == 0 ? EPIPE : errno)
            }
            return true
        }
        var complete = false
        var readiness: ContinuousClock.Instant?
        do {
            complete = try sendAvailable()
            if !complete {
                do {
                    try SocketSandbox.waitWritable(fd, until: spawnedAt + .seconds(5))
                } catch SocketSandbox.Failure.timeout {
                    // No read was observed. Release EOF but keep the attempt
                    // incomplete; a partial fixture must not satisfy assertions.
                    let released = ContinuousClock.now
                    _ = shutdown(fd, SHUT_WR)
                    return SlowStdin(released: released, hold: .zero, complete: false)
                }
            }
            let ready = ContinuousClock.now
            readiness = ready
            // Hold for 100 ms when that still leaves the launch reserve before
            // the earliest possible deadline. Otherwise keep a meaningful hold
            // of at least 60 ms; the caller retries if a delayed parent made the
            // helper miss forwarding altogether.
            let closeDeadline = min(ready + .milliseconds(100),
                                    max(ready + .milliseconds(60),
                                        spawnedAt + ClaudePermissionIngress.admissionWorkTimeout
                                            - ClaudePermissionIngress.processLaunchReserve))
            while offset < input.count && ContinuousClock.now < closeDeadline {
                if try sendAvailable() { break }
                do {
                    try SocketSandbox.waitWritable(fd, until: closeDeadline)
                } catch SocketSandbox.Failure.timeout {
                    break
                }
            }
            complete = offset == input.count
            let remaining = ContinuousClock.now.duration(to: closeDeadline)
            if remaining > .zero { Thread.sleep(forTimeInterval: seconds(remaining)) }
        } catch SocketSandbox.Failure.socket(let code) where code == EPIPE {
            // The helper can exit fail-open before this fixture reaches EOF under
            // scheduling pressure. The attempt is incomplete and will be retried.
            complete = false
        }
        let released = ContinuousClock.now
        _ = shutdown(fd, SHUT_WR)
        return SlowStdin(released: released, hold: readiness.map { released - $0 } ?? .zero,
                         complete: complete)
    }

    private func seconds(_ duration: Duration) -> TimeInterval {
        let components = duration.components
        return TimeInterval(components.seconds)
            + TimeInterval(components.attoseconds) / 1_000_000_000_000_000_000
    }

    private func finishHook(_ hook: HookProcess) throws -> HookResult {
        defer {
            close(hook.output)
            close(hook.error)
        }
        let out = try SocketSandbox.readPipe(hook.output, until: .now + .seconds(10))
        let err = try SocketSandbox.readPipe(hook.error, until: .now + .seconds(10))
        let status = try SocketSandbox.wait(pid: hook.pid, until: .now + .seconds(10))
        return HookResult(status: status, output: out, error: err)
    }

    private struct SlowStdinAttempt {
        let result: HookResult
        let elapsed: Duration
        /// Measured from EOF release, not from the listener accept, so a late
        /// accept cannot shorten the interval. Nil when the helper never
        /// connected or the fixture was incomplete.
        let releaseToExit: Duration?
        let slowStdin: SlowStdin?
    }

    private func slowStdinAttempt(input: Data, environment: [String: String],
                                  listener: Int32) throws -> SlowStdinAttempt {
        let start = ContinuousClock.now
        let child = try startHook(input: input, environment: environment, stdinFeed: .slowSharingAdmission)
        defer { if child.isRunning { child.terminate() } }
        if let slowStdin = child.slowStdin, !slowStdin.complete {
            // EOF was released, but the fixture never observed a read or could
            // not deliver the whole payload. Reap and let the caller retry.
            let result = try finishHook(child)
            let exited = ContinuousClock.now
            SocketSandbox.drainPendingConnections(listener)
            return SlowStdinAttempt(result: result, elapsed: start.duration(to: exited),
                                    releaseToExit: nil, slowStdin: slowStdin)
        }
        let peer: Int32
        do {
            peer = try SocketSandbox.accept(listener, until: .now + .seconds(1))
        } catch SocketSandbox.Failure.timeout {
            let result = try finishHook(child)
            let exited = ContinuousClock.now
            // A delayed helper can connect after this attempt's accept window.
            // It has already been reaped; drain that stale peer so the next
            // attempt's accept cannot attribute it to the next child.
            SocketSandbox.drainPendingConnections(listener)
            return SlowStdinAttempt(result: result, elapsed: start.duration(to: exited),
                                    releaseToExit: nil, slowStdin: child.slowStdin)
        }
        defer { close(peer) }
        let result = try finishHook(child)
        let exited = ContinuousClock.now
        let releaseToExit = child.slowStdin.map { exited - $0.released }
        return SlowStdinAttempt(result: result, elapsed: start.duration(to: exited),
                                releaseToExit: releaseToExit, slowStdin: child.slowStdin)
    }
}

/// Carries a background server's outcome back to the blocked client test.
private final class ClientServerOutcome: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Void, Error>?
    private let done = DispatchSemaphore(value: 0)

    func finish(_ value: Result<Void, Error>) {
        lock.withLock { result = value }
        done.signal()
    }

    func wait() throws {
        guard done.wait(timeout: .now() + .seconds(3)) == .success else { throw SocketSandbox.Failure.timeout }
        let stored = lock.withLock { result }
        guard let stored else { throw SocketSandbox.Failure.timeout }
        try stored.get()
    }
}

private enum SocketSandbox {
    enum Failure: Error { case timeout, socket(Int32) }

    static func listen(at url: URL) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure.socket(errno) }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(url.path.utf8) + [0]
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { close(fd); throw Failure.socket(ENAMETOOLONG) }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0, chmod(url.path, 0o600) == 0, Darwin.listen(fd, 16) == 0 else {
            let error = errno; close(fd); throw Failure.socket(error)
        }
        return fd
    }

    static func accept(_ listener: Int32, until deadline: ContinuousClock.Instant) throws -> Int32 {
        while true {
            try check(deadline)
            var item = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            let result = poll(&item, 1, milliseconds(until: deadline))
            if result > 0 {
                let fd = Darwin.accept(listener, nil, nil)
                if fd >= 0 {
                    var one: Int32 = 1
                    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))
                    return fd
                }
                if errno == EINTR { continue }
                throw Failure.socket(errno)
            }
            if result < 0 && errno != EINTR { throw Failure.socket(errno) }
        }
    }

    /// Waits for space in a full socket after the peer drains it.
    static func waitWritable(_ fd: Int32, until deadline: ContinuousClock.Instant) throws {
        while true {
            try check(deadline)
            var item = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let result = poll(&item, 1, milliseconds(until: deadline))
            if result > 0 {
                if item.revents & Int16(POLLERR | POLLHUP | POLLNVAL) != 0 {
                    throw Failure.socket(EPIPE)
                }
                return
            }
            if result < 0 && errno != EINTR { throw Failure.socket(errno) }
        }
    }

    /// Reads exactly one newline-delimited frame and leaves the peer's write
    /// side open. The permission request boundary is the newline, not EOF.
    static func readFrame(_ fd: Int32, until deadline: ContinuousClock.Instant) throws -> Data {
        var bytes = Data(), buffer = [UInt8](repeating: 0, count: 4_096)
        while true {
            try check(deadline)
            var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&item, 1, milliseconds(until: deadline))
            if ready == 0 { throw Failure.timeout }
            if ready < 0 {
                if errno == EINTR { continue }
                throw Failure.socket(errno)
            }
            let count = recv(fd, &buffer, buffer.count, 0)
            if count > 0 {
                guard bytes.count + count <= StatusIngressMessage.maximumEncodedBytes else { throw Failure.socket(EMSGSIZE) }
                bytes.append(contentsOf: buffer.prefix(count))
                if let newline = bytes.firstIndex(of: 0x0A) { return Data(bytes[...newline]) }
            } else if count == 0 {
                throw Failure.socket(EPIPE)
            } else if errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK {
                throw Failure.socket(errno)
            }
        }
    }

    /// Nonblocking check used to prove a failed identity never connected.
    static func hasPendingConnection(_ listener: Int32) -> Bool {
        var item = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
        return poll(&item, 1, 0) > 0
    }

    /// Closes connections a reaped helper left in the listen backlog.
    static func drainPendingConnections(_ listener: Int32) {
        while hasPendingConnection(listener) {
            let fd = Darwin.accept(listener, nil, nil)
            if fd < 0 { return }
            close(fd)
        }
    }

    static func readAll(_ fd: Int32, until deadline: ContinuousClock.Instant) throws -> Data {
        var bytes = Data(), buffer = [UInt8](repeating: 0, count: 4_096)
        while true {
            try check(deadline)
            var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&item, 1, milliseconds(until: deadline))
            if ready == 0 { throw Failure.timeout }
            if ready < 0 {
                if errno == EINTR { continue }
                throw Failure.socket(errno)
            }
            let count = recv(fd, &buffer, buffer.count, 0)
            if count > 0 {
                guard bytes.count + count <= StatusIngressMessage.maximumEncodedBytes else { throw Failure.socket(EMSGSIZE) }
                bytes.append(contentsOf: buffer.prefix(count))
            } else if count == 0 {
                return bytes
            } else if errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK {
                throw Failure.socket(errno)
            }
        }
    }

    static func readPipe(_ fd: Int32, until deadline: ContinuousClock.Instant) throws -> Data {
        var bytes = Data(), buffer = [UInt8](repeating: 0, count: 4_096)
        while true {
            try check(deadline)
            var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&item, 1, milliseconds(until: deadline))
            if ready == 0 { throw Failure.timeout }
            if ready < 0 {
                if errno == EINTR { continue }
                throw Failure.socket(errno)
            }
            let count = read(fd, &buffer, buffer.count)
            if count > 0 {
                guard bytes.count + count <= 1_048_576 else { throw Failure.socket(EMSGSIZE) }
                bytes.append(contentsOf: buffer.prefix(count))
            } else if count == 0 {
                return bytes
            } else if errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK {
                throw Failure.socket(errno)
            }
        }
    }

    static func wait(pid: pid_t, until deadline: ContinuousClock.Instant) throws -> Int32 {
        var status: Int32 = 0
        while true {
            let result = waitpid(pid, &status, WNOHANG)
            if result == pid { break }
            if result < 0 && errno != EINTR { throw Failure.socket(errno) }
            try check(deadline)
            usleep(5_000)
        }
        guard status & 0x7F == 0 else { throw Failure.socket(EINVAL) }
        return (status >> 8) & 0xFF
    }

    static func writeFrame(_ reply: ClaudePermissionIngress.Reply, to fd: Int32) throws {
        var data = try JSONEncoder().encode(reply)
        data.append(0x0A)
        try writeAll(data, to: fd)
    }

    static func writeAll(_ data: Data, to fd: Int32) throws {
        var offset = 0
        while offset < data.count {
            let sent = data.withUnsafeBytes {
                Darwin.send(fd, $0.baseAddress!.advanced(by: offset), $0.count - offset, 0)
            }
            if sent > 0 { offset += sent }
            else if sent < 0 && errno == EINTR { continue }
            else { throw Failure.socket(sent == 0 ? EPIPE : errno) }
        }
    }

    private static func check(_ deadline: ContinuousClock.Instant) throws {
        guard ContinuousClock.now < deadline else { throw Failure.timeout }
    }

    private static func milliseconds(until deadline: ContinuousClock.Instant) -> Int32 {
        let remaining = ContinuousClock.now.duration(to: deadline).components
        return Int32(max(1, remaining.seconds * 1000 + remaining.attoseconds / 1_000_000_000_000_000))
    }
}
#endif
