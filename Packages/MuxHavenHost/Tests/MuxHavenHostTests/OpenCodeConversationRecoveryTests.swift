import Foundation
import MuxHavenCore
@testable import MuxHavenHost
import Testing

/// Task 4B observational regressions. Part A compiles against the pre-4B
/// projection so the behavioural failures are visible before the recovery seam
/// exists. Part B (below) exercises the ticketed read API.
struct OpenCodeConversationRecoveryTests {
    @Test(arguments: [false, true])
    func explicitConversationRestorationUsesCompatibleTabsOnly(changedStorage: Bool) throws {
        var launch = OpenCodeLaunchContext(workingDirectory: "/fixture/project", home: "/fixture/home")
        launch.profile = .v2_1_4
        launch.reportedVersion = "2.2.5"
        let first = HarnessSessionID("ses_first"), second = HarnessSessionID("ses_second"), target = HarnessSessionID("ses_target")
        let saved = try HostConversationRestoration(launch: launch, configuration: nil,
            tabs: [second, first], selected: first)
        if changedStorage { launch.dataHome = "/fixture/other-data" }
        let restored = try PersistentTerminalHost.conversationRestoration(
            for: OpenCodeResumeContext(sessionID: target, launch: launch), saved: saved)
        #expect(restored.selected == target)
        #expect(restored.tabs == (changedStorage ? [target] : [second, first, target]))
        #expect(restored.launch == launch)
    }

    private let selectedSession = HarnessSessionID("ses_root")
    private let family: Set<String> = ["ses_root", "ses_child"]

    // MARK: - Part A: invalidation-only transcript events

    @Test func nonresidentTranscriptEventsCreateNoRows() throws {
        var projection = try makeProjection()
        var consumer = ConsumerConversationState(sessionID: selectedSession)

        for event in [
            textDeltaJSON("evt_text_delta", messageID: "msg_absent", ordinal: 0, delta: "A"),
            textEndedJSON("evt_text_end", messageID: "msg_absent_end", ordinal: 0, text: "B"),
            reasoningDeltaJSON("evt_reasoning_delta", messageID: "msg_absent_reasoning", ordinal: 0, delta: "C"),
            reasoningEndedJSON("evt_reasoning_end", messageID: "msg_absent_reasoning_end", ordinal: 0, text: "D"),
            toolInputStartedJSON("evt_tool", messageID: "msg_absent_tool", toolID: "tool_absent", name: "shell")
        ] {
            consumer.apply(projection.apply(try testEvent(event)))
        }
        consumer.apply(projection.flush())

        #expect(projection.state.messages.isEmpty)
        #expect(projection.state.entries.isEmpty)
        #expect(projection.state.replyFooters.isEmpty)
        #expect(consumer.state.messages.isEmpty)
        #expect(consumer.state.entries.isEmpty)
    }

    @Test func unknownArtifactEventsCreateNoRowsCapabilitiesOrOutcomes() throws {
        var projection = try makeProjection()
        var consumer = ConsumerConversationState(sessionID: selectedSession)
        // Public 2.2.5 adds artifact event definitions. They are outside the consumed
        // transcript families: an unknown artifact cannot reach the typed decoder, so it
        // cannot create a row, dirty a resident message, request a read or fabricate status.
        for type in ["session.artifact.created", "session.artifact.updated",
                     "session.artifact.content.delta", "artifact.progress"] {
            let envelope = """
            {"id":"evt_artifact","created":1,"type":"\(type)","data":{"sessionID":"\(selectedSession.rawValue)","id":"artifact_fixture"}}
            """
            #expect(OpenCodeV2Decoding.event(Data(envelope.utf8)) == nil)
        }
        consumer.apply(projection.flush())
        #expect(projection.state.messages.isEmpty)
        #expect(projection.state.entries.isEmpty)
        #expect(consumer.state.messages.isEmpty)
        #expect(consumer.state.bottom.permission == nil)
        #expect(consumer.state.bottom.form == nil)
        #expect(consumer.state.replyFooters.isEmpty)
    }

    @Test func rawOrdinalsNeverMutateAuthoritativeParts() throws {
        var projection = try makeProjection()
        var consumer = ConsumerConversationState(sessionID: selectedSession)
        consumer.apply(projection.applyPage(try testPage([
            assistantJSON("msg_a", created: 1, parts: [
                textPart("HTTP text 0"),
                reasoningPart("HTTP reasoning 1"),
                textPart("HTTP text 2")
            ]),
            idleJSON("msg_idle", created: 2)
        ]), older: false))
        let baseline = projection.state

        for event in [
            textDeltaJSON("evt_join_text", messageID: "msg_a", ordinal: 0, delta: " RAW"),
            reasoningDeltaJSON("evt_join_reasoning", messageID: "msg_a", ordinal: 1, delta: " RAW"),
            reasoningEndedJSON("evt_join_reasoning_end", messageID: "msg_a", ordinal: 0, text: "RAW"),
            textEndedJSON("evt_join_text_end", messageID: "msg_a", ordinal: 1, text: "RAW")
        ] {
            consumer.apply(projection.apply(try testEvent(event)))
        }
        consumer.apply(projection.flush())

        #expect(projection.state.entries == baseline.entries)
        #expect(projection.state.messages == baseline.messages)
        #expect(projection.state.replyFooters == baseline.replyFooters)
        #expect(consumer.state.entries == baseline.entries)
        #expect(projection.state.replyText(through: "msg_idle") == "HTTP text 0\nHTTP text 2")
    }

