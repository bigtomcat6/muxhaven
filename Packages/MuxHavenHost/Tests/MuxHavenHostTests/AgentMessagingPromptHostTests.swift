#if canImport(Darwin)
import Darwin
import Foundation
import MuxHavenCore
import MuxHavenIngress
@testable import MuxHavenHost
import Testing

/// End-to-end Host policy for peer answers to Claude pending requests. The
/// fixture uses a dedicated managed-Claude launch and the real built hook, but
/// no user configuration, terminal or provider account.
@Suite(.serialized)
struct AgentMessagingPromptHostTests {
    private let sessionA = HarnessSessionID("00000000-0000-4000-8000-0000000000a1")
    private let sessionB = HarnessSessionID("00000000-0000-4000-8000-0000000000b2")

    @Test func operatorPolicyIsLaunchScopedAndDefaultOff() {
        #expect(!AgentMessagingOperatorPolicy.peerAnswersEnabled(environment: [:]))
        #expect(!AgentMessagingOperatorPolicy.peerAnswersEnabled(
            environment: [AgentMessagingOperatorPolicy.peerAnswersEnvironmentKey: "0"]))
        #expect(!AgentMessagingOperatorPolicy.peerAnswersEnabled(
            environment: [AgentMessagingOperatorPolicy.peerAnswersEnvironmentKey: "true"]))
        #expect(AgentMessagingOperatorPolicy.peerAnswersEnabled(
            environment: [AgentMessagingOperatorPolicy.peerAnswersEnvironmentKey: "1"]))
        #expect(HostConfiguration().agentMessagingPeerAnswers == false)
        #expect(HostConfiguration(agentMessaging: true).agentMessagingPeerAnswers == false)

        // Consuming the opt-in always strips the key, including a disabled or
        // malformed value, so a child PTY or nested Host cannot inherit it.
        for (value, enabled) in [("1", true), ("0", false), ("true", false)] {
            var environment = [
                AgentMessagingOperatorPolicy.peerAnswersEnvironmentKey: value,
                "KEEP": "yes",
            ]
            #expect(AgentMessagingOperatorPolicy.consumePeerAnswers(
                environment: &environment) == enabled)
            #expect(environment[AgentMessagingOperatorPolicy.peerAnswersEnvironmentKey] == nil)
            #expect(environment["KEEP"] == "yes")
        }
        var absent = ["KEEP": "yes"]
        #expect(!AgentMessagingOperatorPolicy.consumePeerAnswers(environment: &absent))
        #expect(absent[AgentMessagingOperatorPolicy.peerAnswersEnvironmentKey] == nil)

        // A saved/shared launch environment can never re-enable the policy or
        // leak the key into a child.
        let key = AgentMessagingOperatorPolicy.peerAnswersEnvironmentKey
        let saved = ["KEEP": "yes", key: "1"]
        var spec = TerminalLaunchSpec.loginShell(workingDirectory: "/tmp")
        spec.environment = saved
        let merged = HarnessLaunchEnvironment.make(spec, base: [key: "1", "BASE": "yes"])
        #expect(merged[key] == nil)
        #expect(merged["BASE"] == "yes")
        #expect(merged["KEEP"] == "yes")
        let conversation = HarnessLaunchEnvironment.conversation(
            base: [key: "1", "BASE": "yes"], saved: saved, configuration: nil)
        #expect(conversation[key] == nil)
        #expect(conversation["BASE"] == "yes")
        #expect(conversation["KEEP"] == "yes")
    }

    @Test func guiOnlyPermissionProjectsHumanOnlyWithoutAnActionableID() async throws {
        let fixture = try await Fixture(peerAnswers: true)
        do {
            try fixture.sendStatus(fixture.sessionA, "SessionStart", ["source": "startup"])
            try fixture.sendStatus(fixture.sessionA, "UserPromptSubmit",
                                   ["prompt": "Work", "prompt_id": "p1"])
            try await fixture.waitForClaudeWorking()

            // A live Mac watch admits the ordinary #111 permission path. It is
            // not peer-answerable, so the catalogue must still show the waiting
            // type without leaking or minting an actionable ID.
            let watch = ClaudePermissionWatch(terminal: fixture.claude.id,
                                              attachment: UUID())
            let updates = await fixture.host.watchClaudePermission(watch)
            #expect(watch.activate())
            let pair = try fixture.connectPermission()
            defer { close(pair) }
            let requestID = UUID()
            try fixture.writePermission(to: pair, requestID: requestID, promptID: "p1",
                                        tool: "Bash", input: ["command": "ls", "description": "list"])
            #expect(try fixture.readFrame(pair, until: .now + .seconds(2)).kind == .accepted)

            let pending = try #require(try await fixture.waitForHumanOnlyPending())
            #expect(pending == .humanOnlyPermission)
            #expect(pending.requestID == nil)
            #expect(pending.humanOnly)
            #expect(pending.questions.isEmpty)
            #expect(!String(describing: pending).contains("ls"))
            #expect(!String(describing: pending).contains(requestID.uuidString))
            #expect((await fixture.list()).first?.pending == .humanOnlyPermission)

            // No ledger means no peer redemption path, even for the exact ID
            // a test happens to know.
            let refused = await fixture.answer(requestID: requestID.uuidString,
                                               answer: .deny)
            #expect(refused.receipt?.outcome == .refused)
            #expect(refused.receipt?.explanation
                    == AgentMessagingReceiptText.refusal(.answerHumanOnly))
            watch.cancel()
            await fixture.host.removePermissionWatcher(watch)
            withExtendedLifetime(updates) {}
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func disabledPolicyLeavesQuestionsToTheHumanAndRefusesAnswers() async throws {
        let fixture = try await Fixture(peerAnswers: false)
        do {
            try fixture.sendStatus(fixture.sessionA, "SessionStart", ["source": "startup"])
            try fixture.sendStatus(fixture.sessionA, "UserPromptSubmit",
                                   ["prompt": "Work", "prompt_id": "p1"])
            try await fixture.waitForClaudeWorking()
            let pair = try fixture.connectPermission()
            defer { close(pair) }
            let requestID = UUID()
            try fixture.writeQuestion(to: pair, requestID: requestID, promptID: "p1",
                                      credential: fixture.claudeToken)
            // No ACK: the helper falls back to Claude's genuine TUI confirmation.
            #expect(try fixture.readFrame(pair, until: .now + .seconds(2)).kind == .unavailable)
            await fixture.waitForNoPending()
            let refused = await fixture.answer(requestID: requestID.uuidString,
                                               answer: .allowOnce)
            #expect(refused.receipt?.outcome == .refused)
            #expect(refused.receipt?.explanation
                    == AgentMessagingReceiptText.refusal(.answerDisabled))
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func peerOnlyQuestionAndSafePermissionRequireTheExactLaunchCredential() async throws {
        let fixture = try await Fixture(peerAnswers: true)
        do {
            try fixture.sendStatus(fixture.sessionA, "SessionStart", ["source": "startup"])
            try fixture.sendStatus(fixture.sessionA, "UserPromptSubmit",
                                   ["prompt": "Work", "prompt_id": "p1"])
            try await fixture.waitForClaudeWorking()

            // A real helper launch credential admits the peer wait.
            let legitimate = try fixture.connectPermission()
            let legitimateID = UUID()
            try fixture.writeQuestion(to: legitimate, requestID: legitimateID, promptID: "p1",
                                      credential: fixture.claudeToken)
            #expect(try fixture.readFrame(legitimate, until: .now + .seconds(2)).kind == .accepted)
            #expect(try await fixture.waitForPending(.question)?.requestID
                    == legitimateID.uuidString)

            // A same-UID process that knows the socket, terminal ID and prompt
            // but not the launch credential is silent and cannot replace the
            // router's live waiter.
            for credential in [nil, fixture.senderToken] {
                let spoof = try fixture.connectPermission()
                defer { close(spoof) }
                try fixture.writeQuestion(to: spoof, requestID: UUID(), promptID: "p1",
                                          credential: credential)
                #expect(try fixture.readFrame(spoof, until: .now + .seconds(2)).kind
                        == .unavailable)
            }
            #expect((await fixture.list()).first?.pending?.requestID
                    == legitimateID.uuidString)

            let answers = try #require(AgentMessagingQuestionAnswers(fields: [
                "0": .text("Blue"), "1": .choices(["Small"]),
            ]))
            #expect((await fixture.answer(requestID: legitimateID.uuidString,
                                          answer: .question(answers))).receipt?.outcome
                    == .submitted)
            #expect(try fixture.readFrame(legitimate, until: .now + .seconds(2)).kind == .allow)
            close(legitimate)

            // The same rule applies to a peer-only safe permission.
            try fixture.sendStatus(fixture.sessionA, "UserPromptSubmit",
                                   ["prompt": "Again", "prompt_id": "p2"])
            try await fixture.waitForClaudeWorking()
            for credential in [nil, fixture.senderToken] {
                let spoof = try fixture.connectPermission()
                defer { close(spoof) }
                try fixture.writePermission(to: spoof, requestID: UUID(), promptID: "p2",
                                            tool: "Bash", input: ["command": "pwd"],
                                            credential: credential)
                #expect(try fixture.readFrame(spoof, until: .now + .seconds(2)).kind
                        == .unavailable)
            }
            #expect((await fixture.list()).first?.pending == nil)

            let safe = try fixture.connectPermission()
            defer { close(safe) }
            let safeID = UUID()
            try fixture.writePermission(to: safe, requestID: safeID, promptID: "p2",
                                        tool: "Bash", input: ["command": "pwd"],
                                        credential: fixture.claudeToken)
            #expect(try fixture.readFrame(safe, until: .now + .seconds(2)).kind == .accepted)
            let pending = try #require(try await fixture.waitForPending(.permission))
            #expect(pending.requestID == safeID.uuidString)
            #expect((await fixture.answer(requestID: safeID.uuidString,
                                          answer: .deny)).receipt?.outcome == .submitted)
            #expect(try fixture.readFrame(safe, until: .now + .seconds(2)).kind == .deny)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func questionIsListedQueuesMessagesAndAnswersOnceWithOriginalQuestions() async throws {
        let fixture = try await Fixture(peerAnswers: true)
        do {
            try fixture.sendStatus(fixture.sessionA, "SessionStart", ["source": "startup"])
            try fixture.sendStatus(fixture.sessionA, "UserPromptSubmit",
                                   ["prompt": "Work", "prompt_id": "p1"])
            try await fixture.waitForClaudeWorking()

            let pair = try fixture.connectPermission()
            defer { close(pair) }
            let requestID = UUID()
            try fixture.writeQuestion(to: pair, requestID: requestID, promptID: "p1",
                                      credential: fixture.claudeToken)
            #expect(try fixture.readFrame(pair, until: .now + .seconds(2)).kind == .accepted)

            let pending = try #require(try await fixture.waitForPending(.question))
            #expect(pending.requestID == requestID.uuidString)
            #expect(pending.questions.map(\.question) == ["Which color?", "Which sizes?"])
            #expect(pending.questions.map(\.multiSelect) == [false, true])
            #expect(pending.questions[0].options.map(\.label) == ["Red", "Blue"])
            #expect(pending.questions[1].options.map(\.label) == ["Small", "Large"])
            #expect(pending.questions.allSatisfy { $0.custom })

            // A pending wait is queueable, but the receipt is not delivery.
            let queued = await fixture.send("message while pending")
            #expect(queued.receipt?.outcome == .queued)
            #expect(queued.receipt?.explanation == AgentMessagingReceiptText.queuedClaudePending)

            let answers = try #require(AgentMessagingQuestionAnswers(fields: [
                "0": .text("Blue"),
                "1": .choices(["Small", "Large"]),
            ]))
            let submitted = await fixture.answer(requestID: try #require(pending.requestID),
                                                 answer: .question(answers))
            #expect(submitted.receipt?.outcome == .submitted)
            #expect(submitted.receipt?.explanation == AgentMessagingReceiptText.submittedClaudeAnswer)

            let verdict = try fixture.readFrame(pair, until: .now + .seconds(2))
            #expect(verdict.kind == .allow)
            #expect(verdict.questionAnswers?.answers == ["Blue", "Small, Large"])
            #expect(verdict.questionAnswers?.questions.map(\.question)
                    == ["Which color?", "Which sizes?"])
            #expect(verdict.questionAnswers?.questions[1].multiSelect == true)

            // The same one-shot helper attempt cannot be redeemed twice, and the
            // Host must not invent a second verdict.
            let duplicate = await fixture.answer(requestID: try #require(pending.requestID),
                                                 answer: .question(answers))
            #expect(duplicate.receipt?.outcome == .refused)
            #expect(duplicate.receipt?.explanation
                    == AgentMessagingReceiptText.refusal(.answerNotPending))

            // The queued message survives the wait and is delivered by the next
            // eligible Stop with the exact #114 one-shot guard.
            let stop = try fixture.stopContinuation(session: fixture.sessionA,
                                                    promptID: "p1", credential: fixture.claudeToken)
            #expect(stop.kind == .stop)
            #expect(stop.continuation?.reason.contains("message while pending") == true)
            #expect(try fixture.stopContinuation(session: fixture.sessionA,
                                                 promptID: "p1", credential: fixture.claudeToken).kind
                    == .unavailable)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func onlyTheExactSafePermissionsAreAnswerable() async throws {
        let fixture = try await Fixture(peerAnswers: true)
        do {
            try fixture.sendStatus(fixture.sessionA, "SessionStart", ["source": "startup"])
            try fixture.sendStatus(fixture.sessionA, "UserPromptSubmit",
                                   ["prompt": "Work", "prompt_id": "p1"])
            try await fixture.waitForClaudeWorking()

            let safe = try fixture.connectPermission()
            defer { close(safe) }
            let safeID = UUID()
            try fixture.writePermission(to: safe, requestID: safeID, promptID: "p1",
                                        tool: "Bash", input: [
                                            "command": "pwd",
                                            "description": "print working directory",
                                        ], credential: fixture.claudeToken)
            #expect(try fixture.readFrame(safe, until: .now + .seconds(2)).kind == .accepted)
            let pending = try #require(try await fixture.waitForPending(.permission))
            #expect(pending.requestID == safeID.uuidString)
            #expect(pending.questions.isEmpty)
            #expect(!String(describing: pending).contains("print working directory"))
            let submitted = await fixture.answer(requestID: try #require(pending.requestID),
                                                 answer: .allowOnce)
            #expect(submitted.receipt?.outcome == .submitted)
            #expect(try fixture.readFrame(safe, until: .now + .seconds(2)).kind == .allow)

            // Deny is also allowed for the exact safe literal.
            try fixture.sendStatus(fixture.sessionA, "UserPromptSubmit",
                                   ["prompt": "Again", "prompt_id": "p2"])
            try await fixture.waitForClaudeWorking()
            let deny = try fixture.connectPermission()
            defer { close(deny) }
            let denyID = UUID()
            try fixture.writePermission(to: deny, requestID: denyID, promptID: "p2",
                                        tool: "Bash", input: ["command": "git status --short"],
                                        credential: fixture.claudeToken)
            #expect(try fixture.readFrame(deny, until: .now + .seconds(2)).kind == .accepted)
            let denyPending = try #require(try await fixture.waitForPending(.permission))
            let denied = await fixture.answer(requestID: try #require(denyPending.requestID),
                                              answer: .deny)
            #expect(denied.receipt?.outcome == .submitted)
            #expect(try fixture.readFrame(deny, until: .now + .seconds(2)).kind == .deny)

            // Any other Bash command is never ACKed for the peer and never gets
            // an actionable request ID.
            try fixture.sendStatus(fixture.sessionA, "UserPromptSubmit",
                                   ["prompt": "Third", "prompt_id": "p3"])
            try await fixture.waitForClaudeWorking()
            let unsafe = try fixture.connectPermission()
            defer { close(unsafe) }
            let unsafeID = UUID()
            try fixture.writePermission(to: unsafe, requestID: unsafeID, promptID: "p3",
                                        tool: "Bash", input: ["command": "ls"],
                                        credential: fixture.claudeToken)
            #expect(try fixture.readFrame(unsafe, until: .now + .seconds(2)).kind == .unavailable)
            await fixture.waitForNoPending()
            #expect((await fixture.list()).first?.pending == nil)

            // Read /dev/null without a range is safe; a range is not.
            try fixture.sendStatus(fixture.sessionA, "UserPromptSubmit",
                                   ["prompt": "Fourth", "prompt_id": "p4"])
            try await fixture.waitForClaudeWorking()
            let read = try fixture.connectPermission()
            defer { close(read) }
            let readID = UUID()
            try fixture.writePermission(to: read, requestID: readID, promptID: "p4",
                                        tool: "Read", input: ["file_path": "/dev/null"],
                                        credential: fixture.claudeToken)
            #expect(try fixture.readFrame(read, until: .now + .seconds(2)).kind == .accepted)
            let readPending = try #require(try await fixture.waitForPending(.permission))
            #expect(readPending.requestID == readID.uuidString)
            #expect((await fixture.answer(requestID: try #require(readPending.requestID),
                                          answer: .allowOnce)).receipt?.outcome == .submitted)
            #expect(try fixture.readFrame(read, until: .now + .seconds(2)).kind == .allow)

            try fixture.sendStatus(fixture.sessionA, "UserPromptSubmit",
                                   ["prompt": "Fifth", "prompt_id": "p5"])
            try await fixture.waitForClaudeWorking()
            let ranged = try fixture.connectPermission()
            defer { close(ranged) }
            try fixture.writePermission(to: ranged, requestID: UUID(), promptID: "p5",
                                        tool: "Read", input: [
                                            "file_path": "/dev/null", "offset": 0, "limit": 1,
                                        ], credential: fixture.claudeToken)
            #expect(try fixture.readFrame(ranged, until: .now + .seconds(2)).kind == .unavailable)
            await fixture.waitForNoPending()
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func selfWrongAndStaleAnswersAreRefusedWithoutReplay() async throws {
        let fixture = try await Fixture(peerAnswers: true)
        do {
            try fixture.sendStatus(fixture.sessionA, "SessionStart", ["source": "startup"])
            try fixture.sendStatus(fixture.sessionA, "UserPromptSubmit",
                                   ["prompt": "Work", "prompt_id": "p1"])
            try await fixture.waitForClaudeWorking()

            let selfAnswer = await fixture.answer(requestID: UUID().uuidString, answer: .allowOnce,
                                                  target: fixture.sender.peerName)
            #expect(selfAnswer.receipt?.outcome == .refused)
            #expect(selfAnswer.receipt?.explanation
                    == AgentMessagingReceiptText.refusal(.selfTarget))

            let pair = try fixture.connectPermission()
            defer { close(pair) }
            let requestID = UUID()
            try fixture.writeQuestion(to: pair, requestID: requestID, promptID: "p1",
                                      credential: fixture.claudeToken)
            #expect(try fixture.readFrame(pair, until: .now + .seconds(2)).kind == .accepted)
            let pending = try #require(try await fixture.waitForPending(.question))

            // A wrong exact ID never redeems the one current waiter.
            #expect((await fixture.answer(requestID: UUID().uuidString,
                                          answer: .question(try #require(
                                            AgentMessagingQuestionAnswers(fields: [
                                                "0": .text("Blue"), "1": .choices(["Small"]),
                                            ]))))).receipt?.outcome == .refused)
            // A permission answer cannot redeem a question.
            #expect((await fixture.answer(requestID: try #require(pending.requestID),
                                          answer: .allowOnce)).receipt?.outcome == .refused)

            // The next prompt invalidates the pending request. The helper is
            // released, and a late answer is unavailable rather than retried.
            try fixture.sendStatus(fixture.sessionA, "UserPromptSubmit",
                                   ["prompt": "Next", "prompt_id": "p2"])
            try await fixture.waitForNoPending()
            // The superseded helper is released with its exact stored attempt
            // instead of lingering for the full human wait.
            #expect(try fixture.readFrame(pair, until: .now + .seconds(2)).kind == .unavailable)
            let stale = await fixture.answer(requestID: try #require(pending.requestID),
                                             answer: .question(try #require(
                                                AgentMessagingQuestionAnswers(fields: [
                                                    "0": .text("Blue"), "1": .choices(["Small"]),
                                                ]))))
            #expect(stale.receipt?.outcome == .refused)
            #expect(stale.receipt?.explanation == AgentMessagingReceiptText.refusal(.answerNotPending))
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func peerOnlyHelperCloseRetiresTheExactRouterWait() async throws {
        let fixture = try await Fixture(peerAnswers: true)
        do {
            try fixture.sendStatus(fixture.sessionA, "SessionStart", ["source": "startup"])
            try fixture.sendStatus(fixture.sessionA, "UserPromptSubmit",
                                   ["prompt": "Work", "prompt_id": "p1"])
            try await fixture.waitForClaudeWorking()

            let pair = try fixture.connectPermission()
            let requestID = UUID()
            try fixture.writeQuestion(to: pair, requestID: requestID, promptID: "p1",
                                      credential: fixture.claudeToken)
            #expect(try fixture.readFrame(pair, until: .now + .seconds(2)).kind == .accepted)
            _ = try #require(try await fixture.waitForPending(.question))
            close(pair)
            await fixture.waitForNoPending()
            let late = await fixture.answer(requestID: requestID.uuidString,
                                            answer: .question(try #require(
                                                AgentMessagingQuestionAnswers(fields: [
                                                    "0": .text("Blue"), "1": .choices(["Small"]),
                                                ]))))
            #expect(late.receipt?.outcome == .refused)
            #expect(late.receipt?.explanation
                    == AgentMessagingReceiptText.refusal(.answerExpired))

            // The router wait is gone, so the next prompt's question can be
            // admitted instead of being blocked by a dead helper.
            try fixture.sendStatus(fixture.sessionA, "UserPromptSubmit",
                                   ["prompt": "Next", "prompt_id": "p2"])
            try await fixture.waitForClaudeWorking()
            let next = try fixture.connectPermission()
            let nextID = UUID()
            try fixture.writeQuestion(to: next, requestID: nextID, promptID: "p2",
                                      credential: fixture.claudeToken)
            #expect(try fixture.readFrame(next, until: .now + .seconds(2)).kind == .accepted)
            #expect(try await fixture.waitForPending(.question)?.requestID == nextID.uuidString)
            close(next)
            await fixture.waitForNoPending()
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func resolvingStopBeforeStatusRetiresTheWaitAndDeliversOneQueuedItem() async throws {
        let fixture = try await Fixture(peerAnswers: true)
        do {
            try fixture.sendStatus(fixture.sessionA, "SessionStart", ["source": "startup"])
            try fixture.sendStatus(fixture.sessionA, "UserPromptSubmit",
                                   ["prompt": "Work", "prompt_id": "p1"])
            try await fixture.waitForClaudeWorking()

            let wait = try fixture.connectPermission()
            let requestID = UUID()
            try fixture.writeQuestion(to: wait, requestID: requestID, promptID: "p1",
                                      credential: fixture.claudeToken)
            #expect(try fixture.readFrame(wait, until: .now + .seconds(2)).kind == .accepted)
            _ = try #require(try await fixture.waitForPending(.question))
            #expect(await fixture.send("queued before the resolving Stop").receipt?.outcome
                    == .queued)

            // The Stop continuation wins the socket order. It must reconcile
            // the exact current wait once and still drain the queue.
            let stop = try fixture.stopContinuation(session: fixture.sessionA,
                                                    promptID: "p1",
                                                    credential: fixture.claudeToken)
            #expect(stop.kind == .stop)
            #expect(stop.continuation?.reason.contains("queued before the resolving Stop") == true)
            #expect(try fixture.readFrame(wait, until: .now + .seconds(2)).kind == .unavailable)
            close(wait)
            await fixture.waitForNoPending()
            #expect(try fixture.stopContinuation(session: fixture.sessionA, promptID: "p1",
                                                 credential: fixture.claudeToken).kind
                    == .unavailable)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func resolvingStopAfterStatusRetiresTheWaitAndDeliversOneQueuedItem() async throws {
        let fixture = try await Fixture(peerAnswers: true)
        do {
            try fixture.sendStatus(fixture.sessionA, "SessionStart", ["source": "startup"])
            try fixture.sendStatus(fixture.sessionA, "UserPromptSubmit",
                                   ["prompt": "Work", "prompt_id": "p1"])
            try await fixture.waitForClaudeWorking()

            let wait = try fixture.connectPermission()
            let requestID = UUID()
            try fixture.writeQuestion(to: wait, requestID: requestID, promptID: "p1",
                                      credential: fixture.claudeToken)
            #expect(try fixture.readFrame(wait, until: .now + .seconds(2)).kind == .accepted)
            _ = try #require(try await fixture.waitForPending(.question))
            #expect(await fixture.send("queued before the status Stop").receipt?.outcome
                    == .queued)

            // The resolving status frame arrives first and retires the wait.
            try fixture.sendStatus(fixture.sessionA, "Stop", [
                "stop_hook_active": false, "prompt_id": "p1",
                "background_tasks": [], "session_crons": [],
            ])
            await fixture.waitForNoPending()
            #expect(try fixture.readFrame(wait, until: .now + .seconds(2)).kind == .unavailable)
            close(wait)

            let stop = try fixture.stopContinuation(session: fixture.sessionA,
                                                    promptID: "p1",
                                                    credential: fixture.claudeToken)
            #expect(stop.kind == .stop)
            #expect(stop.continuation?.reason.contains("queued before the status Stop") == true)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func staleStopNeverRetiresAnUnrelatedWaitOrDropsItsQueue() async throws {
        let fixture = try await Fixture(peerAnswers: true)
        do {
            try fixture.sendStatus(fixture.sessionA, "SessionStart", ["source": "startup"])
            try fixture.sendStatus(fixture.sessionA, "UserPromptSubmit",
                                   ["prompt": "Work", "prompt_id": "p1"])
            try await fixture.waitForClaudeWorking()

            let wait = try fixture.connectPermission()
            let requestID = UUID()
            try fixture.writeQuestion(to: wait, requestID: requestID, promptID: "p1",
                                      credential: fixture.claudeToken)
            #expect(try fixture.readFrame(wait, until: .now + .seconds(2)).kind == .accepted)
            _ = try #require(try await fixture.waitForPending(.question))
            #expect(await fixture.send("survives the stale Stop").receipt?.outcome == .queued)

            // Same session and launch, but a different prompt. It must not
            // retire the current wait or drain the queue.
            let stale = try fixture.startStop(session: fixture.sessionA, promptID: "p0",
                                              credential: fixture.claudeToken)
            try await Task.sleep(for: .milliseconds(150))
            close(stale)
            #expect((await fixture.list()).first?.pending?.requestID == requestID.uuidString)

            let answers = try #require(AgentMessagingQuestionAnswers(fields: [
                "0": .text("Blue"), "1": .choices(["Small"]),
            ]))
            #expect((await fixture.answer(requestID: requestID.uuidString,
                                          answer: .question(answers))).receipt?.outcome
                    == .submitted)
            #expect(try fixture.readFrame(wait, until: .now + .seconds(2)).kind == .allow)
            close(wait)

            // The preserved queue is still available to the next real Stop.
            let stop = try fixture.stopContinuation(session: fixture.sessionA,
                                                    promptID: "p1",
                                                    credential: fixture.claudeToken)
            #expect(stop.kind == .stop)
            #expect(stop.continuation?.reason.contains("survives the stale Stop") == true)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func successfulAnswerQueuesOneContentFreeNoticeToTheTarget() async throws {
        let fixture = try await Fixture(peerAnswers: true, senderIsClaude: true)
        do {
            // Both terminals are managed Claude conversations with distinct
            // launch/session bindings.
            try fixture.sendStatus(fixture.sessionA, "SessionStart", ["source": "startup"])
            try fixture.sendStatus(fixture.sessionA, "UserPromptSubmit",
                                   ["prompt": "Target work", "prompt_id": "p1"])
            try fixture.sendStatus(fixture.sessionB, "SessionStart", ["source": "startup"],
                                   terminalID: fixture.sender.id)
            try fixture.sendStatus(fixture.sessionB, "UserPromptSubmit",
                                   ["prompt": "Sender work", "prompt_id": "sp1"],
                                   terminalID: fixture.sender.id)
            try await fixture.waitForClaudeWorking()
            try await fixture.waitForClaudeWorking(terminalID: fixture.sender.id)

            let pair = try fixture.connectPermission()
            defer { close(pair) }
            let requestID = UUID()
            try fixture.writeQuestion(to: pair, requestID: requestID, promptID: "p1",
                                      credential: fixture.claudeToken)
            #expect(try fixture.readFrame(pair, until: .now + .seconds(2)).kind == .accepted)
            let pending = try #require(try await fixture.waitForPending(.question))
            let answers = try #require(AgentMessagingQuestionAnswers(fields: [
                "0": .text("Blue"), "1": .choices(["Small"]),
            ]))
            #expect((await fixture.answer(requestID: try #require(pending.requestID),
                                          answer: .question(answers))).receipt?.outcome == .submitted)
            #expect(try fixture.readFrame(pair, until: .now + .seconds(2)).kind == .allow)
            try await fixture.waitForClaudeWorking()

            // The target, not the responder, receives the attribution. The
            // fixed notice is attributed through the existing peer envelope,
            // contains no question/answer data and never claims provider
            // acceptance or a TUI loss.
            var notice: ClaudePermissionIngress.Reply?
            for _ in 0..<20 where notice == nil {
                let attempt = try fixture.stopContinuation(
                    terminalID: fixture.claude.id, session: fixture.sessionA,
                    promptID: "p1", credential: fixture.claudeToken)
                if attempt.kind == .stop { notice = attempt }
                else { try await Task.sleep(for: .milliseconds(25)) }
            }
            let reason = try #require(notice?.continuation?.reason)
            #expect(reason.contains("submitted an answer to a pending request in this terminal"))
            #expect(reason.contains("provider may not have accepted it"))
            #expect(reason.contains("TUI may already have answered"))
            #expect(!reason.contains("Which color"))
            #expect(!reason.contains("Which sizes"))
            #expect(!reason.contains("Blue"))
            // The responder is not sent its own notice.
            #expect(try fixture.stopContinuation(
                terminalID: fixture.sender.id, session: fixture.sessionB,
                promptID: "sp1", credential: fixture.senderToken).kind == .unavailable)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func waitStartNoticeGoesOnceOnlyToTheLastAuthenticatedSender() async throws {
        let fixture = try await Fixture(peerAnswers: true, senderIsClaude: true)
        do {
            try fixture.sendStatus(fixture.sessionA, "SessionStart", ["source": "startup"])
            try fixture.sendStatus(fixture.sessionA, "UserPromptSubmit",
                                   ["prompt": "Target work", "prompt_id": "p1"])
            try fixture.sendStatus(fixture.sessionB, "SessionStart", ["source": "startup"],
                                   terminalID: fixture.sender.id)
            try fixture.sendStatus(fixture.sessionB, "UserPromptSubmit",
                                   ["prompt": "Sender work", "prompt_id": "sp1"],
                                   terminalID: fixture.sender.id)
            try await fixture.waitForClaudeWorking()
            try await fixture.waitForClaudeWorking(terminalID: fixture.sender.id)

            // Record the sender against the target's exact live Claude binding.
            #expect((await fixture.send("please check this")).receipt?.outcome == .queued)

            let pair = try fixture.connectPermission()
            defer { close(pair) }
            let requestID = UUID()
            try fixture.writeQuestion(to: pair, requestID: requestID, promptID: "p1",
                                      credential: fixture.claudeToken)
            #expect(try fixture.readFrame(pair, until: .now + .seconds(2)).kind == .accepted)
            _ = try #require(try await fixture.waitForPending(.question))

            // The latest successful sender learns the target waits. The notice
            // is fixed, contains no question text and is delivered once.
            var notice: ClaudePermissionIngress.Reply?
            for _ in 0..<20 where notice == nil {
                let attempt = try fixture.stopContinuation(
                    terminalID: fixture.sender.id, session: fixture.sessionB,
                    promptID: "sp1", credential: fixture.senderToken)
                if attempt.kind == .stop { notice = attempt }
                else { try await Task.sleep(for: .milliseconds(25)) }
            }
            let reason = try #require(notice?.continuation?.reason)
            #expect(reason.contains("A terminal you messaged is waiting for a response"))
            #expect(!reason.contains("Which color"))
            #expect(!reason.contains("Which sizes"))
            #expect(try fixture.stopContinuation(
                terminalID: fixture.sender.id, session: fixture.sessionB,
                promptID: "sp1", credential: fixture.senderToken).kind == .unavailable)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    // MARK: - Fixture

    private final class Fixture: @unchecked Sendable {
        let base: URL
        let work: URL
        let host: LocalTerminalHost
        let claude: TerminalSession
        let sender: TerminalSession
        let statusSocket: URL
        let permissionSocket: URL
        let claudeToken: String
        let senderToken: String
        let senderIdentity: AgentMessagingIdentity
        let sessionA: HarnessSessionID
        let sessionB: HarnessSessionID

        init(peerAnswers: Bool, senderIsClaude: Bool = false) async throws {
            let root = URL(fileURLWithPath: "/private/tmp")
                .appendingPathComponent("amp-" + UUID().uuidString.prefix(8))
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            base = root
            work = root.appendingPathComponent("work")
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            let claudeExecutable = work.appendingPathComponent("claude")
            try Data("#!/bin/sh\nwhile IFS= read -r line; do :; done\n".utf8)
                .write(to: claudeExecutable)
            try FileManager.default.setAttributes([.posixPermissions: 0o700],
                                                  ofItemAtPath: claudeExecutable.path)
            var repo = URL(fileURLWithPath: #filePath)
            for _ in 0..<5 { repo.deleteLastPathComponent() }
            let hook = repo.appendingPathComponent(".build/debug/muxhaven-hook")
            try #require(FileManager.default.isExecutableFile(atPath: hook.path))
            let environment = ["HOME": work.path,
                               "PATH": work.path + ":/usr/bin:/bin:/usr/sbin:/sbin",
                               "TERM": "xterm-256color"]
            host = LocalTerminalHost(configuration: HostConfiguration(
                hookExecutable: hook, agentMessaging: true,
                agentMessagingPeerAnswers: peerAnswers, runtimeBase: root),
                monitorSession: .shared, environment: environment)
            sessionA = HarnessSessionID("00000000-0000-4000-8000-0000000000a1")
            sessionB = HarnessSessionID("00000000-0000-4000-8000-0000000000b2")
            var target = TerminalLaunchSpec(executable: "/bin/sh", environment: environment,
                                            workingDirectory: work.path, title: "Claude",
                                            harness: .claudeCode)
            target.startup = HarnessStartup(harness: .claudeCode)
            claude = try await host.create(target)
            if senderIsClaude {
                var senderTarget = TerminalLaunchSpec(executable: "/bin/sh", environment: environment,
                                                      workingDirectory: work.path, title: "Sender",
                                                      harness: .claudeCode)
                senderTarget.startup = HarnessStartup(harness: .claudeCode)
                sender = try await host.create(senderTarget)
            } else {
                sender = try await host.create(.init(
                    executable: "/bin/sh", arguments: ["-c", "exec /bin/sleep 30"],
                    environment: ["ENV": "", "BASH_ENV": ""],
                    workingDirectory: work.path, title: "Sender", harness: .shell))
            }
            statusSocket = try #require(await host.statusIngressSocketForTesting())
            permissionSocket = ClaudePermissionIngress.socketURL(statusSocketURL: statusSocket)
            claudeToken = try #require(await host.agentMessagingToken(for: claude.id))
            senderToken = try #require(await host.agentMessagingToken(for: sender.id))
            senderIdentity = .terminal(id: sender.id.rawValue.uuidString, credential: senderToken)
        }

        func shutdown() async {
            _ = try? await host.terminate(claude.id)
            _ = try? await host.terminate(sender.id)
            await host.shutdown()
            try? FileManager.default.removeItem(at: base)
        }

        func sendStatus(_ session: HarnessSessionID, _ event: String,
                        _ extra: [String: Any],
                        terminalID: TerminalSessionID? = nil) throws {
            try StatusIngressClient.send(StatusIngressMessage(
                terminalID: terminalID ?? claude.id, source: .claudeCode,
                payload: payload(session, event, extra)),
                to: statusSocket, timeout: .milliseconds(500))
        }

        func payload(_ session: HarnessSessionID, _ event: String,
                     _ extra: [String: Any] = [:]) -> Data {
            var object: [String: Any] = [
                "session_id": session.rawValue,
                "transcript_path": "/tmp/\(session.rawValue).jsonl",
                "cwd": work.path,
                "hook_event_name": event,
            ]
            for (key, value) in extra { object[key] = value }
            return try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        }

        func waitForClaudeWorking(terminalID: TerminalSessionID? = nil) async throws {
            try await eventually {
                await host.sessions().first { $0.id == (terminalID ?? self.claude.id) }?
                    .activity?.status.agent == .working
            }
        }

        func waitForNoPending() async {
            await eventuallyNoThrow {
                await self.list().first?.pending == nil
            }
        }

        func list() async -> [AgentMessagingSession] {
            let response = await host.agentMessagingRespond(to: .init(
                identity: senderIdentity, operation: .list))
            return response.sessions ?? []
        }

        func waitForPending(_ kind: AgentMessagingPending.Kind) async throws -> AgentMessagingPending? {
            var result: AgentMessagingPending?
            try await eventually {
                result = await self.list().first?.pending
                return result?.kind == kind && result?.isAnswerable == true
            }
            return result
        }

        func waitForHumanOnlyPending() async throws -> AgentMessagingPending? {
            var result: AgentMessagingPending?
            try await eventually {
                result = await self.list().first?.pending
                return result == .humanOnlyPermission
            }
            return result
        }

        func send(_ message: String) async -> AgentMessagingResponse {
            await host.agentMessagingRespond(to: .init(
                identity: senderIdentity,
                operation: .send(target: AgentMessagingCatalogue.shortID(claude.id),
                                 message: message)))
        }

        func answer(requestID: String, answer: AgentMessagingAnswer,
                    target: String? = nil) async -> AgentMessagingResponse {
            await host.agentMessagingRespond(to: .init(
                identity: senderIdentity,
                operation: .answer(target: target
                    ?? AgentMessagingCatalogue.shortID(claude.id),
                    requestID: requestID, answer: answer)))
        }

        func connectPermission() throws -> Int32 {
            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw POSIXError(.EIO) }
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(permissionSocket.path.utf8) + [0]
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard result == 0 else { close(fd); throw POSIXError(.ECONNREFUSED) }
            return fd
        }

        func writeQuestion(to fd: Int32, requestID: UUID, promptID: String,
                           credential: String? = nil) throws {
            let questions: [[String: Any]] = [
                [
                    "question": "Which color?", "header": "Color",
                    "options": [
                        ["label": "Red", "description": "Warm"],
                        ["label": "Blue", "description": "Cool"],
                    ],
                    "multiSelect": false,
                ],
                [
                    "question": "Which sizes?", "header": "Sizes",
                    "options": [
                        ["label": "Small", "description": "S"],
                        ["label": "Large", "description": "L"],
                    ],
                    "multiSelect": true,
                ],
            ]
            try writeFrame(ClaudePermissionIngress.Request(
                requestID: requestID,
                envelope: StatusIngressMessage(
                    terminalID: claude.id, source: .claudeCode,
                    payload: payload(sessionA, "PermissionRequest", [
                        "prompt_id": promptID, "permission_mode": "default",
                        "tool_name": "AskUserQuestion",
                        "tool_input": ["questions": questions],
                    ])),
                launchCredential: credential), to: fd)
        }

        func writePermission(to fd: Int32, requestID: UUID, promptID: String,
                             tool: String, input: [String: Any],
                             credential: String? = nil) throws {
            try writeFrame(ClaudePermissionIngress.Request(
                requestID: requestID,
                envelope: StatusIngressMessage(
                    terminalID: claude.id, source: .claudeCode,
                    payload: payload(sessionA, "PermissionRequest", [
                        "prompt_id": promptID, "permission_mode": "default",
                        "tool_name": tool, "tool_input": input,
                    ])),
                launchCredential: credential), to: fd)
        }

        func writeFrame(_ request: ClaudePermissionIngress.Request, to fd: Int32) throws {
            var data = try JSONEncoder().encode(request)
            data.append(0x0A)
            var offset = 0
            while offset < data.count {
                let sent = data.withUnsafeBytes {
                    Darwin.send(fd, $0.baseAddress!.advanced(by: offset), data.count - offset, 0)
                }
                if sent > 0 { offset += sent }
                else if sent < 0 && errno == EINTR { continue }
                else { throw POSIXError(.EIO) }
            }
        }

        func readFrame(_ fd: Int32, until deadline: ContinuousClock.Instant) throws
            -> ClaudePermissionIngress.Reply {
            var buffer = Data()
            return try readFrame(fd, buffer: &buffer, until: deadline)
        }

        func readFrame(_ fd: Int32, buffer: inout Data,
                       until deadline: ContinuousClock.Instant) throws
            -> ClaudePermissionIngress.Reply {
            var chunk = [UInt8](repeating: 0, count: 4_096)
            while ContinuousClock.now < deadline {
                if let newline = buffer.firstIndex(of: 0x0A) {
                    let frame = Data(buffer[..<newline])
                    buffer.removeSubrange(...newline)
                    return try JSONDecoder().decode(ClaudePermissionIngress.Reply.self, from: frame)
                }
                var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let ready = poll(&item, 1, 50)
                if ready > 0 {
                    let count = recv(fd, &chunk, chunk.count, 0)
                    if count > 0 { buffer.append(contentsOf: chunk.prefix(count)) }
                    else if count == 0 { break }
                    else if errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK { break }
                } else if ready < 0 && errno != EINTR { break }
            }
            throw POSIXError(.ETIMEDOUT)
        }

        func startStop(terminalID: TerminalSessionID? = nil,
                       session: HarnessSessionID, promptID: String,
                       credential: String) throws -> Int32 {
            let fd = try connectPermission()
            try writeFrame(ClaudePermissionIngress.Request(
                requestID: UUID(),
                envelope: StatusIngressMessage(
                    terminalID: terminalID ?? claude.id, source: .claudeCode,
                    payload: payload(session, "Stop", [
                        "stop_hook_active": false, "prompt_id": promptID,
                        "background_tasks": [], "session_crons": [],
                    ])),
                launchCredential: credential), to: fd)
            return fd
        }

        func stopContinuation(terminalID: TerminalSessionID? = nil,
                              session: HarnessSessionID, promptID: String,
                              credential: String) throws -> ClaudePermissionIngress.Reply {
            let fd = try startStop(terminalID: terminalID, session: session,
                                   promptID: promptID, credential: credential)
            defer { close(fd) }
            var buffer = Data()
            while true {
                let reply = try readFrame(fd, buffer: &buffer, until: .now + .seconds(2))
                if reply.kind != .accepted { return reply }
            }
        }

        private func eventually(_ condition: () async throws -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline {
                if try await condition() { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw POSIXError(.ETIMEDOUT)
        }

        private func eventuallyNoThrow(_ condition: () async -> Bool) async {
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline {
                if await condition() { return }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
    }
}

private extension TerminalSession {
    var peerName: String {
        AgentMessagingCatalogue.shortID(id)
    }
}
#endif
