import Foundation
import Testing
@testable import MuxHavenCore

@Suite("OpenCode conversation contracts")
struct OpenCodeConversationTests {
    @Test("A catalogue record written before surfaces existed still decodes")
    func olderRecordDecodesWithNilSurface() throws {
        let json = """
        {
          "id": { "rawValue": "11111111-1111-1111-1111-111111111111" },
          "title": "Shell",
          "workingDirectory": "/tmp",
          "harness": "shell",
          "process": { "starting": {} },
          "createdAt": 0,
          "lastActivityAt": 0
        }
        """
        let decoded = try JSONDecoder().decode(TerminalSession.self, from: Data(json.utf8))
        #expect(decoded.surface == nil)
        #expect(decoded.title == "Shell")
        #expect(decoded.process == .starting)

        let surface = TerminalSession(
            title: "Conversation", workingDirectory: "/tmp", harness: .opencode, surface: .conversation
        )
        #expect(try roundTrip(surface).surface == .conversation)
    }

    @Test func allowlistIsExact() {
        #expect(OpenCodeConversationCompatibility.supportedVersions == ["2.2.5", "2.2.7"])
        #expect(OpenCodeConversationCompatibility.verifiedPolicy.verifiedMinors
                == [OpenCodeStableMinor(2, 4)])
        #expect(OpenCodeConversationCompatibility.supports("2.2.5"))
        #expect(OpenCodeConversationCompatibility.supports("2.2.7"))
        // Revision 7 admits the whole stable 2.4 line through its verified minor.
        for admitted in ["2.4.0", "2.4.2", "2.4.99", "2.4.05", "2.4.000"] {
            #expect(OpenCodeConversationCompatibility.supports(admitted), "\(admitted)")
        }
        for rejected in ["2.1.4", "2.2.0", "2.2.6", "2.2.99", "2.2.05", "2.2.9999999999",
                         "2.3.0", "2.3.2", "2.3.99", "2.5.0", "2.5.99",
                         "2.2.5-beta", "2.2.5+build", "v2.2.5", "2.2.7-beta", "2.2.7+build",
                         "2.4.0-rc.1", "2.4.0+build.7", "v2.4.0", "2.4", "2.04.0", nil] {
            #expect(!OpenCodeConversationCompatibility.supports(rejected), "\(String(describing: rejected))")
        }
    }

    @Test func stableReleaseParsingIsWholeAndCanonical() {
        #expect(OpenCodeStableRelease("2.2.5") == OpenCodeStableRelease(2, 2, 5))
        #expect(OpenCodeStableRelease("2.3.2") == OpenCodeStableRelease(2, 3, 2))
        #expect(OpenCodeStableRelease("2.4.2") == OpenCodeStableRelease(2, 4, 2))
        for rejected in ["2.2", "2..5", "v2.2.5", " 2.2.5", "2.2.5 ",
                         "2.2.5-beta", "2.2.5+build", "2.02.5", "2.2.05", "2.2.5-",
                         "2.2.-5", "9999999999.2.5", "", nil] {
            #expect(OpenCodeStableRelease(rejected) == nil, "\(String(describing: rejected))")
        }
    }

    @Test func guiAdmissionIsRoutedByTheOwningHostLaunchRevision() {
        let host5 = HostRuntimeInfo(buildIdentity: nil, openCodeLaunchRevision: 5,
                                    openCodeConversationRevision: 1)
        #expect(host5.supportsConversation)
        #expect(host5.admitsNativeConversation("2.2.5"))
        for rejected in ["2.1.4", "2.2.0", "2.2.6", "2.2.7", "2.3.0", "2.3.2",
                         "2.4.0", "2.4.2", "2.5.0"] {
            #expect(!host5.admitsNativeConversation(rejected), "\(rejected)")
        }

        let host6 = HostRuntimeInfo(buildIdentity: nil, openCodeLaunchRevision: 6,
                                    openCodeConversationRevision: 1)
        #expect(host6.admitsNativeConversation("2.2.5"))
        // Task B #99 adds exact 2.2.7 beside 2.2.5 after static evidence review at
        // MuxHaven commit 1e0f86968af3b41960af8e06ca87eedfa887bc66 and Host projection+retry
        // 48 passing. Unverified 2.2 patches (including 2.2.6) remain closed. Revision 6
        // admits the 2.4 TUI but keeps the 2.4 native conversation closed.
        #expect(host6.admitsNativeConversation("2.2.7"))
        for unverified in ["2.2.0", "2.2.6", "2.2.99", "2.3.0", "2.3.2",
                           "2.4.0", "2.4.2", "2.4.99"] {
            #expect(!host6.admitsNativeConversation(unverified), "\(unverified)")
        }

        let host7 = HostRuntimeInfo(buildIdentity: nil, openCodeLaunchRevision: 7,
                                    openCodeConversationRevision: 1)
        for admitted in ["2.2.5", "2.2.7", "2.4.0", "2.4.2", "2.4.99", "2.4.05"] {
            #expect(host7.admitsNativeConversation(admitted), "\(admitted)")
        }
        for closed in ["2.2.0", "2.2.6", "2.2.99", "2.3.0", "2.3.2", "2.5.0",
                       "2.4.0-rc.1", "2.4.0+build.7"] {
            #expect(!host7.admitsNativeConversation(closed), "\(closed)")
        }

        let withoutConversation = HostRuntimeInfo(buildIdentity: nil, openCodeLaunchRevision: 7)
        #expect(!withoutConversation.admitsNativeConversation("2.4.0"))
        let beforeConversation = HostRuntimeInfo(buildIdentity: nil, openCodeLaunchRevision: 4,
                                                 openCodeConversationRevision: 1)
        #expect(!beforeConversation.admitsNativeConversation("2.4.0"))
    }

    @Test func historicalPolicyNeverInheritsALaterVerifiedMinor() {
        // A reviewer may eventually verify the 2.2 line; 2.3/2.4 remain closed. This
        // injected policy exercises that future shape without changing production admission.
        // Task B #99 keeps the historical revision-5 policy frozen at exact 2.2.5 only;
        // exact 2.2.7 lives in the frozen revision-6 policy and remains an exact baseline
        // in revision 7's verified policy.
        let futureVerified22 = OpenCodeConversationCompatibility.Policy(
            exactVersions: [OpenCodeStableRelease(2, 2, 5)],
            verifiedMinors: [OpenCodeStableMinor(2, 2)])
        #expect(OpenCodeConversationCompatibility.historicalPolicy.supportedVersions == ["2.2.5"])
        #expect(!OpenCodeConversationCompatibility.historicalPolicy.supports("2.2.6"))
        #expect(!OpenCodeConversationCompatibility.historicalPolicy.supports("2.2.7"))
        #expect(!OpenCodeConversationCompatibility.historicalPolicy.supports("2.2.05"))
        // A verified minor uses the launch profile's whole-string numeric patch shape: any
        // digit run, including leading zeros and digits beyond Int, with no overflow.
        for admitted in ["2.2.0", "2.2.5", "2.2.05", "2.2.000", "2.2.6", "2.2.7", "2.2.99",
                         "2.2.999", "2.2.9999999999", "2.2.123456789012345678901234567890"] {
            #expect(futureVerified22.supports(admitted), "\(admitted)")
            #expect(OpenCodeLaunchProfile.supportsNativeTabs(in: admitted), "\(admitted)")
        }
        // Prefixes, suffixes, incomplete/extra components and noncanonical major/minor
        // components follow the launch profile's whole-string result.
        for rejected in ["2.2", "2.2.", "2.2.0.1", "2.2.0-rc.1",
                         "2.2.0+build.7", "v2.2.0", "2.20.0", "2.02.0", "02.2.0",
                         "2.5.0", "3.2.0"] {
            #expect(!futureVerified22.supports(rejected), "\(rejected)")
            #expect(!OpenCodeLaunchProfile.supportsNativeTabs(in: rejected), "\(rejected)")
        }
        // 2.3/2.4 stay closed in this injected 2.2-only policy even though the TUI
        // launch profile admits them.
        for closed in ["2.3.0", "2.3.2", "2.4.0", "2.4.2"] {
            #expect(!futureVerified22.supports(closed), "\(closed)")
            #expect(OpenCodeLaunchProfile.supportsNativeTabs(in: closed), "\(closed)")
        }
        // Revision 5 keeps its frozen exact rule, revision 6 keeps its frozen exact
        // 2.2.5/2.2.7 pair even when later minors are verified, and revision 7+ uses the
        // supplied closed verified policy. Unknown or pre-conversation revisions admit
        // nothing.
        #expect(OpenCodeConversationCompatibility.policy(forLaunchRevision: 5, verified: futureVerified22)
                == OpenCodeConversationCompatibility.historicalPolicy)
        #expect(OpenCodeConversationCompatibility.policy(forLaunchRevision: 6, verified: futureVerified22)
                == OpenCodeConversationCompatibility.revisionSixPolicy)
        #expect(OpenCodeConversationCompatibility.policy(forLaunchRevision: 7, verified: futureVerified22)
                == futureVerified22)
        #expect(OpenCodeConversationCompatibility.policy(forLaunchRevision: 8, verified: futureVerified22)
                == futureVerified22)
        #expect(OpenCodeConversationCompatibility.policy(forLaunchRevision: 4, verified: futureVerified22) == nil)
        #expect(OpenCodeConversationCompatibility.policy(forLaunchRevision: nil, verified: futureVerified22) == nil)
    }

    @Test func replyTextJoinsTextParts() {
        let state = conversation(
            entries: [
                entry("user_1", 0, .user(text: "Question", canRevert: true)),
                entry("assistant_1", 0, .text("  a")),
                entry("assistant_1", 1, .text("b\n"))
            ],
            messages: [
                fact("user_1", .user),
                fact("assistant_1", .assistant, assistantCompleted: time(1)),
                fact("idle_1", .idle, created: time(2))
            ]
        )
        #expect(state.replyText(through: nil) == "a\nb")
        #expect(state.replyText(through: "idle_1") == "a\nb")
    }

    @Test func replyTextIgnoresToolAndReasoning() {
        let state = conversation(
            entries: [
                entry("user_1", 0, .user(text: "Question", canRevert: true)),
                entry("assistant_1", 0, .reasoning("thinking")),
                entry("assistant_1", 1, .tool(tool(state: .completed))),
                entry("assistant_1", 2, .text("answer"))
            ],
            messages: [
                fact("user_1", .user),
                fact("assistant_1", .assistant, assistantCompleted: time(1)),
                fact("idle_1", .idle, created: time(2))
            ]
        )
        #expect(state.replyText(through: nil) == "answer")
        #expect(state.replyText(through: "idle_1") == "answer")
    }

    @Test func replyTextLastToolOnlyIsEmpty() {
        let state = conversation(
            entries: [
                entry("user_1", 0, .user(text: "First", canRevert: true)),
                entry("assistant_1", 0, .text("earlier reply")),
                entry("user_2", 0, .user(text: "Second", canRevert: false)),
                entry("assistant_2", 0, .tool(tool(state: .running)))
            ],
            messages: [
                fact("user_1", .user),
                fact("assistant_1", .assistant, assistantCompleted: time(1)),
                fact("idle_1", .idle, created: time(2)),
                fact("user_2", .user),
                fact("assistant_2", .assistant, assistantCompleted: time(3)),
                fact("idle_2", .idle, created: time(4))
            ]
        )
        #expect(state.replyText(through: nil) == "")
        #expect(state.replyText(through: "idle_1") == "earlier reply")
    }

    @Test func replyTextEmptyAssistantBeforeIdleIsEmpty() {
        let footer = OpenCodeReplyFooter(
            boundaryMessageID: "idle_1",
            lastEntryID: "user_1:0",
            nextMessageID: nil,
            finished: time(2),
            line: emptyTurnLine,
            duration: nil,
            interrupted: false
        )
        let state = conversation(
            entries: [
                entry("user_0", 0, .user(text: "First", canRevert: true)),
                entry("assistant_0", 0, .text("older reply")),
                entry("user_1", 0, .user(text: "Second", canRevert: false))
            ],
            messages: [
                fact("user_0", .user),
                fact("assistant_0", .assistant, assistantCompleted: time(0.5)),
                fact("idle_0", .idle, created: time(1)),
                fact("user_1", .user),
                fact("assistant_1", .assistant, assistantCompleted: time(1.5)),
                fact("idle_1", .idle, created: time(2))
            ],
            replyFooters: [footer]
        )
        #expect(state.replyText(through: nil) == "")
        #expect(state.replyText(through: footer.boundaryMessageID) == "")
        #expect(state.replyText(through: "idle_0") == "older reply")
        #expect(state.replyText(through: footer.lastEntryID) == nil)
    }

    @Test func replyTextHonoursRevertPoint() {
        let state = conversation(
            entries: [
                entry("user_1", 0, .user(text: "First", canRevert: true)),
                entry("assistant_1", 0, .text("kept")),
                entry("user_2", 0, .user(text: "Second", canRevert: false)),
                entry("assistant_2", 0, .text("revert boundary")),
                entry("assistant_3", 0, .text("later"))
            ],
            messages: [
                fact("user_1", .user),
                fact("assistant_1", .assistant, assistantCompleted: time(1)),
                fact("idle_1", .idle, created: time(2)),
                fact("user_2", .user),
                fact("assistant_2", .assistant, assistantCompleted: time(3)),
                fact("assistant_3", .assistant, assistantCompleted: time(4)),
                fact("idle_2", .idle, created: time(5))
            ],
            revertedAt: "user_2"
        )
        #expect(state.replyText(through: nil) == "kept")
        #expect(state.replyText(through: "idle_2") == "kept")
        #expect(state.replyText(through: "assistant_2") == "kept")

        var atAssistant = state
        atAssistant.revertedAt = "assistant_2"
        #expect(atAssistant.replyText(through: "assistant_3") == "kept")
    }

    @Test func replyTextUsesCompactionSummary() {
        let entries = [
            entry("user_1", 0, .user(text: "First", canRevert: true)),
            entry("assistant_1", 0, .text("earlier reply"))
        ]
        let skipped = conversation(
            entries: entries,
            messages: [
                fact("user_1", .user),
                fact("assistant_1", .assistant, assistantCompleted: time(1)),
                fact("compact_running", .compaction, compaction: .running(summary: "running summary")),
                fact("compact_empty", .compaction, compaction: .completed(summary: " \n ", native: false)),
                fact("compact_failed", .compaction, compaction: .failed(error: "boom")),
                fact("idle_1", .idle, created: time(2))
            ]
        )
        #expect(skipped.replyText(through: "idle_1") == "earlier reply")

        let chosen = conversation(
            entries: entries,
            messages: [
                fact("user_1", .user),
                fact("assistant_1", .assistant, assistantCompleted: time(1)),
                fact("compact_running", .compaction, compaction: .running(summary: "running summary")),
                fact("compact_done", .compaction, compaction: .completed(summary: "  compact summary  ", native: false)),
                fact("compact_empty", .compaction, compaction: .completed(summary: " ", native: false)),
                fact("compact_failed", .compaction, compaction: .failed(error: "boom")),
                fact("idle_1", .idle, created: time(2))
            ]
        )
        #expect(chosen.replyText(through: nil) == "compact summary")
        #expect(chosen.replyText(through: "idle_1") == "compact summary")
    }

    @Test func messageKindsAndCompletionFactsRoundTrip() throws {
        let kinds: [OpenCodeMessageKind] = [
            .agentSwitched, .modelSwitched, .locationSwitched, .user, .synthetic, .system,
            .skill, .shell, .assistant, .compaction, .idle, .unknown
        ]
        let facts = kinds.enumerated().map { index, kind in
            fact(
                "message_\(index)",
                kind,
                created: time(Double(index)),
                assistantCompleted: kind == .assistant ? time(100) : nil,
                compaction: kind == .compaction ? .completed(summary: "summary", native: false) : nil
            )
        }
        let state = conversation(messages: facts)
        let decoded: OpenCodeConversationState = try roundTrip(state)
        #expect(decoded.messages == facts)
        #expect(decoded.messages.count == kinds.count)
        #expect(decoded.messages[0].kind == .agentSwitched)
        #expect(decoded.messages[8].assistantCompleted == time(100))
        #expect(decoded.messages[10].kind == .idle)
        #expect(decoded.messages[10].assistantCompleted == nil)
        #expect(decoded.messages[9].compaction == .completed(summary: "summary", native: false))

        let compactionFacts: [OpenCodeCompactionFact] = [
            .running(summary: "running"),
            .completed(summary: "completed", native: false),
            .failed(error: "failed")
        ]
        for compaction in compactionFacts {
            let roundTripped: OpenCodeCompactionFact = try roundTrip(compaction)
            #expect(roundTripped == compaction)
        }
    }

    @Test func formOwnersAndFallbackRoundTrip() throws {
        let sessionID = HarnessSessionID("ses_root")
        let fields = [
            OpenCodeFormField(
                key: "name", title: "Name", description: "Your name", type: .string,
                options: nil, required: true, defaultValue: .text("Ada")
            ),
            OpenCodeFormField(
                key: "enabled", title: nil, description: nil, type: .boolean,
                options: nil, required: false, defaultValue: .bool(true)
            ),
            OpenCodeFormField(
                key: "tags", title: "Tags", description: "Pick tags", type: .multiselect,
                options: [
                    OpenCodeFormOption(value: "swift", label: "Swift", description: "Apple platform"),
                    OpenCodeFormOption(value: "design", label: "Design", description: nil)
                ],
                required: true, defaultValue: .choices(["swift"])
            )
        ]
        let supported = OpenCodePendingForm(
            id: "form_1", owner: .session(sessionID), title: "Profile",
            presentation: .supported(fields)
        )
        let global = OpenCodePendingForm(
            id: "form_global", owner: .global, title: "Global settings",
            presentation: .unsupported(reason: "Global forms are not editable natively")
        )
        let unknown = OpenCodePendingForm(
            id: "form_external", owner: .unknown("external"), title: "External form",
            presentation: .unsupported(reason: "Unknown form owner")
        )

        for form in [supported, global, unknown] {
            let decoded: OpenCodePendingForm = try roundTrip(form)
            #expect(decoded == form)
        }
        #expect(supported.owner == .session(sessionID))
        #expect(supported.presentation == .supported(fields))
        #expect(global.owner == .global)
        #expect(global.owner != .session(HarnessSessionID("global")))
        #expect(global.presentation == .unsupported(reason: "Global forms are not editable natively"))
        #expect(unknown.owner == .unknown("external"))
        #expect(unknown.presentation == .unsupported(reason: "Unknown form owner"))
    }

    @Test func entriesUpdateCarriesAtomicFactsAndFooters() throws {
        let upserts = [
            entry("user_1", 0, .user(text: "Question", canRevert: true)),
            entry("assistant_1", 0, .text("answer"))
        ]
        let messages = [
            fact("user_1", .user),
            fact("assistant_1", .assistant, assistantCompleted: time(1)),
            fact("idle_1", .idle, created: time(2))
        ]
        let footers = [
            OpenCodeReplyFooter(
                boundaryMessageID: "idle_1", lastEntryID: "assistant_1:0",
                nextMessageID: "user_2", finished: time(2),
                line: emptyTurnLine, duration: nil, interrupted: false
            )
        ]
        let update = OpenCodeConversationUpdate.entries(
            sequence: 12, upserts: upserts, removed: ["stale_1:0"],
            messages: messages, replyFooters: footers
        )
        let decoded: OpenCodeConversationUpdate = try roundTrip(update)
        #expect(decoded == update)
        switch decoded {
        case .entries(let sequence, let decodedUpserts, let removed, let decodedMessages, let decodedFooters):
            #expect(sequence == 12)
            #expect(decodedUpserts == upserts)
            #expect(removed == ["stale_1:0"])
            #expect(decodedMessages == messages)
            #expect(decodedFooters == footers)
        default:
            Issue.record("Expected an entries update")
        }
    }

    @Test func replyTextNoAssistantIsNil() {
        #expect(conversation().replyText(through: nil) == nil)

        let userOnly = conversation(
            entries: [entry("user_1", 0, .user(text: "Question", canRevert: true))],
            messages: [fact("user_1", .user)]
        )
        #expect(userOnly.replyText(through: nil) == nil)

        let entriesWithoutFacts = conversation(
            entries: [entry("assistant_1", 0, .text("not a message fact"))]
        )
        #expect(entriesWithoutFacts.replyText(through: nil) == nil)

        let runningCompactionOnly = conversation(
            messages: [
                fact("user_1", .user),
                fact("compact_running", .compaction, compaction: .running(summary: "running")),
                fact("idle_1", .idle, created: time(2))
            ]
        )
        #expect(runningCompactionOnly.replyText(through: nil) == nil)
    }

    @Test func replyTextMissingBoundaryIsNil() {
        let state = conversation(
            entries: [
                entry("user_1", 0, .user(text: "Question", canRevert: true)),
                entry("assistant_1", 0, .text("answer")),
                entry("assistant_2", 0, .text("not resident"))
            ],
            messages: [
                fact("user_1", .user),
                fact("assistant_1", .assistant, assistantCompleted: time(1)),
                fact("idle_1", .idle, created: time(2))
            ]
        )
        #expect(state.replyText(through: "missing") == nil)
        #expect(state.replyText(through: "assistant_2") == nil)
        #expect(state.replyText(through: nil) == "answer")
    }

    @Test func replyTextDuringStreamingReturnsCurrentText() {
        let entries = [
            entry("user_1", 0, .user(text: "Question", canRevert: true)),
            entry("assistant_1", 0, .text("partial answer"))
        ]
        let messages = [
            fact("user_1", .user),
            fact("assistant_1", .assistant, assistantCompleted: nil)
        ]
        let streaming = conversation(entries: entries, messages: messages, running: true)
        let idleBottom = conversation(entries: entries, messages: messages, running: false)
        #expect(streaming.replyText(through: nil) == "partial answer")
        #expect(streaming.replyText(through: "assistant_1") == "partial answer")
        #expect(streaming.messages.last?.assistantCompleted == nil)
        #expect(idleBottom.replyText(through: nil) == "partial answer")
    }

    @Test func toolDetailKeepsContentAndUnknownCompleteness() throws {
        let detail = OpenCodeToolDetail(
            input: #"{"command":"npm test"}"#,
            content: [
                .text("All tests passed"),
                .file(uri: "file:///tmp/report.json", mime: "application/json", name: "report.json")
            ],
            error: nil,
            files: nil,
            locallyLimited: true,
            providerCompleteness: .unknown
        )
        let decoded: OpenCodeToolDetail = try roundTrip(detail)
        #expect(decoded == detail)
        #expect(decoded.files == nil)
        #expect(decoded.providerCompleteness == .unknown)
        #expect(OpenCodeToolDetail().files == nil)
    }

    @Test func locationContextRoundTrip() throws {
        let home = OpenCodeLocationContext(owner: .home, directory: "/Users/example/project")
        let child = OpenCodeLocationContext(
            owner: .session(HarnessSessionID("ses_child")), directory: "/tmp/child"
        )
        for context in [home, child] {
            let decoded: OpenCodeLocationContext = try roundTrip(context)
            #expect(decoded == context)
        }
        #expect(home != child)

        let unresolved = OpenCodeConversationState()
        #expect(unresolved.location == nil)
        let decoded: OpenCodeConversationState = try roundTrip(unresolved)
        #expect(decoded.location == nil)
    }

    @Test func displayValueTypesRoundTrip() throws {
        let retry = OpenCodeRetryNotice(attempt: 2, at: fixtureDate)
        let notices: [OpenCodeConversationNotice] = [
            OpenCodeConversationNotice(
                kind: .freeLimit, text: "Free messages used",
                retry: nil, resetAt: fixtureDate.addingTimeInterval(60)
            ),
            OpenCodeConversationNotice(
                kind: .info, text: "Instructions updated", retry: nil, resetAt: nil
            ),
            OpenCodeConversationNotice(
                kind: .agentSwitched, text: "build", retry: nil, resetAt: nil
            ),
            OpenCodeConversationNotice(
                kind: .modelSwitched, text: "anthropic/claude", retry: nil, resetAt: nil
            ),
            OpenCodeConversationNotice(
                kind: .moved, text: "/tmp/moved", retry: nil, resetAt: nil
            ),
            OpenCodeConversationNotice(
                kind: .retry, text: "try again", retry: retry, resetAt: nil
            )
        ]
        for notice in notices {
            let decoded: OpenCodeConversationNotice = try roundTrip(notice)
            #expect(decoded == notice)
        }
        #expect(try roundTrip(retry) == retry)

        let fileDiff = OpenCodeToolFileDiff(
            path: "Sources/App.swift",
            additions: 2,
            deletions: 1,
            lines: [
                DiffLine(kind: .header, text: "@@ -1,2 +1,2 @@"),
                DiffLine(kind: .context, text: "let title = App"),
                DiffLine(kind: .removed, text: "let count = 1"),
                DiffLine(kind: .added, text: "let count = 2")
            ]
        )
        #expect(try roundTrip(fileDiff) == fileDiff)

        let subagent = OpenCodeSubagentRow(
            toolID: "tool_sub", sessionID: HarnessSessionID("ses_child"),
            agent: "explore", description: "Audit", model: "anthropic/claude#high",
            continued: true, background: true, state: .completed
        )
        #expect(try roundTrip(subagent) == subagent)
        var streaming = subagent
        streaming.state = .streaming
        #expect(try roundTrip(streaming) == streaming)

        let completions: [OpenCodeBackgroundCompletion] = [
            OpenCodeBackgroundCompletion(
                source: .subagent, agent: "explore", state: .completed,
                description: "Audit complete", childSessionID: HarnessSessionID("ses_child")
            ),
            OpenCodeBackgroundCompletion(
                source: .shell, agent: nil, state: .other("timeout"),
                description: "Build timed out", childSessionID: nil
            )
        ]
        for completion in completions {
            let decoded: OpenCodeBackgroundCompletion = try roundTrip(completion)
            #expect(decoded == completion)
        }

        let line = OpenCodeTurnLine(
            agent: "build",
            providerID: "anthropic",
            modelID: "claude",
            variant: "high",
            tokensPerSecond: 42.1
        )
        #expect(try roundTrip(line) == line)
        let runningTurn = OpenCodeRunningTurn(line: line, startedAt: fixtureDate)
        #expect(try roundTrip(runningTurn) == runningTurn)

        let footer = OpenCodeReplyFooter(
            boundaryMessageID: "idle_1",
            lastEntryID: "assistant_1:0",
            nextMessageID: nil,
            finished: fixtureDate,
            line: line,
            duration: 4.5,
            interrupted: true
        )
        #expect(try roundTrip(footer) == footer)

        let assistantFact = OpenCodeMessageFact(
            id: "assistant_1",
            kind: .assistant,
            created: fixtureDate,
            assistantCompleted: fixtureDate.addingTimeInterval(2),
            compaction: nil,
            assistantStreamed: fixtureDate.addingTimeInterval(1.5),
            generatedTokens: 42
        )
        let decodedFact: OpenCodeMessageFact = try roundTrip(assistantFact)
        #expect(decodedFact == assistantFact)
        #expect(decodedFact.assistantStreamed == fixtureDate.addingTimeInterval(1.5))
        #expect(decodedFact.generatedTokens == 42)

        var state = OpenCodeConversationState(messages: [assistantFact])
        state.currentTurn = runningTurn
        let decodedState: OpenCodeConversationState = try roundTrip(state)
        #expect(decodedState.currentTurn == runningTurn)
        #expect(decodedState.messages == [assistantFact])
    }

    @Test func groupingFactsRoundTripWithOlderOptionalFieldsAbsent() throws {
        let old = OpenCodeConversationEntry(
            id: "assistant_1:0", messageID: "assistant_1",
            kind: .reasoning("legacy thought"), created: fixtureDate
        )
        let oldData = try JSONEncoder().encode(old)
        let oldObject = try #require(JSONSerialization.jsonObject(with: oldData) as? [String: Any])
        #expect(oldObject["reasoningCompleted"] == nil)
        let decodedOld = try JSONDecoder().decode(OpenCodeConversationEntry.self, from: oldData)
        #expect(decodedOld == old)
        guard case .reasoning("legacy thought") = decodedOld.kind else {
            Issue.record("the existing .reasoning(String) shape changed")
            return
        }
        #expect(decodedOld.reasoningCompleted == nil)

        let oldNotice = OpenCodeConversationNotice(kind: .info, text: "loaded")
        let oldNoticeData = try JSONEncoder().encode(oldNotice)
        let oldNoticeObject = try #require(
            JSONSerialization.jsonObject(with: oldNoticeData) as? [String: Any]
        )
        #expect(oldNoticeObject["instructionPaths"] == nil)
        #expect(try JSONDecoder().decode(
            OpenCodeConversationNotice.self, from: oldNoticeData
        ) == oldNotice)

        let reasoning = OpenCodeConversationEntry(
            id: "assistant_2:0", messageID: "assistant_2", kind: .reasoning("**Working**"),
            created: time(1), reasoningCompleted: time(3)
        )
        let notice = OpenCodeConversationNotice(
            kind: .info, text: "Instructions loaded",
            instructionPaths: ["/repo/AGENTS.md", "/repo/.claude/CLAUDE.md"]
        )
        let loaded = OpenCodeConversationEntry(
            id: "synthetic_1:0", messageID: "synthetic_1", kind: .notice(notice),
            created: time(1)
        )
        #expect(try roundTrip(reasoning) == reasoning)
        #expect(try roundTrip(loaded) == loaded)
    }

    @Test func updatesRoundTrip() throws {
        let created = fixtureDate
        let root = HarnessSessionID("ses_root")
        let child = HarnessSessionID("ses_child")
        let requestID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let permission = OpenCodePendingPermission(
            id: "per_1", sessionID: root, title: "Run command", body: "npm test", allowAlways: true
        )
        let form = OpenCodePendingForm(
            id: "form_1", owner: .session(root), title: "Profile",
            presentation: .supported([
                OpenCodeFormField(
                    key: "name", title: "Name", description: nil, type: .string,
                    options: nil, required: true, defaultValue: .text("Ada")
                )
            ])
        )
        let bottom = OpenCodeBottomState(
            agent: "build", agentColor: 0x4EC9B0, model: "Claude", provider: "Anthropic",
            variant: "xhigh", running: true, backgroundHint: true,
            subagents: [OpenCodeChildSession(id: child, title: "Child", running: true)],
            shells: 2, contextTokens: 199_400, contextPercent: 19, cost: 0.12,
            location: "~/work:main",
            queued: [OpenCodeQueuedPrompt(id: "q1", text: "next prompt")],
            permission: permission, form: form
        )
        let entries = [
            entry("user_1", 0, .user(text: "Hello", canRevert: true), created: created),
            entry("assistant_1", 0, .text("Answer"), created: created),
            entry("assistant_1", 1, .reasoning("Thinking"), created: created),
            entry("assistant_1", 2, .tool(tool(state: .failed)), created: created),
            entry("assistant_1", 3, .subagent(
                OpenCodeSubagentRow(
                    toolID: "tool_sub",
                    sessionID: child,
                    agent: "General",
                    description: "Child",
                    model: nil,
                    continued: false,
                    background: false,
                    state: .completed
                )
            ), created: created),
            entry("assistant_1", 4, .notice(
                OpenCodeConversationNotice(kind: .retry, text: "Retrying")
            ), created: created),
            entry("assistant_1", 5, .unknown, created: created)
        ]
        let messages = [
            fact("user_1", .user, created: created),
            fact("assistant_1", .assistant, created: created, assistantCompleted: time(1)),
            fact("compact_1", .compaction, created: time(2), compaction: .failed(error: "boom")),
            fact("idle_1", .idle, created: time(3))
        ]
        let footers = [
            OpenCodeReplyFooter(
                boundaryMessageID: "idle_1", lastEntryID: "assistant_1:5",
                nextMessageID: nil, finished: time(3),
                line: emptyTurnLine, duration: nil, interrupted: false
            )
        ]
        let state = OpenCodeConversationState(
            sessionID: root,
            entries: entries,
            messages: messages,
            replyFooters: footers,
            location: OpenCodeLocationContext(owner: .session(root), directory: "/tmp/work"),
            hasOlder: true,
            revertedAt: "user_1",
            bottom: bottom,
            gap: true,
            parent: child,
            options: OpenCodeConversationOptions(
                agents: [OpenCodeAgentOption(name: "build", colour: 0x4EC9B0)],
                models: [OpenCodeModelOption(
                    providerID: "anthropic", providerName: "Anthropic", id: "claude",
                    name: "Claude", variants: ["low", "xhigh"]
                )],
                commands: [OpenCodeCommandOption(name: "init", description: "Create project config")]
            )
        )
        let updates: [OpenCodeConversationUpdate] = [
            .snapshot(sequence: 1, state),
            .entries(
                sequence: 2, upserts: entries, removed: ["stale_1:0"],
                messages: messages, replyFooters: footers
            ),
            .textDelta(sequence: 3, entryID: "assistant_1:0", delta: " more"),
            .bottom(sequence: 4, bottom)
        ]
        for update in updates {
            let decoded: OpenCodeConversationUpdate = try roundTrip(update)
            #expect(decoded == update)
        }

        let synchronized = OpenCodeConversationState(
            selectionGeneration: 7, syncReasons: OpenCodeConversationSyncReason.allCases)
        let synchronizedRoundTrip: OpenCodeConversationState = try roundTrip(synchronized)
        #expect(synchronizedRoundTrip == synchronized)

        let actions: [OpenCodeConversationAction] = [
            .refresh(sessionID: HarnessSessionID("ses_a"), selectionGeneration: 7),
            .send(
                text: "hello",
                files: [OpenCodePromptFile(
                    uri: "file:///tmp/one.png", name: "one.png", description: "Image", mention: "@one"
                )],
                requestID: requestID
            ),
            .send(text: "text only", files: [], requestID: UUID()),
            .interrupt, .background, .compact,
            .replyPermission(id: "per_1", decision: .once, message: nil),
            .replyPermission(id: "per_2", decision: .always, message: "approved"),
            .replyPermission(id: "per_3", decision: .reject, message: "not now"),
            .replyForm(id: "form_1", values: [
                "name": .text("Ada"), "enabled": .bool(true), "tags": .choices(["swift"])
            ]),
            .cancelForm(id: "form_1"),
            .revert(messageID: "user_1"),
            .clearRevert,
            .fork(before: "user_1"),
            .fork(before: nil),
            .selectAgent("build"),
            .selectModel(providerID: "anthropic", modelID: "claude", variant: "xhigh"),
            .selectModel(providerID: "anthropic", modelID: "claude", variant: nil),
            .runCommand(name: "init", arguments: "--force"),
            .cancelQueued(id: "q1"),
            .steerQueued(id: "q2"),
            .showSession(child),
            .showSession(nil)
        ]
        for action in actions {
            let decoded: OpenCodeConversationAction = try roundTrip(action)
            #expect(decoded == action)
        }
    }
}