    @Test func replayedTranscriptAfterManyEventsNeverAppends() throws {
        var projection = try makeProjection()
        var consumer = ConsumerConversationState(sessionID: selectedSession)
        consumer.apply(projection.applyPage(try testPage([
            userJSON("msg_u", "question", created: 1),
            assistantJSON("msg_a", created: 2, parts: [textPart("HTTP base")]),
            idleJSON("msg_idle", created: 3)
        ]), older: false))
        let baseline = projection.state

        let oldReplay = try testEvent(textDeltaJSON(
            "evt_old_replay", messageID: "msg_a", ordinal: 0, delta: " OLD"
        ))
        consumer.apply(projection.apply(oldReplay))
        for index in 0..<5000 {
            consumer.apply(projection.apply(try testEvent(retryJSON(
                "evt_replay_\(index)", messageID: "msg_a", attempt: index
            ))))
        }
        consumer.apply(projection.apply(oldReplay))
        consumer.apply(projection.flush())

        #expect(projection.state.entries == baseline.entries)
        #expect(projection.state.messages == baseline.messages)
        #expect(consumer.state.entries == baseline.entries)
        #expect(projection.state.replyText(through: "msg_idle") == "HTTP base")

        // A later authoritative page must still publish healthy new rows.
        consumer.apply(projection.applyPage(try testPage([
            userJSON("msg_u", "question", created: 1),
            assistantJSON("msg_a", created: 2, parts: [textPart("HTTP base")]),
            idleJSON("msg_idle", created: 3),
            assistantJSON("msg_b", created: 4, parts: [textPart("healthy")])
        ]), older: false))
        #expect(projection.state.messages.map(\.id) == ["msg_u", "msg_a", "msg_idle", "msg_b"])
        #expect(consumer.state.entries.contains { entry in
            entry.id == "msg_b:0" && entry.kind == .text("healthy")
        })
    }

    @Test func oversizedIdentifierIsVisiblyOmitted() throws {
        let hugeID = "msg_" + String(repeating: "x", count: 128 << 10)
        var projection = try makeProjection(maxTextBytes: 64 << 10)
        var consumer = ConsumerConversationState(sessionID: selectedSession)
        consumer.apply(projection.applyPage(try testPage([
            userJSON("msg_u", "question", created: 1),
            assistantJSON(hugeID, created: 2, parts: []),
            assistantJSON("msg_empty", created: 3, parts: [])
        ], next: nil), older: false))

        #expect(!projection.state.messages.contains { $0.id == hugeID })
        #expect(projection.state.messages.map(\.id) == ["msg_u", "msg_empty"])
        #expect(projection.state.syncReasons.contains(.locallyOmitted))
        #expect(consumer.state.messages.map(\.id) == ["msg_u", "msg_empty"])
        #expect(consumer.state.syncReasons.contains(.locallyOmitted))
        #expect(projection.flush().isEmpty)

        // Ordinary updates cannot repeatedly reread an omitted nonresident row.
        let reread = projection.receive(try testEvent(textDeltaJSON(
            "evt_omitted_row", messageID: hugeID, ordinal: 0, delta: "more"
        )))
        #expect(reread.read == nil)
        #expect(reread.updates.isEmpty)
    }

    @Test func recentPageWithoutOverlapFailsClosed() throws {
        var projection = try makeProjection()
        var consumer = ConsumerConversationState(sessionID: selectedSession)
        consumer.apply(projection.applyPage(try testPage([
            userJSON("msg_u", "question", created: 1),
            assistantJSON("msg_a", created: 2, parts: [textPart("base")])
        ]), older: false))
        let baseline = projection.state

        consumer.apply(projection.applyPage(try testPage([
            assistantJSON("msg_x1", created: 8, parts: [textPart("unrelated")]),
            assistantJSON("msg_x2", created: 9, parts: [textPart("unrelated")])
        ], next: nil), older: false))

        #expect(projection.state.messages == baseline.messages)
        #expect(projection.state.entries == baseline.entries)
        #expect(consumer.state.messages == baseline.messages)
        #expect(projection.state.syncReasons.contains(.recovering))
    }

    @Test func minimumBudgetIsRejected() throws {
        // 64 control + 64 reserved read-ticket slot + 8 session bytes.
        #expect(throws: OpenCodeConversationProjectionError.localBudgetTooSmall(minimumBytes: 136)) {
            _ = try OpenCodeConversationProjection.create(
                session: selectedSession, family: family, maxMessages: 300, maxTextBytes: 0
            )
        }
        #expect(throws: OpenCodeConversationProjectionError.localBudgetTooSmall(minimumBytes: 136)) {
            _ = try OpenCodeConversationProjection.create(
                session: selectedSession, family: family, maxMessages: 0, maxTextBytes: 1024
            )
        }
    }

    @Test func executionEndNeverFabricatesIdleOrFooter() throws {
        var projection = try makeProjection()
        _ = projection.applyPage(try testPage([
            userJSON("msg_u", "question", created: 1),
            assistantJSON("msg_a", created: 2, completed: 3, parts: [textPart("answer")])
        ]), older: false)

        _ = projection.apply(try testEvent("""
        {"id":"evt_done","created":4,"type":"session.execution.succeeded","data":{"sessionID":"ses_root"}}
        """))
        #expect(projection.state.messages.allSatisfy { $0.kind != .idle })
        #expect(projection.state.replyFooters.isEmpty)
        #expect(!projection.state.bottom.running)

        // Execution end discovers the separate idle message only by page read.
        let idleRead = try projection.beginRead(
            target: .window, generation: 1, subscriptionGeneration: 0
        )
        _ = projection.finishRead(
            ticket: idleRead,
            result: .window(try testPage([
                userJSON("msg_u", "question", created: 1),
                assistantJSON("msg_a", created: 2, completed: 3, parts: [textPart("answer")]),
                idleJSON("msg_idle", created: 4)
            ], next: nil))
        )
        #expect(projection.state.messages.map(\.kind) == [.user, .assistant, .idle])
        #expect(projection.state.replyFooters.count == 1)

        // Shutdown has no idle marker and must not invent one.
        var shutdown = try makeProjection()
        _ = shutdown.applyPage(try testPage([
            userJSON("msg_u", "question", created: 1),
            assistantJSON("msg_a", created: 2, completed: 3, parts: [textPart("answer")])
        ], next: nil), older: false)
        _ = shutdown.apply(try testEvent("""
        {"id":"evt_shutdown","created":5,"type":"session.execution.interrupted",
         "data":{"sessionID":"ses_root","reason":"shutdown"}}
        """))
        let shutdownRead = try shutdown.beginRead(
            target: .window, generation: 1, subscriptionGeneration: 0
        )
        _ = shutdown.finishRead(
            ticket: shutdownRead,
            result: .window(try testPage([
                userJSON("msg_u", "question", created: 1),
                assistantJSON("msg_a", created: 2, completed: 3, parts: [textPart("answer")])
            ], next: nil))
        )
        #expect(shutdown.state.messages.allSatisfy { $0.kind != .idle })
        #expect(shutdown.state.replyFooters.isEmpty)
    }

    @Test func nonresidentRevertBoundaryWithholdsAllRows() throws {
        var projection = try makeProjection()
        _ = projection.applyPage(try testPage([
            userJSON("msg_u", "question", created: 1),
            assistantJSON("msg_a", created: 2, parts: [textPart("answer")]),
            idleJSON("msg_idle", created: 3)
        ]), older: false)

        _ = projection.apply(try testEvent(revertStagedJSON(
            "evt_revert_missing", messageID: "msg_missing"
        )))

        #expect(projection.state.revertedAt == "msg_missing")
        #expect(projection.state.messages.isEmpty)
        #expect(projection.state.entries.isEmpty)
        #expect(projection.state.replyFooters.isEmpty)
        #expect(projection.state.replyText(through: nil) == nil)
    }

    @Test func toolBodiesAreNeverRetained() throws {
        let body = "TOOL_BODY_SENTINEL_4B"
        var projection = try makeProjection()
        _ = projection.applyPage(try testPage([
            assistantJSON("msg_tool", created: 1, parts: [
                toolPart("tool_1", name: "shell", command: "ls", body: body)
            ])
        ]), older: false)

        let encoded = String(decoding: try JSONEncoder().encode(projection.state), as: UTF8.self)
        #expect(!encoded.contains(body))
        #expect(projection.state.entries.contains {
            if case .tool(let summary) = $0.kind {
                return summary.toolID == "tool_1" && summary.summary == "ls"
            }
            return false
        })
    }

    // MARK: - Part B: authoritative replacements and ticketed reads

    @Test func authoritativeMessageReplacementKeepsNeighboursCopyAndFooterCoherent() throws {
        var projection = try makeProjection()
        var consumer = ConsumerConversationState(sessionID: selectedSession)
        consumer.apply(projection.applyPage(try testPage([
            userJSON("msg_u", "question", created: 1),
            assistantJSON("msg_a", created: 2, completed: 3, parts: [textPart("initial answer")]),
            idleJSON("msg_idle", created: 4),
            userJSON("msg_u2", "follow-up", created: 5),
            assistantJSON("msg_a2", created: 6, completed: 7, parts: [textPart("later answer")])
        ]), older: false))
        consumer.apply(projection.apply(try testEvent(
            #"{"id":"evt_running","created":8,"type":"session.execution.started","data":{"sessionID":"ses_root"}}"#
        )))
        #expect(consumer.state.bottom.running)

        let ticket = try projection.beginRead(
            target: .message("msg_a"), generation: 1, subscriptionGeneration: 0
        )
        let replacement = try testMessage(assistantJSON(
            "msg_a", created: 2, completed: 3.5, parts: [textPart("updated answer")]
        ))
        let outcome = projection.finishRead(ticket: ticket, result: .message(replacement))
        guard case .applied(let updates, let dirty, let followUp) = outcome else {
            Issue.record("expected the replacement to apply")
            return
        }
        consumer.apply(updates)

        #expect(!dirty)
        #expect(followUp == nil)
        #expect(projection.state.messages.map(\.id) == [
            "msg_u", "msg_a", "msg_idle", "msg_u2", "msg_a2"
        ])
        #expect(consumer.state.messages.map(\.id) == projection.state.messages.map(\.id))
        #expect(projection.state.entries.map(\.id) == [
            "msg_u:0", "msg_a:0", "msg_u2:0", "msg_a2:0"
        ])
        #expect(consumer.state.entries == projection.state.entries)
        #expect(entry(id: "msg_a:0", in: projection.state)?.kind == .text("updated answer"))
        #expect(entry(id: "msg_a2:0", in: projection.state)?.kind == .text("later answer"))
        #expect(projection.state.replyText(through: "msg_idle") == "updated answer")
        #expect(consumer.state.replyText(through: "msg_idle") == "updated answer")
        let footer = try #require(projection.state.replyFooters.first)
        #expect(footer.lastEntryID == "msg_a:0")
        #expect(footer.nextMessageID == "msg_u2")
        #expect(consumer.state.replyFooters == projection.state.replyFooters)
        #expect(consumer.state.bottom.running)
    }

    @Test func residentInvalidationReadTicketConsumesDirtyAndAllowsOneFollowUp() throws {
        var projection = try makeProjection()
        var consumer = ConsumerConversationState(sessionID: selectedSession)
        consumer.apply(projection.applyPage(try testPage([
            userJSON("msg_u", "question", created: 1),
            assistantJSON("msg_a", created: 2, parts: [textPart("HTTP base")]),
            idleJSON("msg_idle", created: 3)
        ]), older: false))

        let firstInvalidation = projection.receive(try testEvent(textDeltaJSON(
            "evt_ticket_dirty", messageID: "msg_a", ordinal: 0, delta: " RAW"
        )))
        consumer.apply(firstInvalidation.updates)
        #expect(firstInvalidation.read == .message("msg_a"))
        #expect(projection.state.syncReasons.contains(.recovering))
        #expect(consumer.state.syncReasons.contains(.recovering))

        let ticket = try projection.beginRead(
            target: .message("msg_a"), generation: 1, subscriptionGeneration: 0
        )
        #expect(throws: OpenCodeConversationProjectionError.readAlreadyInFlight) {
            try projection.beginRead(
                target: .window, generation: 1, subscriptionGeneration: 0
            )
        }

        let during = projection.receive(try testEvent(textDeltaJSON(
            "evt_ticket_during", messageID: "msg_a", ordinal: 0, delta: " LATE"
        )))
        consumer.apply(during.updates)
        #expect(during.read == nil)
        #expect(projection.state.syncReasons.contains(.recovering))

        let first = projection.finishRead(
            ticket: ticket,
            result: .message(try testMessage(assistantJSON(
                "msg_a", created: 2, parts: [textPart("HTTP first")]
            )))
        )
        guard case .applied(let firstUpdates, let firstDirty, let firstFollowUp) = first else {
            Issue.record("expected the first replacement to apply")
            return
        }
        consumer.apply(firstUpdates)
        #expect(firstDirty)
        #expect(firstFollowUp == .message("msg_a"))
        #expect(entry(id: "msg_a:0", in: projection.state)?.kind == .text("HTTP first"))
        #expect(consumer.state.entries == projection.state.entries)
        #expect(projection.state.syncReasons.contains(.recovering))

        let followUp = try projection.beginRead(
            target: try #require(firstFollowUp), generation: 1, subscriptionGeneration: 0
        )
        let duringFollowUp = projection.receive(try testEvent(toolInputStartedJSON(
            "evt_ticket_follow_up", messageID: "msg_a", toolID: "tool_late", name: "shell"
        )))
        consumer.apply(duringFollowUp.updates)
        let second = projection.finishRead(
            ticket: followUp,
            result: .message(try testMessage(assistantJSON(
                "msg_a", created: 2, parts: [textPart("HTTP second")]
            )))
        )
        guard case .applied(let secondUpdates, let secondDirty, let secondFollowUp) = second else {
            Issue.record("expected the follow-up replacement to apply")
            return
        }
        consumer.apply(secondUpdates)
        #expect(secondDirty)
        #expect(secondFollowUp == nil)
        #expect(entry(id: "msg_a:0", in: projection.state)?.kind == .text("HTTP second"))
        #expect(consumer.state.entries == projection.state.entries)
        #expect(projection.state.syncReasons.contains(.recovering))
    }

    @Test func explicitRefreshSuppliesANewRoundAfterTheFollowUpAllowance() throws {
        var projection = try makeProjection()
        _ = projection.applyPage(try testPage([
            userJSON("msg_u", "question", created: 1),
            assistantJSON("msg_a", created: 2, parts: [textPart("HTTP base")])
        ]), older: false)

        _ = projection.receive(try testEvent(textDeltaJSON(
            "evt_refresh_first", messageID: "msg_a", ordinal: 0, delta: " x"
        )))
        let ticket = try projection.beginRead(
            target: .message("msg_a"), generation: 1, subscriptionGeneration: 0
        )
        _ = projection.receive(try testEvent(textDeltaJSON(
            "evt_refresh_during_first", messageID: "msg_a", ordinal: 0, delta: " y"
        )))
        let first = projection.finishRead(
            ticket: ticket,
            result: .message(try testMessage(assistantJSON(
                "msg_a", created: 2, parts: [textPart("first")]
            )))
        )
        guard case .applied(_, _, let followUp) = first else {
            Issue.record("expected the first read to apply")
            return
        }
        #expect(followUp == .message("msg_a"))

        let followUpTicket = try projection.beginRead(
            target: try #require(followUp), generation: 1, subscriptionGeneration: 0
        )
        #expect(projection.requestRefresh(generation: 1) == nil)
        _ = projection.receive(try testEvent(textDeltaJSON(
            "evt_refresh_during_follow_up", messageID: "msg_a", ordinal: 0, delta: " z"
        )))
        let second = projection.finishRead(
            ticket: followUpTicket,
            result: .message(try testMessage(assistantJSON(
                "msg_a", created: 2, parts: [textPart("second")]
            )))
        )
        guard case .applied(_, let dirty, let refreshRound) = second else {
            Issue.record("expected the follow-up to apply")
            return
        }
        #expect(dirty)
        #expect(refreshRound == .window)
        // The click already queued the refresh round; no second click is needed
        // (and another click while it is pending is coalesced).
        #expect(projection.requestRefresh(generation: 1) == nil)

        let refresh = try projection.beginRead(
            target: try #require(refreshRound), generation: 1, subscriptionGeneration: 0
        )
        let refreshed = projection.finishRead(
            ticket: refresh,
            result: .window(try testPage([
                userJSON("msg_u", "question", created: 1),
                assistantJSON("msg_a", created: 2, parts: [textPart("refreshed")])
            ]))
        )
        guard case .applied(_, let refreshedDirty, let refreshedFollowUp) = refreshed else {
            Issue.record("expected the explicit refresh to apply")
            return
        }
        #expect(!refreshedDirty)
        #expect(refreshedFollowUp == nil)
        #expect(entry(id: "msg_a:0", in: projection.state)?.kind == .text("refreshed"))
    }

    @Test func failedReadKeepsDirtyEvidenceAndRefreshRetries() throws {
        var projection = try makeProjection()
        var consumer = ConsumerConversationState(sessionID: selectedSession)
        consumer.apply(projection.applyPage(try testPage([
            userJSON("msg_u", "question", created: 1),
            assistantJSON("msg_a", created: 2, parts: [textPart("HTTP base")]),
            idleJSON("msg_idle", created: 3)
        ]), older: false))
        let baseline = projection.state.entries

        _ = projection.receive(try testEvent(textDeltaJSON(
            "evt_failed_read", messageID: "msg_a", ordinal: 0, delta: " RAW"
        )))
        let ticket = try projection.beginRead(
            target: .message("msg_a"), generation: 1, subscriptionGeneration: 0
        )
        let failure = projection.finishRead(ticket: ticket, result: .failure)
        guard case .failed(let failureUpdates, let failureDirty) = failure else {
            Issue.record("expected a typed failed read")
            return
        }
        consumer.apply(failureUpdates)
        #expect(failureDirty)
        #expect(projection.state.entries == baseline)
        #expect(consumer.state.entries == baseline)
        #expect(projection.state.syncReasons.contains(.readFailed))
        #expect(projection.state.syncReasons.contains(.recovering))
        #expect(consumer.state.syncReasons.contains(.readFailed))

        #expect(projection.requestRefresh(generation: 1) == .window)
        #expect(projection.requestRefresh(generation: 1) == nil)
        let refresh = try projection.beginRead(
            target: .window, generation: 1, subscriptionGeneration: 0
        )
        let refreshed = projection.finishRead(
            ticket: refresh,
            result: .window(try testPage([
                userJSON("msg_u", "question", created: 1),
                assistantJSON("msg_a", created: 2, parts: [textPart("HTTP refreshed")]),
                idleJSON("msg_idle", created: 3)
            ]))
        )
        guard case .applied(let refreshUpdates, let refreshDirty, let refreshFollowUp) = refreshed else {
            Issue.record("expected the explicit refresh to apply")
            return
        }
        consumer.apply(refreshUpdates)
        #expect(!refreshDirty)
        #expect(refreshFollowUp == nil)
        #expect(!projection.state.syncReasons.contains(.readFailed))
        #expect(!projection.state.syncReasons.contains(.recovering))
        #expect(entry(id: "msg_a:0", in: projection.state)?.kind == .text("HTTP refreshed"))
        #expect(consumer.state.entries == projection.state.entries)
    }

    @Test func staleGenerationEvictionAndRevertTicketsCannotApplyLateResults() throws {
        var generation = try makeProjection(selectionGeneration: 7)
        let ticket = try generation.beginRead(
            target: .window, generation: 7, subscriptionGeneration: 0
        )
        _ = generation.updateSelectionGeneration(8)
        let staleGeneration = generation.finishRead(
            ticket: ticket,
            result: .window(try testPage([
                assistantJSON("msg_late", created: 2, parts: [textPart("late")])
            ]))
        )
        #expect(staleGeneration == .stale)
        #expect(generation.state.messages.isEmpty)
        #expect(throws: OpenCodeConversationProjectionError.generationMismatch) {
            try generation.beginRead(
                target: .window, generation: 7, subscriptionGeneration: 0
            )
        }
        #expect(generation.requestRefresh(generation: 7) == nil)
        #expect(generation.requestRefresh(generation: 8) == .window)

        var eviction = try makeProjection(maxMessages: 1)
        _ = eviction.applyPage(try testPage([
            assistantJSON("msg_a", created: 2, parts: [textPart("answer")])
        ]), older: false)
        #expect(eviction.state.messages.map(\.id) == ["msg_a"])
        let evictionTicket = try eviction.beginRead(
            target: .message("msg_a"), generation: 1, subscriptionGeneration: 0
        )
        _ = eviction.applyPage(try testPage([
            assistantJSON("msg_a", created: 2, parts: [textPart("answer")]),
            idleJSON("msg_idle", created: 3)
        ]), older: false)
        #expect(eviction.state.messages.map(\.id) == ["msg_idle"])
        let lateEviction = eviction.finishRead(
            ticket: evictionTicket,
            result: .message(try testMessage(assistantJSON(
                "msg_a", created: 2, parts: [textPart("late")]
            )))
        )
        #expect(lateEviction == .stale)

        var revert = try makeProjection()
        _ = revert.applyPage(try testPage([
            userJSON("msg_u", "question", created: 1),
            assistantJSON("msg_a", created: 2, parts: [textPart("answer")]),
            idleJSON("msg_idle", created: 3),
            userJSON("msg_u2", "follow-up", created: 4),
            assistantJSON("msg_a2", created: 5, parts: [textPart("later")])
        ]), older: false)
        let revertTicket = try revert.beginRead(
            target: .message("msg_a"), generation: 1, subscriptionGeneration: 0
        )
        _ = revert.apply(try testEvent(revertStagedJSON(
            "evt_ticket_revert", messageID: "msg_u2"
        )))
        #expect(revert.state.messages.map(\.id) == ["msg_u", "msg_a", "msg_idle"])
        let lateRevert = revert.finishRead(
            ticket: revertTicket,
            result: .message(try testMessage(assistantJSON(
                "msg_a", created: 2, parts: [textPart("late")]
            )))
        )
        #expect(lateRevert == .stale)
        #expect(entry(id: "msg_a:0", in: revert.state)?.kind == .text("answer"))
    }

    @Test func discoveryDirtySurvivesPageAndGetsOneWindowFollowUp() throws {
        let transcripts: [(label: String, event: String)] = [
            (
                "text end",
                textEndedJSON(
                    "evt_absent_end", messageID: "msg_absent", ordinal: 0, text: "ended"
                )
            ),
            (
                "tool update",
                toolInputStartedJSON(
                    "evt_absent_tool", messageID: "msg_absent", toolID: "tool_absent", name: "shell"
                )
            )
        ]

        for transcript in transcripts {
            let capturedPage = try testPage([
                userJSON("msg_u", "question", created: 1),
                assistantJSON("msg_a", created: 2, parts: [textPart("HTTP old")]),
                idleJSON("msg_idle", created: 3)
            ])
            var projection = try makeProjection()
            var consumer = ConsumerConversationState(sessionID: selectedSession)
            consumer.apply(projection.applyPage(capturedPage, older: false))

            let discovery = try projection.beginRead(
                target: .window, generation: 1, subscriptionGeneration: 0
            )
            let mutation = projection.receive(try testEvent(transcript.event))
            consumer.apply(mutation.updates)
            let first = projection.finishRead(ticket: discovery, result: .window(capturedPage))
            guard case .applied(let firstUpdates, let firstDirty, let followUp) = first else {
                Issue.record("expected the captured page to apply: \(transcript.label)")
                return
            }
            consumer.apply(firstUpdates)
            #expect(firstDirty, "\(transcript.label)")
            #expect(followUp == .window, "\(transcript.label)")
            #expect(
                consumer.state.messages.map(\.id) == ["msg_u", "msg_a", "msg_idle"],
                "\(transcript.label)"
            )
            #expect(
                !projection.state.messages.contains { $0.id == "msg_absent" },
                "\(transcript.label)"
            )
            #expect(projection.state.syncReasons.contains(.recovering), "\(transcript.label)")

            let followUpRead = try projection.beginRead(
                target: try #require(followUp), generation: 1, subscriptionGeneration: 0
            )
            _ = projection.receive(try testEvent(toolInputStartedJSON(
                "evt_absent_follow_up", messageID: "msg_absent_follow_up",
                toolID: "tool_absent", name: "shell"
            )))
            let updatedPage = try testPage([
                userJSON("msg_u", "question", created: 1),
                assistantJSON("msg_a", created: 2, parts: [textPart("HTTP current")]),
                idleJSON("msg_idle", created: 3)
            ])
            let second = projection.finishRead(ticket: followUpRead, result: .window(updatedPage))
            guard case .applied(let secondUpdates, let secondDirty, let third) = second else {
                Issue.record("expected the follow-up page to apply: \(transcript.label)")
                return
            }
            consumer.apply(secondUpdates)
            #expect(secondDirty, "\(transcript.label)")
            #expect(third == nil, "\(transcript.label)")
            #expect(
                entry(id: "msg_a:0", in: projection.state)?.kind == .text("HTTP current"),
                "\(transcript.label)"
            )
            #expect(consumer.state.entries == projection.state.entries)
            #expect(
                !projection.state.messages.contains { $0.id == "msg_absent_follow_up" },
                "\(transcript.label)"
            )
            #expect(projection.state.syncReasons.contains(.recovering), "\(transcript.label)")
        }
    }

    @Test func foreignSiblingAndOldGenerationEventsCannotDirtyWindow() throws {
        let page = try testPage([
            userJSON("msg_u", "question", created: 1),
            assistantJSON("msg_a", created: 2, parts: [textPart("HTTP base")])
        ])
        var projection = try makeProjection(selectionGeneration: 4)
        var consumer = ConsumerConversationState(sessionID: selectedSession)
        consumer.apply(projection.applyPage(page, older: false))
        let baseline = projection.state

        let read = try projection.beginRead(
            target: .window, generation: 4, subscriptionGeneration: 0
        )
        consumer.apply(projection.receive(try testEvent(textDeltaJSON(
            "evt_sibling", messageID: "msg_sibling", ordinal: 0,
            delta: "no", sessionID: "ses_child"
        ))).updates)
        consumer.apply(projection.receive(try testEvent(textDeltaJSON(
            "evt_foreign", messageID: "msg_foreign", ordinal: 0,
            delta: "no", sessionID: "ses_foreign"
        ))).updates)
        consumer.apply(projection.receive(
            try testEvent(textDeltaJSON(
                "evt_old_generation", messageID: "msg_old", ordinal: 0, delta: "no"
            )),
            selectionGeneration: 3
        ).updates)
        #expect(projection.state == baseline)
        #expect(consumer.state.messages == baseline.messages)

        let completion = projection.finishRead(ticket: read, result: .window(page))
        guard case .applied(let updates, let dirty, let followUp) = completion else {
            Issue.record("expected the window read to apply")
            return
        }
        consumer.apply(updates)
        #expect(!dirty)
        #expect(followUp == nil)
        #expect(consumer.state.messages == baseline.messages)
    }

    @Test func noOverlapRecentPageFailsClosedUntilExplicitRefresh() throws {
        var projection = try makeProjection()
        var consumer = ConsumerConversationState(sessionID: selectedSession)
        consumer.apply(projection.applyPage(try testPage([
            userJSON("msg_u", "question", created: 1),
            assistantJSON("msg_a", created: 2, parts: [textPart("HTTP base")])
        ]), older: false))
        let baseline = projection.state.entries

        let disjointRead = try projection.beginRead(
            target: .window, generation: 1, subscriptionGeneration: 0
        )
        let disjoint = projection.finishRead(
            ticket: disjointRead,
            result: .window(try testPage([
                assistantJSON("msg_disjoint_1", created: 8, parts: [textPart("other")]),
                assistantJSON("msg_disjoint_2", created: 9, parts: [textPart("other")])
            ]))
        )
        guard case .applied(let disjointUpdates, let disjointDirty, let disjointFollowUp) = disjoint else {
            Issue.record("expected a typed fail-closed completion")
            return
        }
        consumer.apply(disjointUpdates)
        #expect(disjointDirty)
        #expect(disjointFollowUp == nil)
        #expect(projection.state.entries == baseline)
        #expect(consumer.state.entries == baseline)
        #expect(projection.state.syncReasons.contains(.recovering))

        #expect(projection.requestRefresh(generation: 1) == .window)
        let refresh = try projection.beginRead(
            target: .window, generation: 1, subscriptionGeneration: 0
        )
        let refreshed = projection.finishRead(
            ticket: refresh,
            result: .window(try testPage([
                userJSON("msg_u", "question", created: 1),
                assistantJSON("msg_a", created: 2, parts: [textPart("HTTP current")]),
                assistantJSON("msg_new", created: 3, parts: [textPart("new")])
            ]))
        )
        guard case .applied(let refreshUpdates, let refreshDirty, let refreshFollowUp) = refreshed else {
            Issue.record("expected the explicit refresh suffix to apply")
            return
        }
        consumer.apply(refreshUpdates)
        #expect(!refreshDirty)
        #expect(refreshFollowUp == nil)
        #expect(projection.state.messages.map(\.id) == ["msg_u", "msg_a", "msg_new"])
        #expect(consumer.state.entries == projection.state.entries)
    }

    @Test func successfulCurrentRefreshClearsPendingNewContent() throws {
        var projection = try makeProjection()
        var consumer = ConsumerConversationState(sessionID: selectedSession)
        consumer.apply(projection.applyPage(try testPage([
            userJSON("msg_u", "question", created: 1),
            assistantJSON("msg_a", created: 2, parts: [textPart("HTTP base")])
        ]), older: false))

        let disjoint = try projection.beginRead(
            target: .window, generation: 1, subscriptionGeneration: 0
        )
        let withheld = projection.finishRead(
            ticket: disjoint,
            result: .window(try testPage([
                assistantJSON("msg_other", created: 8, parts: [textPart("unrelated")])
            ]))
        )
        guard case .applied(let withheldUpdates, let withheldDirty, _) = withheld else {
            Issue.record("expected a typed fail-closed completion")
            return
        }
        consumer.apply(withheldUpdates)
        #expect(withheldDirty)
        #expect(consumer.state.syncReasons.contains(.recovering))

        #expect(projection.requestRefresh(generation: 1) == .window)
        let refresh = try projection.beginRead(
            target: .window, generation: 1, subscriptionGeneration: 0
        )
        let refreshed = projection.finishRead(
            ticket: refresh,
            result: .window(try testPage([
                userJSON("msg_u", "question", created: 1),
                assistantJSON("msg_a", created: 2, parts: [textPart("HTTP current")]),
                assistantJSON("msg_new", created: 3, parts: [textPart("new")])
            ]))
        )
        guard case .applied(let refreshUpdates, let refreshDirty, let refreshFollowUp) = refreshed else {
            Issue.record("expected the explicit refresh suffix to apply")
            return
        }
        consumer.apply(refreshUpdates)
        #expect(!refreshDirty)
        #expect(refreshFollowUp == nil)
        #expect(!projection.state.syncReasons.contains(.recovering))
        #expect(!consumer.state.syncReasons.contains(.recovering))
        #expect(consumer.state == projection.state)
    }

    @Test func eventDrivenEvictionPublishesSnapshotForBothInvalidationAPIs() throws {
        // Hand-audited costs with five-byte IDs and four-byte text: fixed
        // control/ticket 136, each assistant unit 236, each stored key 69,
        // floor 69.
        // Initial retained: 136 + 3*236 + 69 = 913 (msg_x evicted).
        // Dirty msg_c: 913 + 69 - 236 = 746 (msg_a evicted, floor moved).
        // A fixed-width message-read ticket for msg_c consumes that dirty key
        // without adding ticket bytes: 677.
        // Mutating msg_b adds dirty + changed-during-read keys: 815.
        // Mutating msg_c adds dirty + changed keys: 953, evicts msg_b and
        // clears its keys: 579. Finishing the stale ticket clears its own
        // mutation evidence: 510.
        for useEvent in [false, true] {
            let label = useEvent ? "transcript event" : "direct invalidation"
            var projection = try makeProjection(maxMessages: 3, maxTextBytes: 913)
            var consumer = ConsumerConversationState(sessionID: selectedSession)
            consumer.apply(projection.applyPage(try testPage([
                assistantJSON("msg_x", created: 1, parts: [textPart("aaaa")]),
                assistantJSON("msg_a", created: 2, parts: [textPart("aaaa")]),
                assistantJSON("msg_b", created: 3, parts: [textPart("aaaa")]),
                assistantJSON("msg_c", created: 4, parts: [textPart("aaaa")])
            ]), older: false))
            #expect(projection.state.messages.map(\.id) == ["msg_a", "msg_b", "msg_c"], "\(label)")
            #expect(projection.retainedBytes == 913, "\(label)")

            let firstInvalidation = projection.invalidate(messageID: "msg_c")
            consumer.apply(firstInvalidation.updates)
            #expect(consumer.state.messages.map(\.id) == ["msg_b", "msg_c"], "\(label)")
            #expect(projection.retainedBytes == 746, "\(label)")

            let ticket = try projection.beginRead(
                target: .message("msg_c"), generation: 1, subscriptionGeneration: 0
            )
            #expect(projection.retainedBytes == 677, "\(label)")

            let duringRead = projection.receive(try testEvent(textDeltaJSON(
                "evt_eviction_b", messageID: "msg_b", ordinal: 0, delta: "raw"
            )))
            consumer.apply(duringRead.updates)
            #expect(consumer.state.messages.map(\.id) == ["msg_b", "msg_c"], "\(label)")
            #expect(consumer.state.entries == projection.state.entries, "\(label)")
            #expect(projection.retainedBytes == 815, "\(label)")

            let eviction: OpenCodeConversationInvalidation
            if useEvent {
                eviction = projection.receive(try testEvent(textDeltaJSON(
                    "evt_eviction_c", messageID: "msg_c", ordinal: 0, delta: "raw"
                )))
            } else {
                eviction = projection.invalidate(messageID: "msg_c")
            }
            #expect(!eviction.updates.isEmpty, "\(label)")
            consumer.apply(eviction.updates)
            #expect(consumer.state.messages.map(\.id) == ["msg_c"], "\(label)")
            #expect(consumer.state == projection.state, "\(label)")
            #expect(projection.retainedBytes == 579, "\(label)")

            let late = projection.finishRead(
                ticket: ticket,
                result: .message(try testMessage(assistantJSON(
                    "msg_c", created: 4, parts: [textPart("late")]
                )))
            )
            #expect(late == .stale, "\(label)")
            #expect(projection.retainedBytes == 510, "\(label)")
            #expect(consumer.state.messages.map(\.id) == ["msg_c"], "\(label)")
        }
    }

    @Test func fullWindowDiscoveryRefreshAndHistoryReadsPreserveContent() throws {
        // Same hand-audited fixture as windowEvictsByTextBudget: fixed 136
        // (control + session + reserved ticket slot), assistant unit 236,
        // floor 69. [a,b,c] leaves [b,c] and 677 retained bytes.
        let fullBudget = 136 + 3 * 236 + 69
        #expect(fullBudget == 913)
        let evictedBudget = 136 + 2 * 236 + 69
        #expect(evictedBudget == 677)

        var projection = try makeProjection(maxMessages: 3, maxTextBytes: evictedBudget)
        var consumer = ConsumerConversationState(sessionID: selectedSession)
        let currentPage = try testPage([
            assistantJSON("msg_a", created: 1, parts: [textPart("aaaa")]),
            assistantJSON("msg_b", created: 2, parts: [textPart("aaaa")]),
            assistantJSON("msg_c", created: 3, parts: [textPart("aaaa")])
        ])
        consumer.apply(projection.applyPage(currentPage, older: false))
        #expect(projection.retainedBytes == evictedBudget)

        let discovery = try projection.beginRead(
            target: .window, generation: 1, subscriptionGeneration: 0
        )
        // Booking the read preserves every resident row and its content.
        #expect(projection.state.messages.map(\.id) == ["msg_b", "msg_c"])
        #expect(projection.state.entries.map(\.kind) == [.text("aaaa"), .text("aaaa")])
        #expect(projection.retainedBytes == evictedBudget)
        let discoveryOutcome = projection.finishRead(
            ticket: discovery,
            result: .window(try testPage([
                assistantJSON("msg_b", created: 2, parts: [textPart("bbbb")]),
                assistantJSON("msg_c", created: 3, parts: [textPart("cccc")])
            ]))
        )
        guard case .applied(let discoveryUpdates, _, _) = discoveryOutcome else {
            Issue.record("expected the discovery read to apply")
            return
        }
        consumer.apply(discoveryUpdates)
        #expect(projection.state.messages.map(\.id) == ["msg_b", "msg_c"])
        #expect(consumer.state.entries.map(\.kind) == [.text("bbbb"), .text("cccc")])
        #expect(projection.retainedBytes == evictedBudget)
        #expect(consumer.state == projection.state)

        #expect(projection.requestRefresh(generation: 1) == .window)
        let refresh = try projection.beginRead(
            target: .window, generation: 1, subscriptionGeneration: 0
        )
        #expect(projection.retainedBytes == evictedBudget)
        _ = projection.finishRead(ticket: refresh, result: .window(currentPage))
        #expect(projection.state.messages.map(\.id) == ["msg_b", "msg_c"])
        #expect(projection.state.entries.map(\.kind) == [.text("aaaa"), .text("aaaa")])
        #expect(projection.retainedBytes == evictedBudget)

        // History: initial 136 + [a,b,c] 708 + floor 69 + cursor 74 = 987.
        // The read budget also admits incoming msg_old 245 and the still-charged
        // cursor while the message cap evicts newest msg_c: 136 + 245 +
        // 2*236 + 69 + 74 = 996. The committed window keeps [old,a,b] and
        // drops the cursor, for 136 + 245 + 2*236 + 69 = 922.
        let cursor = "older-page"
        let initialHistory = 136 + 3 * 236 + 69 + 64 + cursor.utf8.count
        let historyBudget = 136 + 245 + 2 * 236 + 69 + 64 + cursor.utf8.count
        #expect(initialHistory == 987)
        #expect(historyBudget == 996)
        var history = try makeProjection(maxMessages: 3, maxTextBytes: historyBudget)
        var historyConsumer = ConsumerConversationState(sessionID: selectedSession)
        historyConsumer.apply(history.applyPage(try testPage([
            assistantJSON("msg_x", created: 1, parts: [textPart("aaaa")]),
            assistantJSON("msg_a", created: 2, parts: [textPart("aaaa")]),
            assistantJSON("msg_b", created: 3, parts: [textPart("aaaa")]),
            assistantJSON("msg_c", created: 4, parts: [textPart("aaaa")])
        ], next: cursor), older: false))
        #expect(history.retainedBytes == initialHistory)
        let target = try #require(history.nextOlderReadTarget)
        let historyTicket = try history.beginRead(
            target: target, generation: 1, subscriptionGeneration: 0
        )
        #expect(history.state.messages.map(\.id) == ["msg_a", "msg_b", "msg_c"])
        #expect(history.state.entries.map(\.kind) == [
            .text("aaaa"), .text("aaaa"), .text("aaaa")
        ])
        #expect(history.retainedBytes == initialHistory)
        let historyOutcome = history.finishRead(
            ticket: historyTicket,
            result: .older(try testPage([
                assistantJSON("msg_old", created: 0, parts: [textPart("older")])
            ], next: nil))
        )
        guard case .applied(let historyUpdates, _, _) = historyOutcome else {
            Issue.record("expected the history read to apply")
            return
        }
        historyConsumer.apply(historyUpdates)
        #expect(history.state.messages.map(\.id) == ["msg_old", "msg_a", "msg_b"])
        #expect(history.state.entries.map(\.kind) == [
            .text("older"), .text("aaaa"), .text("aaaa")
        ])
        #expect(history.retainedBytes == 922)
        #expect(history.retainedBytes <= historyBudget)
        #expect(historyConsumer.state == history.state)
    }

    @Test func fullSingleResidentWindowReadPreservesContentAcrossDiscoveryAndRefresh() throws {
        // Round-4 hand-audited costs: the fixed control record includes one
        // 64-byte slot for the projection-stored read ticket (64 control +
        // 8 session + 64 ticket slot = 136). The sole assistant message costs
        // fact 69 + entry 77 + metadata 87 = 233, so the exact budget is 369.
        let control = 64 + selectedSession.rawValue.utf8.count + 64
        let messageUnit = (64 + "msg_a".utf8.count)
            + (64 + "msg_a:0".utf8.count + "msg_a".utf8.count + 1)
            + (64 + "msg_a".utf8.count + 5 + 8 + 5)
        let budget = control + messageUnit
        #expect(control == 136)
        #expect(messageUnit == 233)
        #expect(budget == 369)

        var projection = try makeProjection(maxTextBytes: budget)
        var consumer = ConsumerConversationState(sessionID: selectedSession)
        let page = try testPage([
            assistantJSON("msg_a", created: 1, parts: [textPart("x")])
        ], next: nil)
        consumer.apply(projection.applyPage(page, older: false))
        #expect(projection.state.messages.map(\.id) == ["msg_a"])
        #expect(projection.state.entries.map(\.kind) == [.text("x")])
        #expect(projection.retainedBytes == budget)

        let discovery = try projection.beginRead(
            target: .window, generation: 1, subscriptionGeneration: 0
        )
        // Booking a read must neither omit nor evict the only resident row.
        #expect(projection.state.messages.map(\.id) == ["msg_a"])
        #expect(projection.state.entries.map(\.kind) == [.text("x")])
        #expect(projection.retainedBytes == budget)

        let discoveryOutcome = projection.finishRead(ticket: discovery, result: .window(page))
        guard case .applied(let discoveryUpdates, let discoveryDirty, let discoveryFollowUp)
            = discoveryOutcome else {
            Issue.record("expected the single-resident discovery read to apply: \(discoveryOutcome)")
            return
        }
        consumer.apply(discoveryUpdates)
        #expect(!discoveryDirty)
        #expect(discoveryFollowUp == nil)
        #expect(projection.state.messages.map(\.id) == ["msg_a"])
        #expect(projection.state.entries.map(\.kind) == [.text("x")])
        #expect(consumer.state == projection.state)
        #expect(projection.retainedBytes == budget)

        #expect(projection.requestRefresh(generation: 1) == .window)
        let refresh = try projection.beginRead(
            target: .window, generation: 1, subscriptionGeneration: 0
        )
        #expect(projection.state.messages.map(\.id) == ["msg_a"])
        #expect(projection.state.entries.map(\.kind) == [.text("x")])
        #expect(projection.retainedBytes == budget)

        let refreshOutcome = projection.finishRead(ticket: refresh, result: .window(page))
        guard case .applied(let refreshUpdates, let refreshDirty, let refreshFollowUp)
            = refreshOutcome else {
            Issue.record("expected the explicit refresh to apply: \(refreshOutcome)")
            return
        }
        consumer.apply(refreshUpdates)
        #expect(!refreshDirty)
        #expect(refreshFollowUp == nil)
        #expect(projection.state.messages.map(\.id) == ["msg_a"])
        #expect(projection.state.entries.map(\.kind) == [.text("x")])
        #expect(consumer.state == projection.state)
        #expect(projection.retainedBytes == budget)
    }

    @Test func olderReadReservationKeepsResidentHistoryContent() throws {
        // Round-4 hand-audited costs: control 64 + session 8 + reserved ticket
        // slot 64 = 136. Assistant units: msg_a with five-byte text is 237,
        // msg_b/msg_c with four-byte text are 236 each; the evicted msg_x
        // floor is 69 and the 10-byte older cursor record is 74. The initial
        // page retains 988 bytes. The read budget must also fit the incoming
        // msg_old unit (245) and the resident msg_a/msg_b units while the
        // older cursor is still charged; newest msg_c leaves by the message
        // cap, so 997 admits the page without blanking resident history.
        let control = 64 + selectedSession.rawValue.utf8.count + 64
        func assistantUnit(id: String, textBytes: Int) -> Int {
            (64 + id.utf8.count)
                + (64 + "\(id):0".utf8.count + id.utf8.count + textBytes)
                + (64 + id.utf8.count + 5 + 8 + 5)
        }
        let cursor = "older-page"
        let floor = 64 + "msg_x".utf8.count
        let cursorRecord = 64 + cursor.utf8.count
        let initialRetained = control
            + assistantUnit(id: "msg_a", textBytes: 5)
            + assistantUnit(id: "msg_b", textBytes: 4)
            + assistantUnit(id: "msg_c", textBytes: 4)
            + floor + cursorRecord
        let budget = control
            + assistantUnit(id: "msg_old", textBytes: 5)
            + assistantUnit(id: "msg_a", textBytes: 5)
            + assistantUnit(id: "msg_b", textBytes: 4)
            + floor + cursorRecord
        #expect(control == 136)
        #expect(assistantUnit(id: "msg_a", textBytes: 5) == 237)
        #expect(assistantUnit(id: "msg_b", textBytes: 4) == 236)
        #expect(floor == 69)
        #expect(cursorRecord == 74)
        #expect(initialRetained == 988)
        #expect(budget == 997)

        var history = try makeProjection(maxMessages: 3, maxTextBytes: budget)
        var consumer = ConsumerConversationState(sessionID: selectedSession)
        consumer.apply(history.applyPage(try testPage([
            assistantJSON("msg_x", created: 1, parts: [textPart("aaaa")]),
            assistantJSON("msg_a", created: 2, parts: [textPart("aaaaa")]),
            assistantJSON("msg_b", created: 3, parts: [textPart("aaaa")]),
            assistantJSON("msg_c", created: 4, parts: [textPart("aaaa")])
        ], next: cursor), older: false))
        #expect(history.state.messages.map(\.id) == ["msg_a", "msg_b", "msg_c"])
        #expect(history.state.entries.map(\.kind) == [
            .text("aaaaa"), .text("aaaa"), .text("aaaa")
        ])
        #expect(history.retainedBytes == initialRetained)

        let target = try #require(history.nextOlderReadTarget)
        #expect(target == .older(cursor: cursor))
        let ticket = try history.beginRead(
            target: target, generation: 1, subscriptionGeneration: 0
        )
        // Booking the older read must preserve every resident row's content.
        #expect(history.state.messages.map(\.id) == ["msg_a", "msg_b", "msg_c"])
        #expect(history.state.entries.map(\.kind) == [
            .text("aaaaa"), .text("aaaa"), .text("aaaa")
        ])
        #expect(history.retainedBytes == initialRetained)

        let outcome = history.finishRead(
            ticket: ticket,
            result: .older(try testPage([
                assistantJSON("msg_old", created: 0, parts: [textPart("older")])
            ], next: nil))
        )
        guard case .applied(let updates, let dirty, let followUp) = outcome else {
            Issue.record("expected the older read to apply: \(outcome)")
            return
        }
        consumer.apply(updates)
        #expect(!dirty)
        #expect(followUp == nil)
        // Message-cap eviction removes the newest unit; msg_a stays readable.
        #expect(history.state.messages.map(\.id) == ["msg_old", "msg_a", "msg_b"])
        #expect(history.state.entries.map(\.messageID) == ["msg_old", "msg_a", "msg_b"])
        #expect(history.state.entries.map(\.kind) == [
            .text("older"), .text("aaaaa"), .text("aaaa")
        ])
        #expect(consumer.state == history.state)
        let expectedRetained = control
            + assistantUnit(id: "msg_old", textBytes: 5)
            + assistantUnit(id: "msg_a", textBytes: 5)
            + assistantUnit(id: "msg_b", textBytes: 4)
            + floor
        #expect(expectedRetained == 923)
        #expect(history.retainedBytes == expectedRetained)
        #expect(history.retainedBytes <= budget)
    }

    @Test func largeOlderCursorTicketAddsNoProjectionBytes() throws {
        // The older cursor is charged once where the projection stores it
        // (64 + cursor bytes). The caller's ticket carries the same cursor,
        // but booking the read must not duplicate it inside the projection.
        let control = 2 * 64 + selectedSession.rawValue.utf8.count
        let messageUnit = (64 + "msg_a".utf8.count)
            + (64 + "msg_a:0".utf8.count + "msg_a".utf8.count + 4)
            + (64 + "msg_a".utf8.count + 5 + 8 + 5)
        let cursor = String(repeating: "c", count: 2048)
        let cursorRecord = 64 + cursor.utf8.count
        let budget = control + messageUnit + cursorRecord
        #expect(control == 136)
        #expect(messageUnit == 236)
        #expect(cursorRecord == 2112)
        #expect(budget == 2484)

        var projection = try makeProjection(maxMessages: 2, maxTextBytes: budget)
        _ = projection.applyPage(try testPage([
            assistantJSON("msg_a", created: 1, parts: [textPart("aaaa")])
        ], next: cursor), older: false)
        #expect(projection.state.messages.map(\.id) == ["msg_a"])
        #expect(projection.state.entries.map(\.kind) == [.text("aaaa")])
        #expect(projection.retainedBytes == budget)

        let target = try #require(projection.nextOlderReadTarget)
        #expect(target == .older(cursor: cursor))
        _ = try projection.beginRead(
            target: target, generation: 1, subscriptionGeneration: 0
        )
        #expect(projection.state.messages.map(\.id) == ["msg_a"])
        #expect(projection.state.entries.map(\.kind) == [.text("aaaa")])
        #expect(projection.retainedBytes == budget)
        #expect(projection.nextOlderReadTarget == .older(cursor: cursor))
    }

    @Test func floorAbsentRecentPageUsesAboveFloorOverlapNotHistoryAnchors() throws {
        var projection = try makeProjection(maxMessages: 2)
        var consumer = ConsumerConversationState(sessionID: selectedSession)
        consumer.apply(projection.applyPage(try testPage([
            assistantJSON("msg_a", created: 1, parts: [textPart("a")]),
            assistantJSON("msg_b", created: 2, parts: [textPart("b")]),
            assistantJSON("msg_c", created: 3, parts: [textPart("c")])
        ], next: "older-page"), older: false))
        #expect(projection.state.messages.map(\.id) == ["msg_b", "msg_c"])

        let recent = try projection.beginRead(
            target: .window, generation: 1, subscriptionGeneration: 0
        )
        let outcome = projection.finishRead(
            ticket: recent,
            result: .window(try testPage([
                assistantJSON("msg_b", created: 2, parts: [textPart("current b")]),
                assistantJSON("msg_c", created: 3, parts: [textPart("current c")]),
                assistantJSON("msg_d", created: 4, parts: [textPart("new d")])
            ], next: "older-page"))
        )
        guard case .applied(let updates, _, _) = outcome else {
            Issue.record("expected the above-floor resident overlap to apply")
            return
        }
        consumer.apply(updates)
        #expect(projection.state.messages.map(\.id) == ["msg_c", "msg_d"])
        #expect(consumer.state.messages.map(\.id) == ["msg_c", "msg_d"])
        #expect(consumer.state.entries.contains { $0.id == "msg_d:0" })
        #expect(consumer.state == projection.state)

        var historical = try makeProjection(maxMessages: 2)
        var historicalConsumer = ConsumerConversationState(sessionID: selectedSession)
        historicalConsumer.apply(historical.applyPage(try testPage([
            assistantJSON("msg_a", created: 1, parts: [textPart("a")]),
            assistantJSON("msg_b", created: 2, parts: [textPart("b")]),
            assistantJSON("msg_c", created: 3, parts: [textPart("c")])
        ], next: "older-page"), older: false))
        let olderTarget = try #require(historical.nextOlderReadTarget)
        let older = try historical.beginRead(
            target: olderTarget, generation: 1, subscriptionGeneration: 0
        )
        let olderOutcome = historical.finishRead(
            ticket: older,
            result: .older(try testPage([
                assistantJSON("msg_history_1", created: -2, parts: [textPart("old 1")]),
                assistantJSON("msg_history_2", created: -1, parts: [textPart("old 2")])
            ], next: nil))
        )
        guard case .applied(let olderUpdates, _, _) = olderOutcome else {
            Issue.record("expected explicit history admission")
            return
        }
        historicalConsumer.apply(olderUpdates)
        #expect(historical.state.messages.map(\.id) == ["msg_history_1", "msg_history_2"])
        #expect(historical.requestRefresh(generation: 1) == .window)

        let historicalRecent = try historical.beginRead(
            target: .window, generation: 1, subscriptionGeneration: 0
        )
        let unsafeOutcome = historical.finishRead(
            ticket: historicalRecent,
            result: .window(try testPage([
                assistantJSON("msg_history_1", created: -2, parts: [textPart("old 1")]),
                assistantJSON("msg_history_2", created: -1, parts: [textPart("old 2")]),
                assistantJSON("msg_unsafe_new", created: 9, parts: [textPart("unsafe")])
            ], next: nil))
        )
        guard case .applied(let unsafeUpdates, let unsafeDirty, _) = unsafeOutcome else {
            Issue.record("expected a typed fail-closed completion")
            return
        }
        historicalConsumer.apply(unsafeUpdates)
        #expect(unsafeDirty)
        #expect(historical.state.messages.map(\.id) == ["msg_history_1", "msg_history_2"])
        #expect(historicalConsumer.state.messages.map(\.id) == ["msg_history_1", "msg_history_2"])
        #expect(!historical.state.messages.contains { $0.id == "msg_unsafe_new" })
        #expect(historical.state.syncReasons.contains(.recovering))
    }

    @Test func admissionFloorBlocksReplayAndOlderReadEvictsNewest() throws {
        var projection = try makeProjection(maxMessages: 2)
        var consumer = ConsumerConversationState(sessionID: selectedSession)
        consumer.apply(projection.applyPage(try testPage([
            assistantJSON("msg_a", created: 1, parts: [textPart("a")]),
            assistantJSON("msg_b", created: 2, parts: [textPart("b")]),
            assistantJSON("msg_c", created: 3, parts: [textPart("c")])
        ], next: "older-page"), older: false))

        #expect(projection.state.messages.map(\.id) == ["msg_b", "msg_c"])
        #expect(projection.state.hasOlder)
        #expect(projection.state.syncReasons.contains(.locallyOmitted))

        _ = projection.applyPage(try testPage([
            assistantJSON("msg_a", created: 1, parts: [textPart("a")]),
            assistantJSON("msg_b", created: 2, parts: [textPart("b")]),
            assistantJSON("msg_c", created: 3, parts: [textPart("c")])
        ], next: "older-page"), older: false)
        #expect(projection.state.messages.map(\.id) == ["msg_b", "msg_c"])
        #expect(!projection.state.messages.contains { $0.id == "msg_a" })

        #expect(throws: OpenCodeConversationProjectionError.cursorMismatch) {
            try projection.beginRead(
                target: .older(cursor: "wrong"), generation: 1, subscriptionGeneration: 0
            )
        }
        let olderTarget = try #require(projection.nextOlderReadTarget)
        #expect(olderTarget == .older(cursor: "older-page"))
        let history = try projection.beginRead(
            target: olderTarget, generation: 1, subscriptionGeneration: 0
        )
        let historyOutcome = projection.finishRead(
            ticket: history,
            result: .older(try testPage([
                assistantJSON("msg_a", created: 1, parts: [textPart("a")]),
                assistantJSON("msg_b", created: 2, parts: [textPart("b")]),
                assistantJSON("msg_c", created: 3, parts: [textPart("c")])
            ], next: "older-page"))
        )
        guard case .applied(let historyUpdates, _, let historyFollowUp) = historyOutcome else {
            Issue.record("expected explicit history readmission")
            return
        }
        consumer.apply(historyUpdates)
        #expect(historyFollowUp == nil)
        #expect(projection.state.messages.map(\.id) == ["msg_a", "msg_b"])
        #expect(consumer.state.messages.map(\.id) == ["msg_a", "msg_b"])
        #expect(!projection.state.messages.contains { $0.id == "msg_c" })
        #expect(projection.state.hasOlder)
        #expect(projection.state.syncReasons.contains(.recovering))
        #expect(projection.state.replyText(through: nil) == "b")
    }

    @Test func missingCursorAnchorFailsClosedAndKeepsCursor() throws {
        var projection = try makeProjection()
        _ = projection.applyPage(try testPage([
            userJSON("msg_u", "question", created: 1),
            assistantJSON("msg_a", created: 2, parts: [textPart("answer")])
        ], next: "cursor-before-anchor"), older: false)
        let target = try #require(projection.nextOlderReadTarget)

        let ticket = try projection.beginRead(
            target: target, generation: 1, subscriptionGeneration: 0
        )
        let outcome = projection.finishRead(
            ticket: ticket,
            result: .older(try testPage([], next: nil))
        )
        guard case .applied(let updates, let dirty, let followUp) = outcome else {
            Issue.record("expected a typed withheld completion")
            return
        }
        #expect(dirty)
        #expect(followUp == nil)
        #expect(projection.state.messages.map(\.id) == ["msg_u", "msg_a"])
        #expect(projection.state.syncReasons.contains(.recovering))
        #expect(projection.nextOlderReadTarget == target)
        #expect(updates.allSatisfy { update in
            if case .entries = update { return false }
            return true
        })
    }

    @Test func nonresidentRevertBoundaryWithholdsUntilCurrentContextAndBoundaryPage() throws {
        var projection = try makeProjection()
        let prefixPage = try testPage([
            userJSON("msg_u", "question", created: 1),
            assistantJSON("msg_a", created: 2, completed: 3, parts: [textPart("prefix answer")]),
            idleJSON("msg_idle", created: 4)
        ], next: nil)
        let fullPage = try testPage([
            userJSON("msg_u", "question", created: 1),
            assistantJSON("msg_a", created: 2, completed: 3, parts: [textPart("prefix answer")]),
            idleJSON("msg_idle", created: 4),
            userJSON("msg_u2", "follow-up", created: 5),
            assistantJSON("msg_a2", created: 6, completed: 7, parts: [textPart("later answer")])
        ])
        _ = projection.applyPage(prefixPage, older: false)

        _ = projection.apply(try testEvent(revertStagedJSON(
            "evt_revert_missing", messageID: "msg_u2"
        )))
        #expect(projection.state.messages.isEmpty)
        #expect(projection.state.syncReasons.contains(.recovering))

        let currentContext = OpenCodeV2SessionContext(
            location: OpenCodeLocationContext(
                owner: .session(selectedSession), directory: "/work"
            ),
            revertMessageID: "msg_u2"
        )
        _ = projection.reconcileSessionContext(currentContext)
        #expect(projection.state.revertedAt == "msg_u2")

        // A recent page that lacks the nonresident boundary proves nothing.
        let unclearRead = try projection.beginRead(
            target: .window, generation: 1, subscriptionGeneration: 0
        )
        let unclear = projection.finishRead(
            ticket: unclearRead,
            result: .window(try testPage([
                userJSON("msg_u", "question", created: 1),
                assistantJSON("msg_a", created: 2, completed: 3, parts: [textPart("prefix answer")]),
                idleJSON("msg_idle", created: 4)
            ], next:nil))
        )
        guard case .applied(let unclearUpdates, let unclearDirty, let unclearFollowUp) = unclear else {
            Issue.record("expected the unproven page to be withheld")
            return
        }
        #expect(unclearUpdates.allSatisfy { update in
            if case .entries = update { return false }
            return true
        })
        #expect(unclearDirty)
        #expect(unclearFollowUp == nil)
        #expect(projection.state.messages.isEmpty)
        #expect(projection.state.syncReasons.contains(.recovering))

        // A clear event is only a signal; it cannot remove the current fence.
        _ = projection.apply(try testEvent(
            #"{"id":"evt_revert_clear","created":8,"type":"session.revert.cleared","data":{"sessionID":"ses_root"}}"#
        ))
        #expect(projection.state.revertedAt == "msg_u2")

        // Later Refresh targets current revert context, not a provider action.
        #expect(projection.requestRefresh(generation: 1) == .window)
        let read = try projection.beginRead(
            target: .window, generation: 1, subscriptionGeneration: 0
        )
        let boundaryPage = projection.finishRead(
            ticket: read,
            result: .window(try testPage([
                userJSON("msg_u", "question", created: 1),
                assistantJSON("msg_a", created: 2, completed: 3, parts: [textPart("prefix answer")]),
                idleJSON("msg_idle", created: 4),
                userJSON("msg_u2", "follow-up", created: 5),
                assistantJSON("msg_a2", created: 6, completed: 7, parts: [textPart("later answer")])
            ]))
        )
        guard case .applied(let boundaryUpdates, _, let boundaryFollowUp) = boundaryPage else {
            Issue.record("expected the page with the revert boundary to apply")
            return
        }
        #expect(boundaryFollowUp == nil)
        #expect(projection.state.messages.map(\.id) == ["msg_u", "msg_a", "msg_idle"])
        #expect(!projection.state.messages.contains { $0.id == "msg_u2" })
        // Copy with a nonresident revert boundary refuses rather than exposing
        // text the display may be hiding.
        #expect(projection.state.replyText(through: nil) == nil)
        let prefixFooter = try #require(projection.state.replyFooters.first)
        #expect(prefixFooter.boundaryMessageID == "msg_idle")
        let consumer = ConsumerConversationState(sessionID: selectedSession)
        _ = consumer
        _ = boundaryUpdates

        let clearedContext = OpenCodeV2SessionContext(
            location: currentContext.location,
            revertMessageID: nil
        )
        _ = projection.reconcileSessionContext(clearedContext)
        #expect(projection.state.revertedAt == nil)
        #expect(projection.state.syncReasons.contains(.recovering))
        #expect(projection.requestRefresh(generation: 1) == .window)

        let refresh = try projection.beginRead(
            target: .window, generation: 1, subscriptionGeneration: 0
        )
        let refreshed = projection.finishRead(ticket: refresh, result: .window(fullPage))
        guard case .applied(let refreshedUpdates, let refreshedDirty, let refreshedFollowUp) = refreshed else {
            Issue.record("expected the cleared revert window to reload")
            return
        }
        var consumerAfter = ConsumerConversationState(sessionID: selectedSession)
        consumerAfter.apply(refreshedUpdates)
        #expect(!refreshedDirty)
        #expect(refreshedFollowUp == nil)
        #expect(projection.state.messages.map(\.id) == [
            "msg_u", "msg_a", "msg_idle", "msg_u2", "msg_a2"
        ])
        #expect(projection.state.replyText(through: nil) == "later answer")
        #expect(consumerAfter.state.messages == projection.state.messages)
        #expect(consumerAfter.state.replyFooters == projection.state.replyFooters)
    }

    @Test func retryReusesAssistantIDWithoutOverwritingRetainedParts() throws {
        var projection = try makeProjection()
        _ = projection.applyPage(try testPage([
            userJSON("msg_u", "question", created: 1),
            assistantJSON("msg_a", created: 2, parts: [textPart("attempt one")]),
            idleJSON("msg_idle", created: 3)
        ]), older: false)

        let invalidation = projection.receive(try testEvent(retryJSON(
            "evt_retry_reused", messageID: "msg_a", attempt: 1
        )))
        #expect(invalidation.read == .message("msg_a"))
        #expect(projection.state.entries.map(\.kind) == [.user(text: "question", canRevert: true), .text("attempt one")])

        let ticket = try projection.beginRead(
            target: .message("msg_a"), generation: 1, subscriptionGeneration: 0
        )
        let replaced = projection.finishRead(
            ticket: ticket,
            result: .message(try testMessage(assistantJSON(
                "msg_a", created: 2, parts: [
                    textPart("attempt one"),
                    textPart("attempt two")
                ]
            )))
        )
        guard case .applied(let updates, _, _) = replaced else {
            Issue.record("expected the reused assistant message to replace")
            return
        }
        var consumer = ConsumerConversationState(sessionID: selectedSession)
        consumer.apply(updates)
        #expect(projection.state.entries.map(\.id) == ["msg_u:0", "msg_a:0", "msg_a:1"])
        #expect(projection.state.entries.map(\.kind) == [
            .user(text: "question", canRevert: true),
            .text("attempt one"),
            .text("attempt two")
        ])
        #expect(consumer.state.entries == projection.state.entries)
        #expect(projection.state.replyText(through: "msg_idle") == "attempt one\nattempt two")
    }

    @Test func dirtyBookkeepingGrowthStaysWithinBudgetAndReadsStillComplete() throws {
        let page = try testPage([
            userJSON("msg_u", "question", created: 1),
            assistantJSON("msg_a", created: 2, parts: [textPart("answer")])
        ])
        // Hand-audited page cost: fixed control/ticket 136 + user fact 69 +
        // user entry 84 + assistant fact 69 + assistant entry 82 + turn
        // metadata 87 = 527.
        let pageCost = 136 + 69 + 84 + 69 + 82 + 87
        #expect(pageCost == 527)

        // The page and both changed-during-read bookkeeping records fit; the
        // read-ticket slot is already reserved by the fixed control cost.
        let budget = pageCost + 69 + 69
        #expect(budget == 665)
        var projection = try makeProjection(maxTextBytes: budget)
        _ = projection.applyPage(page, older: false)
        #expect(projection.state.messages.map(\.id) == ["msg_u", "msg_a"])
        #expect(projection.retainedBytes == pageCost)

        _ = projection.receive(try testEvent(textDeltaJSON(
            "evt_over_budget", messageID: "msg_a", ordinal: 0, delta: " raw"
        )))
        // Every mutating call must leave both limits satisfied.
        #expect(projection.retainedBytes <= projection.maximumRetainedBytes)

        // The slot is free and the read still applies.
        let ticket = try projection.beginRead(
            target: .window, generation: 1, subscriptionGeneration: 0
        )
        let outcome = projection.finishRead(ticket: ticket, result: .window(page))
        #expect(outcome != .stale)
        #expect(projection.retainedBytes <= budget)
    }

    @Test func mutationOfAnotherMessageDuringAReadDoesNotDirtyTheReadTarget() throws {
        var projection = try makeProjection()
        _ = projection.applyPage(try testPage([
            userJSON("msg_u", "question", created: 1),
            assistantJSON("msg_a", created: 2, parts: [textPart("HTTP a")]),
            assistantJSON("msg_b", created: 3, parts: [textPart("HTTP b")])
        ]), older: false)

        let ticket = try projection.beginRead(
            target: .message("msg_a"), generation: 1, subscriptionGeneration: 0
        )
        let other = projection.receive(try testEvent(textDeltaJSON(
            "evt_other_during_read", messageID: "msg_b", ordinal: 0, delta: " raw"
        )))
        #expect(other.read == nil)

        let outcome = projection.finishRead(
            ticket: ticket,
            result: .message(try testMessage(assistantJSON(
                "msg_a", created: 2, parts: [textPart("HTTP a current")]
            )))
        )
        guard case .applied(_, _, let followUp) = outcome else {
            Issue.record("expected the read of msg_a to apply: \(outcome)")
            return
        }
        // Only msg_b was mutated while msg_a was read; msg_a must not be
        // re-dirtied and must not receive a follow-up round.
        #expect(followUp == nil)
        #expect(projection.state.syncReasons.contains(.recovering))
        #expect(entry(id: "msg_a:0", in: projection.state)?.kind == .text("HTTP a current"))
    }

    @Test func mismatchedMessageResultClearsTheTicket() throws {
        var projection = try makeProjection()
        _ = projection.applyPage(try testPage([
            userJSON("msg_u", "question", created: 1),
            assistantJSON("msg_a", created: 2, parts: [textPart("answer")]),
            assistantJSON("msg_b", created: 3, parts: [textPart("neighbour")])
        ]), older: false)
        let baseline = projection.state

        let ticket = try projection.beginRead(
            target: .message("msg_a"), generation: 1, subscriptionGeneration: 0
        )
        let mismatch = projection.finishRead(
            ticket: ticket,
            result: .message(try testMessage(assistantJSON(
                "msg_b", created: 3, parts: [textPart("neighbour")]
            )))
        )
        #expect(mismatch == .stale)
        #expect(projection.state.entries == baseline.entries)
        #expect(projection.state.messages == baseline.messages)

        // A rejected result must not latch the single read slot.
        let retry = try projection.beginRead(
            target: .message("msg_a"), generation: 1, subscriptionGeneration: 0
        )
        _ = projection.finishRead(
            ticket: retry,
            result: .message(try testMessage(assistantJSON(
                "msg_a", created: 2, parts: [textPart("current")]
            )))
        )
        #expect(entry(id: "msg_a:0", in: projection.state)?.kind == .text("current"))
    }

    @Test func haltedReadAndGapRemainBoundedAndInvalidateLateResults() throws {
        var projection = try makeProjection(maxTextBytes: 4096)
        var consumer = ConsumerConversationState(sessionID: selectedSession)
        consumer.apply(projection.applyPage(try testPage([
            userJSON("msg_u", "question", created: 1),
            assistantJSON("msg_a", created: 2, parts: [textPart("answer")])
        ]), older: false))
        let baseline = projection.state.entries

        let read = try projection.beginRead(
            target: .message("msg_a"), generation: 1, subscriptionGeneration: 0
        )
        #expect(projection.retainedBytes <= projection.maximumRetainedBytes)
        #expect(throws: OpenCodeConversationProjectionError.readAlreadyInFlight) {
            try projection.beginRead(
                target: .message("msg_a"), generation: 1, subscriptionGeneration: 0
            )
        }

        let gap = projection.markGap()
        guard case .snapshot(_, let gapState) = gap else {
            Issue.record("expected disconnect/overflow to publish a snapshot")
            return
        }
        #expect(gapState.gap)
        #expect(projection.state.entries == baseline)
        #expect(projection.finishRead(
            ticket: read,
            result: .message(try testMessage(assistantJSON(
                "msg_a", created: 2, parts: [textPart("late")]
            )))
        ) == .stale)
        #expect(projection.state.entries == baseline)

        _ = projection.updateSubscriptionGeneration(1)
        let reconnect = try projection.beginRead(
            target: .window, generation: 1, subscriptionGeneration: 1
        )
        let reconnected = projection.finishRead(
            ticket: reconnect,
            result: .window(try testPage([
                userJSON("msg_u", "question", created: 1),
                assistantJSON("msg_a", created: 2, parts: [textPart("answer")])
            ]))
        )
        guard case .applied(let updates, _, _) = reconnected else {
            Issue.record("expected the reconnected window to apply: \(reconnected)")
            return
        }
        consumer.apply(updates)
        #expect(!projection.state.gap)
        #expect(
            consumer.state.entries == baseline,
            "consumer=\(consumer.state.entries.map { ($0.id, String(describing: $0.kind)) }) baseline=\(baseline.map { ($0.id, String(describing: $0.kind)) })"
        )
    }

    @Test func duplicateRetainedKeysAndEmptyRecordsAreChargedInclusively() throws {
        // One assistant message with no visible parts: fact record (64 + 5 id),
        // metadata record (64 + 5 key + 5 agent + 8 provider + 5 model), and
        // the fixed 136-byte control plus reserved read-ticket record.
        let exactCost = 136 + (64 + 5) + (64 + 5 + 5 + 8 + 5)
        #expect(exactCost == 292)

        var fitting = try makeProjection(maxTextBytes: 292)
        _ = fitting.applyPage(try testPage([
            assistantJSON("msg_a", created: 1, parts: [])
        ]), older: false)
        #expect(fitting.state.messages.map(\.id) == ["msg_a"])
        #expect(fitting.retainedBytes == 292)

        var omitted = try makeProjection(maxTextBytes: 291)
        _ = omitted.applyPage(try testPage([
            assistantJSON("msg_a", created: 1, parts: [])
        ]), older: false)
        #expect(omitted.state.messages.map(\.id) == ["msg_a"])
        #expect(omitted.state.entries.isEmpty)
        #expect(omitted.state.syncReasons.contains(.locallyOmitted))
        #expect(omitted.retainedBytes <= 291)
    }

    @Test func exactMinimumBudgetOmitsContentWithoutSpinning() throws {
        let minimum = minimumRetainedBytes
        #expect(minimum == 136)
        var projection = try makeProjection(maxMessages: 2, maxTextBytes: minimum)
        _ = projection.applyPage(try testPage([
            assistantJSON("msg_a", created: 1, parts: [textPart("a")])
        ], next: nil), older: false)

        #expect(projection.state.messages.isEmpty)
        #expect(projection.state.syncReasons.contains(.locallyOmitted))
        #expect(projection.retainedBytes == minimum)
        #expect(projection.flush().isEmpty)
    }

    @Test func largeIDsNeverSpinAndKeepAUsableCursorWithinBudget() throws {
        var projection = try makeProjection(maxMessages: 2, maxTextBytes: 4096)
        let hugeID = "msg_" + String(repeating: "y", count: 4096)
        _ = projection.applyPage(try testPage([
            assistantJSON(hugeID, created: 1, parts: [textPart("huge")]),
            assistantJSON("msg_b", created: 2, parts: [textPart("b")])
        ], next: "cursor"), older: false)

        #expect(!projection.state.messages.contains { $0.id == hugeID })
        #expect(projection.state.messages.map(\.id) == ["msg_b"])
        #expect(projection.state.syncReasons.contains(.locallyOmitted))
        #expect(projection.state.hasOlder)
        #expect(projection.nextOlderReadTarget == .older(cursor: "cursor"))
        #expect(projection.retainedBytes <= 4096)
    }

    // MARK: - Review 1 corrections

    private var minimumRetainedBytes: Int { 2 * 64 + selectedSession.rawValue.utf8.count }

    private func context(revert: String?) -> OpenCodeV2SessionContext {
        OpenCodeV2SessionContext(
            location: OpenCodeLocationContext(owner: .session(selectedSession), directory: "/work"),
            revertMessageID: revert
        )
    }

    @Test func contextOnlyRevertFencesResidentAndChangedBoundaries() throws {
        var projection = try makeProjection()
        _ = projection.applyPage(try testPage([
            userJSON("msg_u1", "first", created: 1),
            assistantJSON("msg_a1", created: 2, parts: [textPart("answer one")]),
            idleJSON("msg_idle1", created: 3),
            userJSON("msg_u2", "second", created: 4),
            assistantJSON("msg_a2", created: 5, parts: [textPart("answer two")]),
            idleJSON("msg_idle2", created: 6)
        ], next: nil), older: false)

        let updates = projection.reconcileSessionContext(context(revert: "msg_u2"))
        #expect(projection.state.revertedAt == "msg_u2")
        #expect(projection.state.messages.map(\.id) == ["msg_u1", "msg_a1", "msg_idle1"])
        #expect(projection.state.entries.map(\.id) == ["msg_u1:0", "msg_a1:0"])
        #expect(projection.state.replyFooters.map(\.boundaryMessageID) == ["msg_idle1"])
        #expect(projection.state.replyText(through: nil) == nil)
        #expect(updates.contains { update in
            if case .snapshot = update { return true }
            return false
        })

        // A changed nonnil boundary must reset the old proof and fence again.
        _ = projection.reconcileSessionContext(context(revert: "msg_u1"))
        #expect(projection.state.revertedAt == "msg_u1")
        #expect(projection.state.messages.isEmpty)
        #expect(projection.state.entries.isEmpty)
        #expect(projection.state.replyText(through: nil) == nil)

        var nonresident = try makeProjection()
        _ = nonresident.applyPage(try testPage([
            userJSON("msg_u1", "first", created: 1),
            assistantJSON("msg_a1", created: 2, parts: [textPart("answer one")])
        ], next: nil), older: false)
        _ = nonresident.reconcileSessionContext(context(revert: "msg_missing"))
        #expect(nonresident.state.revertedAt == "msg_missing")
        #expect(nonresident.state.messages.isEmpty)
        #expect(nonresident.state.entries.isEmpty)
        #expect(nonresident.state.syncReasons.contains(.recovering))
        #expect(nonresident.state.replyText(through: nil) == nil)
    }

    @Test func failClosedRevertBlocksExplicitOlderAdmission() throws {
        var projection = try makeProjection(maxTextBytes: 4096)
        _ = projection.applyPage(try testPage([
            userJSON("msg_u1", "question", created: 1),
            assistantJSON("msg_a1", created: 2, parts: [textPart("answer")])
        ], next: "older-page"), older: false)

        let huge = "msg_" + String(repeating: "x", count: 8192)
        _ = projection.receive(try testEvent(revertStagedJSON(
            "evt_huge_revert", messageID: huge
        )))
        #expect(projection.state.revertedAt == nil)
        #expect(projection.state.messages.isEmpty)
        #expect(projection.state.syncReasons.contains(.locallyOmitted))
        let target = try #require(projection.nextOlderReadTarget)

        let ticket = try projection.beginRead(
            target: target, generation: 1, subscriptionGeneration: 0
        )
        _ = projection.finishRead(
            ticket: ticket,
            result: .older(try testPage([
                userJSON("msg_old", "older", created: 0),
                assistantJSON("msg_old_a", created: 1, parts: [textPart("older answer")])
            ], next: nil))
        )
        // The fence identity was unchargeable; until current context resolves it,
        // history cannot be admitted even by an explicit Load older.
        #expect(projection.state.messages.isEmpty)
        #expect(projection.state.entries.isEmpty)
        #expect(projection.state.replyText(through: nil) == nil)
        #expect(projection.state.syncReasons.contains(.recovering))
    }

    @Test func residentMutationDuringWindowDiscoveryKeepsDirtyAndFollowUp() throws {
        let transcripts: [(label: String, event: String)] = [
            ("text", textEndedJSON(
                "evt_resident_end", messageID: "msg_a", ordinal: 0, text: "ended"
            )),
            ("tool", toolInputStartedJSON(
                "evt_resident_tool", messageID: "msg_a", toolID: "tool_late", name: "shell"
            ))
        ]
        for transcript in transcripts {
            let capturedPage = try testPage([
                userJSON("msg_u", "question", created: 1),
                assistantJSON("msg_a", created: 2, parts: [textPart("HTTP old")]),
                idleJSON("msg_idle", created: 3)
            ])
            var projection = try makeProjection()
            var consumer = ConsumerConversationState(sessionID: selectedSession)
            consumer.apply(projection.applyPage(capturedPage, older: false))

            let ticket = try projection.beginRead(
                target: .window, generation: 1, subscriptionGeneration: 0
            )
            let mutation = projection.receive(try testEvent(transcript.event))
            consumer.apply(mutation.updates)
            let first = projection.finishRead(ticket: ticket, result: .window(capturedPage))
            guard case .applied(let firstUpdates, let firstDirty, let followUp) = first else {
                Issue.record("expected the captured page to apply: \(transcript.label)")
                return
            }
            consumer.apply(firstUpdates)
            #expect(firstDirty, "\(transcript.label)")
            #expect(followUp == .window, "\(transcript.label)")
            #expect(projection.state.syncReasons.contains(.recovering), "\(transcript.label)")
            #expect(consumer.state.syncReasons.contains(.recovering), "\(transcript.label)")
            #expect(
                entry(id: "msg_a:0", in: projection.state)?.kind == .text("HTTP old"),
                "\(transcript.label)"
            )

            let followUpTicket = try projection.beginRead(
                target: try #require(followUp), generation: 1, subscriptionGeneration: 0
            )
            let currentPage = try testPage([
                userJSON("msg_u", "question", created: 1),
                assistantJSON("msg_a", created: 2, parts: [textPart("HTTP current")]),
                idleJSON("msg_idle", created: 3)
            ])
            _ = projection.finishRead(ticket: followUpTicket, result: .window(currentPage))
            #expect(
                entry(id: "msg_a:0", in: projection.state)?.kind == .text("HTTP current"),
                "\(transcript.label)"
            )
        }
    }

    @Test func olderPageOverlapDoesNotEraseResidentDirtyEvidence() throws {
        var projection = try makeProjection()
        _ = projection.applyPage(try testPage([
            userJSON("msg_u", "question", created: 1),
            assistantJSON("msg_a", created: 2, parts: [textPart("current")]),
            idleJSON("msg_idle", created: 3)
        ], next: "older-page"), older: false)
        _ = projection.receive(try testEvent(textDeltaJSON(
            "evt_dirty_before_history", messageID: "msg_a", ordinal: 0, delta: " raw"
        )))

        let target = try #require(projection.nextOlderReadTarget)
        let ticket = try projection.beginRead(
            target: target, generation: 1, subscriptionGeneration: 0
        )
        _ = projection.finishRead(
            ticket: ticket,
            result: .older(try testPage([
                assistantJSON("msg_a", created: 2, parts: [textPart("older snapshot")])
            ], next: nil))
        )
        #expect(projection.state.syncReasons.contains(.recovering))
        #expect(entry(id: "msg_a:0", in: projection.state)?.kind == .text("current"))
    }

    @Test func readTicketsAndControlIngestionObeyBudget() throws {
        let minimum = minimumRetainedBytes
        #expect(throws: OpenCodeConversationProjectionError.localBudgetTooSmall(
            minimumBytes: minimum
        )) {
            _ = try makeProjection(maxTextBytes: minimum - 1)
        }
        var projection = try makeProjection(maxTextBytes: minimum)
        #expect(projection.retainedBytes == minimum)
        // The fixed-width ticket slot is reserved from creation, so an empty
        // projection can always book a read at its minimum allowance.
        let ticket = try projection.beginRead(
            target: .window, generation: 1, subscriptionGeneration: 0
        )
        #expect(ticket.target == .window)
        #expect(projection.retainedBytes == minimum)
        _ = projection.finishRead(ticket: ticket, result: .failure)
        #expect(projection.retainedBytes == minimum)

        var form = try makeProjection(maxTextBytes: minimum)
        _ = form.apply(try testEvent(formCreatedJSON(
            "evt_form_budget", formID: "frm_budget", owner: "ses_root",
            title: String(repeating: "t", count: 256),
            fields: ["{\"key\":\"name\",\"type\":\"string\"}"]
        )))
        #expect(form.retainedBytes <= minimum)
        #expect(form.state.bottom.form == nil)
        #expect(form.state.syncReasons.contains(.locallyOmitted))

        var permission = try makeProjection(maxTextBytes: minimum)
        _ = permission.apply(try testEvent("""
        {"id":"evt_permission_budget","created":1,"type":"permission.asked",
         "data":{"sessionID":"ses_root","id":"per_1","action":"bash",
                 "resources":["ls"],"message":"allow?"}}
        """))
        #expect(permission.retainedBytes <= minimum)
        #expect(permission.state.bottom.permission == nil)
        #expect(permission.state.syncReasons.contains(.locallyOmitted))

        var inbox = try makeProjection(maxTextBytes: minimum)
        _ = inbox.apply(try testEvent("""
        {"id":"evt_inbox_budget","created":1,"type":"session.inbox.enqueued",
         "data":{"sessionID":"ses_root","inboxID":"\(String(repeating: "i", count: 256))",
                 "item":{"type":"compaction"}}}
        """))
        #expect(inbox.retainedBytes <= minimum)
        #expect(inbox.state.pendingCompactionID == nil)
        #expect(inbox.state.syncReasons.contains(.locallyOmitted))
    }

    @Test func completionBookkeepingStaysWithinBudget() throws {
        // Hand-audited retained costs (64-byte records + UTF-8 bytes + fixed
        // 136-byte control/ticket record): assistant fact 64+5, entry
        // 64+7+5+1, turn metadata 64+5+5+8+5 = 233; dirty record 64+5 = 69,
        // and the changed-during-read record is another 69. The reserved
        // ticket slot admits the read without extra budget.
        let budget = 136 + 233 + 69 + 69
        #expect(budget == 507)
        var projection = try makeProjection(maxTextBytes: budget)
        let page = try testPage([
            assistantJSON("msg_a", created: 1, parts: [textPart("x")])
        ], next: nil)
        _ = projection.applyPage(page, older: false)
        _ = projection.receive(try testEvent(textDeltaJSON(
            "evt_budget_dirty", messageID: "msg_a", ordinal: 0, delta: " raw"
        )))
        let ticket = try projection.beginRead(
            target: .message("msg_a"), generation: 1, subscriptionGeneration: 0
        )
        _ = projection.receive(try testEvent(textDeltaJSON(
            "evt_budget_during", messageID: "msg_a", ordinal: 0, delta: " late"
        )))
        let outcome = projection.finishRead(
            ticket: ticket,
            result: .message(try testMessage(assistantJSON(
                "msg_a", created: 1, parts: [textPart("x")]
            )))
        )
        #expect(outcome != .stale)
        #expect(projection.retainedBytes <= budget)
    }

    @Test func sessionAndNestedVariableDataAreCharged() throws {
        let minimum = minimumRetainedBytes
        let projection = try makeProjection(maxTextBytes: minimum)
        #expect(projection.retainedBytes == minimum)

        let unknown = String(repeating: "u", count: 200)
        let fits = minimum + 69 + 76 + 68 + unknown.utf8.count
        var charged = try makeProjection(maxTextBytes: fits)
        _ = charged.applyPage(try testPage([
            syntheticCompletionJSON(
                "msg_s", source: "subagent", agent: nil, state: unknown,
                description: "done", childID: nil, created: 1
            )
        ], next: nil), older: false)
        #expect(charged.retainedBytes == fits)
        let encoded = String(decoding: try JSONEncoder().encode(charged.state), as: UTF8.self)
        #expect(encoded.contains(unknown))

        var omitted = try makeProjection(maxTextBytes: fits - 1)
        _ = omitted.applyPage(try testPage([
            syntheticCompletionJSON(
                "msg_s", source: "subagent", agent: nil, state: unknown,
                description: "done", childID: nil, created: 1
            )
        ], next: nil), older: false)
        #expect(omitted.retainedBytes <= fits - 1)
        #expect(omitted.state.syncReasons.contains(.locallyOmitted))
        let omittedEncoded = String(
            decoding: try JSONEncoder().encode(omitted.state), as: UTF8.self
        )
        #expect(!omittedEncoded.contains(unknown))

        let choices = Array(repeating: "", count: 100)
        let choiceJSON = choices.map { _ in "\"\"" }.joined(separator: ",")
        let formBudget = minimum + 1000
        var form = try makeProjection(maxTextBytes: formBudget)
        _ = form.apply(try testEvent(formCreatedJSON(
            "evt_choices", formID: "frm_choices", owner: "ses_root", title: "T",
            fields: ["""
            {"key":"k","type":"multiselect",
             "options":[{"value":"v","label":"V"}],"default":[\(choiceJSON)]}
            """]
        )))
        #expect(form.retainedBytes <= formBudget)
        #expect(form.state.bottom.form == nil)
        #expect(form.state.syncReasons.contains(.locallyOmitted))
    }

    @Test func groupingMetadataStaysInsideInclusiveRetentionBudget() throws {
        let path = "/repo/UNIQUE_INSTRUCTION_PATH_9f2/AGENTS.md"
        let page = [
            syntheticInstructionJSON("msg_i", paths: [path], created: 5)
        ]
        var generous = try makeProjection(maxTextBytes: 1 << 20)
        _ = generous.applyPage(try testPage(page, next: nil), older: false)
        let exact = generous.retainedBytes
        #expect(generous.state.entries.compactMap { entry -> [String]? in
            guard case .notice(let notice) = entry.kind else { return nil }
            return notice.instructionPaths
        }.first == [path])

        var inclusive = try makeProjection(maxTextBytes: exact)
        _ = inclusive.applyPage(try testPage(page, next: nil), older: false)
        #expect(inclusive.retainedBytes <= exact)
        let retained = String(decoding: try JSONEncoder().encode(inclusive.state), as: UTF8.self)
        #expect(retained.contains("UNIQUE_INSTRUCTION_PATH_9f2"))

        var reduced = try makeProjection(maxTextBytes: exact - 1)
        _ = reduced.applyPage(try testPage(page, next: nil), older: false)
        #expect(reduced.retainedBytes <= exact - 1)
        let omitted = String(decoding: try JSONEncoder().encode(reduced.state), as: UTF8.self)
        #expect(!omitted.contains("UNIQUE_INSTRUCTION_PATH_9f2"))
        #expect(reduced.state.syncReasons.contains(.locallyOmitted))
    }

    @Test func eachInstructionPathChargesInclusiveStructuralRetention() throws {
        let emptyPaths = Array(repeating: "", count: 64)
        let page = [syntheticInstructionJSON("msg_i", paths: emptyPaths, created: 5)]
        var generous = try makeProjection(maxTextBytes: 1 << 20)
        _ = generous.applyPage(try testPage(page, next: nil), older: false)
        let retainedPaths = generous.state.entries.compactMap { entry -> [String]? in
            guard case .notice(let notice) = entry.kind else { return nil }
            return notice.instructionPaths
        }.first
        #expect(retainedPaths == emptyPaths)

        // Independent of the projection's own charge helper: every retained array
        // element accounts for its structural slot, including an empty path.
        var single = try makeProjection(maxTextBytes: 1 << 20)
        _ = single.applyPage(try testPage([
            syntheticInstructionJSON("msg_i", paths: [""], created: 5)
        ], next: nil), older: false)
        #expect(generous.retainedBytes == single.retainedBytes + 63 * 64)

        var inclusive = try makeProjection(maxTextBytes: generous.retainedBytes)
        _ = inclusive.applyPage(try testPage(page, next: nil), older: false)
        #expect(inclusive.retainedBytes <= generous.retainedBytes)
        #expect(inclusive.state.entries.compactMap { entry -> [String]? in
            guard case .notice(let notice) = entry.kind else { return nil }
            return notice.instructionPaths
        }.first == emptyPaths)

        var reduced = try makeProjection(maxTextBytes: generous.retainedBytes - 1)
        _ = reduced.applyPage(try testPage(page, next: nil), older: false)
        #expect(reduced.retainedBytes <= generous.retainedBytes - 1)
        #expect(!reduced.state.entries.contains { entry in
            guard case .notice(let notice) = entry.kind else { return false }
            return notice.instructionPaths != nil
        })
        #expect(reduced.state.syncReasons.contains(.locallyOmitted))
    }

    @Test func omittedMiddleSlotIsOrderedAndRefreshReconsidersIt() throws {
        let page = try testPage([
            assistantJSON("msg_a", created: 1, parts: [textPart("a")]),
            assistantJSON("msg_b", created: 2, parts: [textPart(String(repeating: "b", count: 5000))]),
            assistantJSON("msg_c", created: 3, parts: [textPart("c")])
        ], next: nil)
        var projection = try makeProjection(maxTextBytes: 1000)
        _ = projection.applyPage(page, older: false)
        #expect(projection.state.messages.map(\.id) == ["msg_a", "msg_b", "msg_c"])
        #expect(!projection.state.entries.contains { $0.messageID == "msg_b" })
        #expect(projection.state.syncReasons.contains(.locallyOmitted))
        #expect(projection.state.replyText(through: "msg_c") == "c")

        #expect(projection.requestRefresh(generation: 1) == .window)
        let ticket = try projection.beginRead(
            target: .window, generation: 1, subscriptionGeneration: 0
        )
        _ = projection.finishRead(
            ticket: ticket,
            result: .window(try testPage([
                assistantJSON("msg_a", created: 1, parts: [textPart("a")]),
                assistantJSON("msg_b", created: 2, parts: [textPart("b")]),
                assistantJSON("msg_c", created: 3, parts: [textPart("c")])
            ], next: nil))
        )
        #expect(projection.state.entries.map(\.messageID) == ["msg_a", "msg_b", "msg_c"])
        #expect(projection.state.replyText(through: "msg_c") == "c")
    }

    @Test func omittedLatestAssistantDoesNotFallBackToEarlierReply() throws {
        var projection = try makeProjection(maxTextBytes: 2000)
        _ = projection.applyPage(try testPage([
            userJSON("msg_u1", "q1", created: 1),
            assistantJSON("msg_a1", created: 2, completed: 3, parts: [textPart("first answer")]),
            idleJSON("msg_idle1", created: 4),
            userJSON("msg_u2", "q2", created: 5),
            assistantJSON("msg_a2", created: 6, parts: [textPart(String(repeating: "a", count: 8000))]),
            idleJSON("msg_idle2", created: 7)
        ], next: nil), older: false)
        #expect(projection.state.messages.map(\.id).contains("msg_a2"))
        #expect(!projection.state.entries.contains { $0.messageID == "msg_a2" })
        #expect(projection.state.replyText(through: nil) != "first answer")
        #expect(projection.state.replyText(through: nil) == "")
        let secondFooter = projection.state.replyFooters.first { $0.boundaryMessageID == "msg_idle2" }
        #expect(secondFooter == nil)
        #expect(projection.state.replyFooters.map(\.boundaryMessageID) == ["msg_idle1"])
    }

    @Test func genericOmissionRefusesEarlierAnswerCopyAndFooter() throws {
        let hugeID = "msg_" + String(repeating: "x", count: 4096)
        var projection = try makeProjection(maxTextBytes: 2000)
        var consumer = ConsumerConversationState(sessionID: selectedSession)
        consumer.apply(projection.applyPage(try testPage([
            userJSON("msg_u1", "q1", created: 1),
            assistantJSON("msg_a1", created: 2, completed: 3, parts: [textPart("first answer")]),
            idleJSON("msg_idle1", created: 4),
            userJSON("msg_u2", "q2", created: 5),
            assistantJSON(hugeID, created: 6, parts: [textPart("huge")]),
            idleJSON("msg_idle2", created: 7)
        ], next: nil), older: false))

        #expect(!projection.state.messages.contains { $0.id == hugeID })
        #expect(projection.state.genericOmissionBlocksCopy)
        #expect(projection.state.replyText(through: nil) == nil)
        #expect(projection.state.replyText(through: "msg_idle2") == nil)
        #expect(projection.state.replyFooters.isEmpty)
        #expect(consumer.state.replyText(through: nil) == nil)
        #expect(consumer.state.replyFooters.isEmpty)
        #expect(consumer.state == projection.state)

        // A charged placeholder dropped by control pressure also loses its
        // identity, so copy must refuse instead of falling back to an answer.
        var dropped = try makeProjection(maxMessages: 1, maxTextBytes: 1000)
        _ = dropped.applyPage(try testPage([
            assistantJSON("msg_big", created: 1, parts: [textPart(String(repeating: "z", count: 8000))])
        ], next: nil), older: false)
        #expect(dropped.state.messages.map(\.id) == ["msg_big"])
        #expect(!dropped.state.genericOmissionBlocksCopy)
        _ = dropped.apply(try testEvent(formCreatedJSON(
            "evt_pressure", formID: "frm_pressure", owner: "ses_root",
            title: String(repeating: "t", count: 2000),
            fields: ["{\"key\":\"name\",\"type\":\"string\"}"]
        )))
        #expect(!dropped.state.messages.contains { $0.id == "msg_big" })
        #expect(dropped.state.genericOmissionBlocksCopy)
        #expect(dropped.state.replyText(through: nil) == nil)
        #expect(dropped.state.replyFooters.isEmpty)
    }

    @Test func recentDiscoveryDoesNotEvictHistoryViewport() throws {
        var projection = try makeProjection(maxMessages: 2)
        var consumer = ConsumerConversationState(sessionID: selectedSession)
        consumer.apply(projection.applyPage(try testPage([
            assistantJSON("msg_a", created: 1, parts: [textPart("a")]),
            assistantJSON("msg_b", created: 2, parts: [textPart("b")]),
            assistantJSON("msg_c", created: 3, parts: [textPart("c")])
        ], next: "older-page"), older: false))
        #expect(projection.state.messages.map(\.id) == ["msg_b", "msg_c"])

        let olderTarget = try #require(projection.nextOlderReadTarget)
        let history = try projection.beginRead(
            target: olderTarget, generation: 1, subscriptionGeneration: 0
        )
        let outcome = projection.finishRead(
            ticket: history,
            result: .older(try testPage([
                assistantJSON("msg_a", created: 1, parts: [textPart("a")])
            ], next: nil))
        )
        guard case .applied(let historyUpdates, _, _) = outcome else {
            Issue.record("expected history admission")
            return
        }
        consumer.apply(historyUpdates)
        #expect(projection.state.messages.map(\.id) == ["msg_a", "msg_b"])
        #expect(projection.state.syncReasons.contains(.recovering))

        let recent = try projection.beginRead(
            target: .window, generation: 1, subscriptionGeneration: 0
        )
        let refreshed = projection.finishRead(
            ticket: recent,
            result: .window(try testPage([
                assistantJSON("msg_b", created: 2, parts: [textPart("current b")]),
                assistantJSON("msg_c", created: 3, parts: [textPart("new c")])
            ], next: nil))
        )
        guard case .applied(let recentUpdates, _, _) = refreshed else {
            Issue.record("expected resident-only history discovery")
            return
        }
        consumer.apply(recentUpdates)
        #expect(projection.state.messages.map(\.id) == ["msg_a", "msg_b"])
        #expect(!projection.state.messages.contains { $0.id == "msg_c" })
        #expect(projection.state.syncReasons.contains(.recovering))
        #expect(consumer.state.messages.map(\.id) == ["msg_a", "msg_b"])
        #expect(entry(id: "msg_b:0", in: projection.state)?.kind == .text("current b"))
    }

    @Test func withheldRecentPageRetainsOlderCursor() throws {
        var projection = try makeProjection()
        _ = projection.apply(try testEvent(revertStagedJSON(
            "evt_unproven", messageID: "msg_boundary"
        )))
        #expect(projection.state.messages.isEmpty)

        let recent = try projection.beginRead(
            target: .window, generation: 1, subscriptionGeneration: 0
        )
        _ = projection.finishRead(
            ticket: recent,
            result: .window(try testPage([
                userJSON("msg_u", "q", created: 1),
                assistantJSON("msg_a", created: 2, parts: [textPart("a")])
            ], next: "cursor-1"))
        )
        #expect(projection.nextOlderReadTarget == .older(cursor: "cursor-1"))

        let firstOlder = try projection.beginRead(
            target: .older(cursor: "cursor-1"), generation: 1, subscriptionGeneration: 0
        )
        _ = projection.finishRead(
            ticket: firstOlder,
            result: .older(try testPage([
                userJSON("msg_older", "older", created: 0)
            ], next: "cursor-2"))
        )
        #expect(projection.nextOlderReadTarget == .older(cursor: "cursor-2"))

        let boundary = try projection.beginRead(
            target: .older(cursor: "cursor-2"), generation: 1, subscriptionGeneration: 0
        )
        _ = projection.finishRead(
            ticket: boundary,
            result: .older(try testPage([
                userJSON("msg_prefix", "before", created: 0),
                userJSON("msg_boundary", "boundary", created: 1)
            ], next: nil))
        )
        #expect(projection.state.messages.map(\.id) == ["msg_prefix"])
        #expect(projection.state.revertedAt == "msg_boundary")
    }

    @Test func verifiedRevertPrefixAcceptsResidentMessageReads() throws {
        var projection = try makeProjection()
        _ = projection.applyPage(try testPage([
            userJSON("msg_u1", "question", created: 1),
            assistantJSON("msg_a1", created: 2, parts: [textPart("prefix")]),
            idleJSON("msg_idle1", created: 3),
            userJSON("msg_u2", "later", created: 4),
            assistantJSON("msg_a2", created: 5, parts: [textPart("later answer")])
        ], next: nil), older: false)
        _ = projection.apply(try testEvent(revertStagedJSON(
            "evt_verified", messageID: "msg_u2"
        )))
        #expect(projection.state.revertedAt == "msg_u2")
        #expect(projection.state.messages.map(\.id) == ["msg_u1", "msg_a1", "msg_idle1"])

        let windowRead = try projection.beginRead(
            target: .window, generation: 1, subscriptionGeneration: 0
        )
        _ = projection.finishRead(
            ticket: windowRead,
            result: .window(try testPage([
                userJSON("msg_u1", "question", created: 1),
                assistantJSON("msg_a1", created: 2, parts: [textPart("prefix")]),
                idleJSON("msg_idle1", created: 3)
            ], next: nil))
        )
        let invalidation = projection.receive(try testEvent(textDeltaJSON(
            "evt_prefix_dirty", messageID: "msg_a1", ordinal: 0, delta: " raw"
        )))
        #expect(invalidation.read == .message("msg_a1"))
        let ticket = try projection.beginRead(
            target: .message("msg_a1"), generation: 1, subscriptionGeneration: 0
        )
        _ = projection.finishRead(
            ticket: ticket,
            result: .message(try testMessage(assistantJSON(
                "msg_a1", created: 2, parts: [textPart("prefix current")]
            )))
        )
        #expect(entry(id: "msg_a1:0", in: projection.state)?.kind == .text("prefix current"))
        // Core's conservative nonresident-revert copy refusal is unchanged.
        #expect(projection.state.replyText(through: nil) == nil)
    }

    @Test func refreshQueuedDuringReadKeepsItsOwnRound() throws {
        var projection = try makeProjection(maxTextBytes: 1000)
        _ = projection.applyPage(try testPage([
            assistantJSON("msg_a", created: 1, parts: [textPart("a")]),
            assistantJSON("msg_b", created: 2, parts: [textPart(String(repeating: "b", count: 5000))]),
            assistantJSON("msg_c", created: 3, parts: [textPart("c")])
        ], next: nil), older: false)
        #expect(!projection.state.entries.contains { $0.messageID == "msg_b" })

        _ = projection.receive(try testEvent(textDeltaJSON(
            "evt_refresh_during_message", messageID: "msg_a", ordinal: 0, delta: " raw"
        )))
        let messageRead = try projection.beginRead(
            target: .message("msg_a"), generation: 1, subscriptionGeneration: 0
        )
        // One click while the read is active; no second click anywhere below.
        #expect(projection.requestRefresh(generation: 1) == nil)
        let messageResult = projection.finishRead(
            ticket: messageRead,
            result: .message(try testMessage(assistantJSON(
                "msg_a", created: 1, parts: [textPart("a")])
            ))
        )
        guard case .applied(_, _, let refreshRound) = messageResult else {
            Issue.record("expected the message read to apply")
            return
        }
        #expect(refreshRound == .window)

        let refresh = try projection.beginRead(
            target: try #require(refreshRound), generation: 1, subscriptionGeneration: 0
        )
        _ = projection.receive(try testEvent(textDeltaJSON(
            "evt_during_refresh", messageID: "msg_c", ordinal: 0, delta: " raw"
        )))
        let refreshResult = projection.finishRead(
            ticket: refresh,
            result: .window(try testPage([
                assistantJSON("msg_a", created: 1, parts: [textPart("a")]),
                assistantJSON("msg_b", created: 2, parts: [textPart("b")]),
                assistantJSON("msg_c", created: 3, parts: [textPart("c")])
            ], next: nil))
        )
        guard case .applied(_, let refreshDirty, let refreshFollowUp) = refreshResult else {
            Issue.record("expected the queued refresh to apply")
            return
        }
        #expect(projection.state.entries.map(\.messageID) == ["msg_a", "msg_b", "msg_c"])
        #expect(refreshDirty)
        #expect(refreshFollowUp == .window)

        let finalFollowUp = try projection.beginRead(
            target: try #require(refreshFollowUp), generation: 1, subscriptionGeneration: 0
        )
        let final = projection.finishRead(
            ticket: finalFollowUp,
            result: .window(try testPage([
                assistantJSON("msg_a", created: 1, parts: [textPart("a")]),
                assistantJSON("msg_b", created: 2, parts: [textPart("b")]),
                assistantJSON("msg_c", created: 3, parts: [textPart("c")])
            ], next: nil))
        )
        guard case .applied(_, _, let third) = final else {
            Issue.record("expected the refresh follow-up to apply")
            return
        }
        #expect(third == nil)
    }

    @Test func cleanReadClearsConsumerRecoveryAndPendingState() throws {
        var projection = try makeProjection()
        var consumer = ConsumerConversationState(sessionID: selectedSession)
        consumer.apply(projection.applyPage(try testPage([
            userJSON("msg_u", "q", created: 1),
            assistantJSON("msg_a", created: 2, parts: [textPart("base")]),
            idleJSON("msg_idle", created: 3)
        ], next: "older-page"), older: false))
        let firstInvalidation = projection.receive(try testEvent(textDeltaJSON(
            "evt_clean_dirty", messageID: "msg_a", ordinal: 0, delta: " raw"
        )))
        consumer.apply(firstInvalidation.updates)
        let invalidation = projection.receive(try testEvent(textDeltaJSON(
            "evt_clean_again", messageID: "msg_a", ordinal: 0, delta: " raw"
        )))
        consumer.apply(invalidation.updates)
        #expect(consumer.state.syncReasons.contains(.recovering))

        let ticket = try projection.beginRead(
            target: .message("msg_a"), generation: 1, subscriptionGeneration: 0
        )
        let outcome = projection.finishRead(
            ticket: ticket,
            result: .message(try testMessage(assistantJSON(
                "msg_a", created: 2, parts: [textPart("current")])
            ))
        )
        guard case .applied(let updates, _, _) = outcome else {
            Issue.record("expected the clean read to apply")
            return
        }
        consumer.apply(updates)
        #expect(!consumer.state.syncReasons.contains(.recovering))
        #expect(consumer.state == projection.state)
    }

    @Test func partInsertionKeepsConsumerOrderAndFinalState() throws {
        var projection = try makeProjection()
        var consumer = ConsumerConversationState(sessionID: selectedSession)
        consumer.apply(projection.applyPage(try testPage([
            assistantJSON("msg_a", created: 1, parts: [textPart("one")]),
            assistantJSON("msg_b", created: 2, parts: [textPart("healthy")])
        ], next: nil), older: false))
        let replacement = try testMessage(assistantJSON(
            "msg_a", created: 1, parts: [textPart("one"), reasoningPart("reason")]
        ))
        let outcome = projection.finishRead(
            ticket: try projection.beginRead(
                target: .message("msg_a"), generation: 1, subscriptionGeneration: 0
            ),
            result: .message(replacement)
        )
        guard case .applied(let updates, _, _) = outcome else {
            Issue.record("expected the replacement to apply")
            return
        }
        consumer.apply(updates)
        #expect(consumer.state.entries.map(\.id) == ["msg_a:0", "msg_a:1", "msg_b:0"])
        #expect(consumer.state.entries == projection.state.entries)
        #expect(consumer.state == projection.state)
    }

    @Test func windowApplicationPublishesSnapshotOnlyChanges() throws {
        var projection = try makeProjection()
        var consumer = ConsumerConversationState(sessionID: selectedSession)
        consumer.apply(projection.applyPage(try testPage([
            assistantJSON("msg_a", created: 1, parts: [textPart("a")])
        ], next: nil), older: false))
        #expect(!consumer.state.hasOlder)

        consumer.apply(projection.applyPage(try testPage([
            assistantJSON("msg_a", created: 1, parts: [textPart("a")])
        ], next: "older-page"), older: false))
        #expect(projection.state.hasOlder)
        #expect(consumer.state.hasOlder)
        #expect(consumer.state == projection.state)
    }

    @Test func oversizedMutatedReplacementDropsDirtyAndMessageFollowUp() throws {
        var projection = try makeProjection(maxTextBytes: 1000)
        _ = projection.applyPage(try testPage([
            assistantJSON("msg_a", created: 1, parts: [textPart("x")])
        ], next: nil), older: false)
        let ticket = try projection.beginRead(
            target: .message("msg_a"), generation: 1, subscriptionGeneration: 0
        )
        _ = projection.receive(try testEvent(textDeltaJSON(
            "evt_oversize_target", messageID: "msg_a", ordinal: 0, delta: " raw"
        )))
        let outcome = projection.finishRead(
            ticket: ticket,
            result: .message(try testMessage(assistantJSON(
                "msg_a", created: 1,
                parts: [textPart(String(repeating: "a", count: 8000))]
            )))
        )
        guard case .applied(_, let dirty, let followUp) = outcome else {
            Issue.record("expected the oversized replacement to apply")
            return
        }
        #expect(followUp == nil)
        #expect(!dirty)
        #expect(!projection.state.syncReasons.contains(.recovering))
        #expect(projection.state.syncReasons.contains(.locallyOmitted))
        #expect(projection.retainedBytes <= 1000)
        #expect(throws: OpenCodeConversationProjectionError.messageNotResident("msg_a")) {
            _ = try projection.beginRead(
                target: .message("msg_a"), generation: 1, subscriptionGeneration: 0
            )
        }
    }

    private func makeProjection(
        maxMessages: Int = 300,
        maxTextBytes: Int = 16 << 20,
        selectionGeneration: UInt64 = 1
    ) throws -> OpenCodeConversationProjection {
        try OpenCodeConversationProjection.create(
            session: selectedSession,
            family: family,
            maxMessages: maxMessages,
            maxTextBytes: maxTextBytes,
            selectionGeneration: selectionGeneration
        )
    }

    private func testMessage(_ json: String) throws -> OpenCodeV2Message {
        try #require(OpenCodeV2Decoding.message(Data(json.utf8)))
    }

    private func entry(
        id: String,
        in state: OpenCodeConversationState
    ) -> OpenCodeConversationEntry? {
        state.entries.first { $0.id == id }
    }

    private func testPage(
        _ messages: [String],
        next: String? = nil
    ) throws -> OpenCodeV2MessagePage {
        let nextValue = next.map { "\"\($0)\"" } ?? "null"
        return try OpenCodeV2Decoding.messagePage(Data("""
        {"data":[\(messages.joined(separator: ","))],"cursor":{"previous":null,"next":\(nextValue)}}
        """.utf8))
    }

    private func testEvent(_ json: String) throws -> OpenCodeV2Event {
        try #require(OpenCodeV2Decoding.event(Data(json.utf8)))
    }

    private func projectionDate(_ milliseconds: Double) -> Date {
        Date(timeIntervalSince1970: milliseconds / 1000)
    }

    private func userJSON(_ id: String, _ text: String, created: Double = 1) -> String {
        """
        {"id":"\(id)","type":"user","time":{"created":\(created)},"text":"\(text)"}
        """
    }

    private func assistantJSON(
        _ id: String,
        created: Double = 1,
        completed: Double? = nil,
        agent: String = "build",
        providerID: String = "provider",
        modelID: String = "model",
        parts: [String]
    ) -> String {
        let completedField = completed.map { ",\"completed\":\($0)" } ?? ""
        return """
        {"id":"\(id)","type":"assistant","time":{"created":\(created)\(completedField)},"agent":"\(agent)","model":{"id":"\(modelID)","providerID":"\(providerID)"},"content":[\(parts.joined(separator: ","))]}
        """
    }

    private func textPart(_ text: String) -> String {
        "{\"type\":\"text\",\"text\":\"\(text)\"}"
    }

    private func reasoningPart(_ text: String) -> String {
        "{\"type\":\"reasoning\",\"text\":\"\(text)\"}"
    }

    private func reasoningPartTimed(_ text: String, created: Double, completed: Double) -> String {
        "{\"type\":\"reasoning\",\"text\":\"\(text)\",\"time\":{\"created\":\(created),\"completed\":\(completed)}}"
    }

    private func syntheticInstructionJSON(
        _ id: String,
        paths: [String],
        created: Double
    ) -> String {
        let encoded = paths.map { "\"\($0)\"" }.joined(separator: ",")
        return """
        {"id":"\(id)","type":"synthetic","time":{"created":\(created)},"text":"model","description":"loaded","metadata":{"instruction":{"paths":[\(encoded)]}}}
        """
    }

    private func toolPart(
        _ id: String,
        name: String,
        command: String,
        body: String
    ) -> String {
        """
        {"type":"tool","id":"\(id)","name":"\(name)","time":{"created":2},"state":{"status":"completed","input":{"command":"\(command)"},"content":[{"type":"text","text":"\(body)"}]}}
        """
    }

    private func idleJSON(_ id: String, created: Double = 1) -> String {
        """
        {"id":"\(id)","type":"idle","time":{"created":\(created)},"outcome":"succeeded"}
        """
    }

    private func textDeltaJSON(
        _ id: String,
        messageID: String,
        ordinal: Int,
        delta: String,
        sessionID: String = "ses_root"
    ) -> String {
        """
        {"id":"\(id)","created":1,"type":"session.text.delta","data":{"sessionID":"\(sessionID)","assistantMessageID":"\(messageID)","ordinal":\(ordinal),"delta":"\(delta)"}}
        """
    }

    private func textEndedJSON(
        _ id: String,
        messageID: String,
        ordinal: Int,
        text: String,
        sessionID: String = "ses_root"
    ) -> String {
        """
        {"id":"\(id)","created":1,"type":"session.text.ended","data":{"sessionID":"\(sessionID)","assistantMessageID":"\(messageID)","ordinal":\(ordinal),"text":"\(text)"}}
        """
    }

    private func reasoningDeltaJSON(
        _ id: String,
        messageID: String,
        ordinal: Int,
        delta: String,
        sessionID: String = "ses_root"
    ) -> String {
        """
        {"id":"\(id)","created":1,"type":"session.reasoning.delta","data":{"sessionID":"\(sessionID)","assistantMessageID":"\(messageID)","ordinal":\(ordinal),"delta":"\(delta)"}}
        """
    }

    private func reasoningEndedJSON(
        _ id: String,
        messageID: String,
        ordinal: Int,
        text: String,
        sessionID: String = "ses_root"
    ) -> String {
        """
        {"id":"\(id)","created":1,"type":"session.reasoning.ended","data":{"sessionID":"\(sessionID)","assistantMessageID":"\(messageID)","ordinal":\(ordinal),"text":"\(text)"}}
        """
    }

    private func toolInputStartedJSON(
        _ id: String,
        messageID: String,
        toolID: String,
        name: String,
        sessionID: String = "ses_root"
    ) -> String {
        """
        {"id":"\(id)","created":1,"type":"session.tool.input.started","data":{"sessionID":"\(sessionID)","assistantMessageID":"\(messageID)","id":"\(toolID)","name":"\(name)"}}
        """
    }

    private func formCreatedJSON(
        _ id: String,
        formID: String,
        owner: String,
        title: String = "Form",
        fields: [String]
    ) -> String {
        """
        {"id":"\(id)","created":1,"type":"form.created","data":{"form":{"id":"\(formID)","sessionID":"\(owner)","title":"\(title)","fields":[\(fields.joined(separator: ","))]}}}
        """
    }

    private func syntheticCompletionJSON(
        _ id: String,
        source: String,
        agent: String?,
        state: String,
        description: String,
        childID: String?,
        created: Double
    ) -> String {
        var metadata = ["\"source\":\"\(source)\"", "\"state\":\"\(state)\""]
        if let agent {
            metadata.append("\"agent\":\"\(agent)\"")
        }
        if let childID {
            metadata.append("\"childID\":\"\(childID)\"")
        }
        return """
        {"id":"\(id)","type":"synthetic","time":{"created":\(created)},"text":"\(description) text","description":"\(description)","metadata":{\(metadata.joined(separator: ","))}}
        """
    }

    private func retryJSON(
        _ id: String,
        messageID: String,
        attempt: Int,
        sessionID: String = "ses_root"
    ) -> String {
        """
        {"id":"\(id)","created":1,"type":"session.retry.scheduled","data":{"sessionID":"\(sessionID)","assistantMessageID":"\(messageID)","attempt":\(attempt),"at":1,"error":{"type":"provider","message":"retry"}}}
        """
    }

    private func revertStagedJSON(_ id: String, messageID: String) -> String {
        """
        {"id":"\(id)","created":1,"type":"session.revert.staged","data":{"sessionID":"ses_root","revert":{"messageID":"\(messageID)"}}}
        """
    }
}

/// Minimal consumer equivalent: applies only update payloads a real client
/// receives, so assertions cannot pass by reading reducer getters directly.
struct ConsumerConversationState {
    var sessionID: HarnessSessionID?
    var messages: [OpenCodeMessageFact] = []
    var entries: [OpenCodeConversationEntry] = []
    var replyFooters: [OpenCodeReplyFooter] = []
    var replyTextByBoundary: [String: String] = [:]
    var syncReasons: [OpenCodeConversationSyncReason] = []
    var bottom = OpenCodeBottomState()
    var currentTurn: OpenCodeRunningTurn?
    var hasOlder = false
    var revertedAt: String?
    var gap = false
    var selectionGeneration: UInt64 = 0
    var pendingCompactionID: String?
    var genericOmissionBlocksCopy = false
    var sequence: UInt64 = 0

    init(sessionID: HarnessSessionID? = nil) {
        self.sessionID = sessionID
    }

    var state: OpenCodeConversationState {
        OpenCodeConversationState(
            sessionID: sessionID,
            entries: entries,
            messages: messages,
            replyFooters: replyFooters,
            hasOlder: hasOlder,
            revertedAt: revertedAt,
            bottom: bottom,
            gap: gap,
            currentTurn: currentTurn,
            pendingCompactionID: pendingCompactionID,
            selectionGeneration: selectionGeneration,
            syncReasons: syncReasons,
            genericOmissionBlocksCopy: genericOmissionBlocksCopy
        )
    }