private let fixtureDate = Date(timeIntervalSince1970: 1_700_000_000)

private let emptyTurnLine = OpenCodeTurnLine(
    agent: nil,
    providerID: nil,
    modelID: nil,
    variant: nil,
    tokensPerSecond: nil
)

private func time(_ interval: TimeInterval) -> Date {
    fixtureDate.addingTimeInterval(interval)
}

private func conversation(
    entries: [OpenCodeConversationEntry] = [],
    messages: [OpenCodeMessageFact] = [],
    replyFooters: [OpenCodeReplyFooter] = [],
    revertedAt: String? = nil,
    running: Bool = false
) -> OpenCodeConversationState {
    OpenCodeConversationState(
        entries: entries,
        messages: messages,
        replyFooters: replyFooters,
        revertedAt: revertedAt,
        bottom: OpenCodeBottomState(running: running)
    )
}

private func fact(
    _ id: String,
    _ kind: OpenCodeMessageKind,
    created: Date = fixtureDate,
    assistantCompleted: Date? = nil,
    compaction: OpenCodeCompactionFact? = nil
) -> OpenCodeMessageFact {
    OpenCodeMessageFact(
        id: id, kind: kind, created: created,
        assistantCompleted: assistantCompleted, compaction: compaction
    )
}

private func entry(
    _ messageID: String,
    _ ordinal: Int,
    _ kind: OpenCodeConversationEntry.Kind,
    created: Date? = nil
) -> OpenCodeConversationEntry {
    OpenCodeConversationEntry(
        id: "\(messageID):\(ordinal)", messageID: messageID, kind: kind, created: created
    )
}

private func tool(state: OpenCodeToolSummary.State) -> OpenCodeToolSummary {
    OpenCodeToolSummary(
        toolID: "tool_1", name: "bash", display: .shell,
        summary: "npm test", state: state
    )
}

private func roundTrip<T: Codable & Equatable>(_ value: T) throws -> T {
    try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
}