    mutating func apply(_ updates: [OpenCodeConversationUpdate]) {
        for update in updates {
            switch update {
            case .snapshot(let value, let state):
                apply(snapshot: state, sequence: value)
            case .entries(let value, let upserts, let removed, let messages, let footers):
                let removedSet = Set(removed)
                entries.removeAll { removedSet.contains($0.id) }
                for entry in upserts {
                    if let index = entries.firstIndex(where: { $0.id == entry.id }) {
                        entries[index] = entry
                    } else {
                        entries.append(entry)
                    }
                }
                self.messages = messages
                replyFooters = footers
                sequence = value
            case .textDelta(let value, _, _):
                sequence = value
            case .bottom(let value, let bottomState):
                bottom = bottomState
                sequence = value
            }
        }
        rebuildCopy()
    }

    private mutating func apply(snapshot state: OpenCodeConversationState, sequence: UInt64) {
        sessionID = state.sessionID
        messages = state.messages
        entries = state.entries
        replyFooters = state.replyFooters
        syncReasons = state.syncReasons
        bottom = state.bottom
        currentTurn = state.currentTurn
        hasOlder = state.hasOlder
        revertedAt = state.revertedAt
        gap = state.gap
        selectionGeneration = state.selectionGeneration
        pendingCompactionID = state.pendingCompactionID
        genericOmissionBlocksCopy = state.genericOmissionBlocksCopy
        self.sequence = sequence
    }

    private mutating func rebuildCopy() {
        replyTextByBoundary.removeAll()
        guard !messages.isEmpty else { return }
        let state = OpenCodeConversationState(
            sessionID: sessionID,
            entries: entries,
            messages: messages,
            replyFooters: replyFooters,
            hasOlder: hasOlder,
            revertedAt: revertedAt,
            bottom: bottom,
            gap: gap,
            currentTurn: currentTurn,
            pendingCompactionID: pendingCompactionID,
            selectionGeneration: selectionGeneration,
            syncReasons: syncReasons,
            genericOmissionBlocksCopy: genericOmissionBlocksCopy
        )
        replyTextByBoundary[""] = state.replyText(through: nil) ?? ""
        for message in messages {
            replyTextByBoundary[message.id] = state.replyText(through: message.id) ?? ""
        }
    }
}
