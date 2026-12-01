import Foundation
import MuxHavenCore
@testable import MuxHavenHost
import Testing

struct OpenCodeConversationProjectionTests {
    private let selectedSession = HarnessSessionID("ses_root")
    private let family: Set<String> = ["ses_root", "ses_child"]

    @Test func residentTextDeltaOnlyInvalidates() throws {
        var projection = try makeProjection()
        _ = projection.applyPage(try testPage([
            assistantJSON("msg_a", parts: [textPart("Hello"), textPart("there")])
        ]), older: false)
        let baseline = projection.state

        let invalidation = projection.receive(try testEvent(textDeltaJSON(
            "evt_delta", messageID: "msg_a", ordinal: 1, delta: " world"
        )))
        #expect(invalidation.read == .message("msg_a"))
        #expect(projection.state.entries == baseline.entries)
        #expect(projection.state.entries.map(\.kind) == [.text("Hello"), .text("there")])
        #expect(projection.state.syncReasons.contains(.recovering))
        #expect(projection.flush().isEmpty)
    }
    /// 2.4.x publishes a durable first-token timestamp before the first
    /// output-bearing provider event. It belongs to the named assistant row: it
    /// invalidates that row for an authoritative reread but must not register a
    /// new step, touch another row, or invent content.
    @Test func firstTokenEventInvalidatesOnlyOwningAssistant() throws {
        var projection = try makeProjection()
        _ = projection.applyPage(try testPage([
            userJSON("msg_u", "Question", created: 1000),
            assistantJSON("msg_a", created: 2000, parts: [textPart("partial")])
        ], next: nil), older: false)
        let baseline = projection.state

        let event = try testEvent(firstTokenJSON(
            "evt_first_token", messageID: "msg_a", created: 2500
        ))
        guard case .step(let step) = event.data else {
            Issue.record("expected a typed first-token step event")
            return
        }
        #expect(step.kind == .firstToken)
        #expect(step.assistantMessageID == "msg_a")
        #expect(event.transcriptInvalidation?.scope == .message)

        let invalidation = projection.receive(event)
        #expect(invalidation.read == .message("msg_a"))
        #expect(projection.state.messages == baseline.messages)
        #expect(projection.state.entries == baseline.entries)
        #expect(projection.state.currentTurn == baseline.currentTurn)
        #expect(!projection.state.bottom.running)

        // A first-token for a row the projection does not retain is just an
        // invalidation miss; it cannot create an assistant or a read.
        let missing = projection.receive(try testEvent(firstTokenJSON(
            "evt_first_token_missing", messageID: "msg_missing", created: 2600
        )))
        #expect(missing.read == nil)
        #expect(projection.state.messages == baseline.messages)
        #expect(projection.state.entries == baseline.entries)
    }

    @Test func duplicateTranscriptEventsCoalesceIntoOneInvalidation() throws {
        var projection = try makeProjection()
        _ = projection.applyPage(try testPage([
            assistantJSON("msg_a", parts: [textPart("base")])
        ]), older: false)

        let delta = try testEvent(textDeltaJSON(
            "evt_same", messageID: "msg_a", ordinal: 0, delta: "abc"
        ))
        let first = projection.receive(delta)
        let second = projection.receive(delta)
        #expect(first.read == .message("msg_a"))
        #expect(second.read == .message("msg_a"))
        #expect(projection.state.entries.map(\.kind) == [.text("base")])

        let ticket = try projection.beginRead(
            target: .message("msg_a"), generation: 1, subscriptionGeneration: 0
        )
        #expect(ticket.target == .message("msg_a"))
        #expect(throws: OpenCodeConversationProjectionError.readAlreadyInFlight) {
            try projection.beginRead(
                target: .message("msg_a"), generation: 1, subscriptionGeneration: 0
            )
        }
        #expect(projection.flush().isEmpty)
    }
    @Test func nonresidentDeltaBeforeStartCreatesNothing() throws {
        var projection = try makeProjection()
        let invalidation = projection.receive(try testEvent(textDeltaJSON(
            "evt_delta_first", messageID: "msg_live", ordinal: 0, delta: "A"
        )))
        #expect(invalidation.read == nil)
        #expect(projection.state.messages.isEmpty)
        #expect(projection.state.entries.isEmpty)
        #expect(projection.flush().isEmpty)

        _ = projection.applyPage(try testPage([
            assistantJSON("msg_live", created: 2, parts: [textPart("AB")])
        ]), older: false)
        #expect(projection.state.messages.map(\.id) == ["msg_live"])
        #expect(projection.state.entries.map(\.id) == ["msg_live:0"])
        #expect(projection.state.entries.map(\.kind) == [.text("AB")])
    }
    @Test func authoritativePageWinsWithoutReplayingDeltas() throws {
        var projection = try makeProjection()
        _ = projection.applyPage(try testPage([
            assistantJSON("msg_a", parts: [textPart("server")])
        ]), older: false)

        _ = projection.apply(try testEvent(textDeltaJSON(
            "evt_stale_delta", messageID: "msg_a", ordinal: 0, delta: " stale"
        )))
        #expect(projection.state.entries.map(\.kind) == [.text("server")])

        _ = projection.applyPage(try testPage([
            assistantJSON("msg_a", parts: [textPart("authoritative")])
        ]), older: false)

        #expect(projection.flush().isEmpty)
        #expect(projection.state.entries.map(\.kind) == [.text("authoritative")])
    }
    @Test func eventForOtherFamilyIsIgnored() throws {
        var projection = try makeProjection()
        let before = projection.state

        #expect(projection.apply(try testEvent(permissionAskedJSON(
            "evt_foreign_permission", sessionID: "ses_foreign"
        ))).isEmpty)
        #expect(projection.apply(try testEvent(textDeltaJSON(
            "evt_foreign_delta", messageID: "msg_foreign", ordinal: 0, delta: "leak",
            sessionID: "ses_foreign"
        ))).isEmpty)

        #expect(projection.flush().isEmpty)
        #expect(projection.state == before)
        #expect(projection.state.bottom.permission == nil)
        #expect(projection.state.entries.isEmpty)
    }
    @Test func recoveryInvalidationCoalescesWithoutDeltaBuffers() throws {
        var projection = try makeProjection()
        _ = projection.applyPage(try testPage([
            assistantJSON("msg_a", parts: [textPart("base")])
        ]), older: false)

        for index in 0..<10 {
            let delta = try testEvent(textDeltaJSON(
                "evt_delta_\(index)", messageID: "msg_a", ordinal: 0, delta: "\(index)"
            ))
            _ = projection.receive(delta)
        }

        #expect(projection.state.entries.map(\.kind) == [.text("base")])
        #expect(projection.state.syncReasons.contains(.recovering))
        #expect(projection.flush().isEmpty)

        let ticket = try projection.beginRead(
            target: .message("msg_a"), generation: 1, subscriptionGeneration: 0
        )
        #expect(ticket.target == .message("msg_a"))
    }
    @Test func windowEvictsOldestAndSetsHasOlder() throws {
        let messages = (0...300).map { index in
            syntheticJSON("msg_\(index)", text: "notice \(index)", created: Double(index + 1))
        }
        let page = try testPage(messages, next: nil)
        var projection = try makeProjection()
        _ = projection.applyPage(page, older: false)

        #expect(projection.state.messages == Array(page.messages.dropFirst().map(\.fact)))
        #expect(projection.state.messages.count == 300)
        #expect(projection.state.messages.first?.id == "msg_1")
        #expect(projection.state.messages.last?.id == "msg_300")
        #expect(projection.state.messages.map(\.id) == (1...300).map { "msg_\($0)" })
        #expect(projection.state.hasOlder)
        #expect(projection.state.entries.map(\.messageID) == (1...300).map { "msg_\($0)" })
        #expect(projection.state.entries.allSatisfy {
            if case .notice(let notice) = $0.kind {
                return notice.kind == .info && notice.text.hasPrefix("notice ")
            }
            return false
        })
    }

    @Test func windowEvictsByTextBudget() throws {
        // Hand-audited retained costs (64-byte records/elements + UTF-8 bytes):
        // control 64 + stored session 8 + reserved read-ticket slot 64 = 136;
        // each assistant unit = fact 64+5, entry 64+7+5+4, and
        // metadata 64+5+5+8+5 = 236. The floor anchor costs 64+5 = 69.
        // Two units + fixed + floor = 677; three units = 913.
        let record = 64
        func unit(id: String) -> Int {
            let fact = record + id.utf8.count
            let entry = record + "\(id):0".utf8.count + id.utf8.count + 4
            let metadata = record + id.utf8.count + 5 + 8 + 5
            return fact + entry + metadata
        }
        let fixed = 2 * record + selectedSession.rawValue.utf8.count
        let floor = record + "msg_a".utf8.count
        let budget = fixed + unit(id: "msg_b") + unit(id: "msg_c") + floor
        #expect(budget == 677)

        var projection = try makeProjection(maxTextBytes: budget)
        let page = try testPage([
            assistantJSON("msg_a", created: 1, parts: [textPart("aaaa")]),
            assistantJSON("msg_b", created: 2, parts: [textPart("bbbb")]),
            assistantJSON("msg_c", created: 3, parts: [textPart("cccc")])
        ])
        _ = projection.applyPage(page, older: false)

        #expect(projection.state.messages.map(\.id) == ["msg_b", "msg_c"])
        #expect(projection.state.entries.map(\.kind) == [.text("bbbb"), .text("cccc")])
        #expect(projection.state.hasOlder)
        #expect(projection.state.syncReasons.contains(.locallyOmitted))
        #expect(projection.retainedBytes == budget)
    }
    @Test func applyOlderPagePrepends() throws {
        var projection = try makeProjection()
        let newerPage = try testPage([
            userJSON("msg_2", "second", created: 3),
            assistantJSON("msg_3", created: 4, parts: [textPart("answer two")])
        ], next: "older-page")
        _ = projection.applyPage(newerPage, older: false)

        #expect(projection.state.entries.map(\.id) == ["msg_2:0", "msg_3:0"])
        #expect(projection.state.hasOlder)

        let olderPage = try testPage([
            userJSON("msg_0", "first", created: 1),
            assistantJSON("msg_1", created: 2, parts: [textPart("answer one")])
        ], next: nil)
        let updates = projection.applyPage(olderPage, older: true)

        let expectedMessages = olderPage.messages.map(\.fact) + newerPage.messages.map(\.fact)
        #expect(projection.state.messages == expectedMessages)
        #expect(projection.state.messages.map(\.id) == ["msg_0", "msg_1", "msg_2", "msg_3"])
        #expect(projection.state.entries.map(\.id) == [
            "msg_0:0", "msg_1:0", "msg_2:0", "msg_3:0"
        ])
        #expect(!projection.state.hasOlder)

        // A loaded older page can change currentTurn, which is published as an
        // authoritative snapshot rather than an entries delta.
        let payload = try firstStatePayload(from: updates)
        #expect(payload.messages == expectedMessages)
        #expect(payload.footers == [])
    }

    @Test func toolBodyIsNotRetained() throws {
        let toolBody = "private-tool-output-8fe1c2"
        let message = """
        {
          "id": "msg_tool", "type": "assistant", "time": {"created": 1000},
          "agent": "build", "model": {"id": "model", "providerID": "provider"},
          "content": [{
            "type": "tool", "id": "tool_1", "name": "shell", "time": {"created": 1001},
            "state": {
              "status": "completed", "input": {"command": "safe-command"},
              "content": [{"type": "text", "text": "\(toolBody)"}]
            }
          }]
        }
        """
        let page = try testPage([message])
        var projection = try makeProjection()
        _ = projection.applyPage(page, older: false)

        #expect(projection.state.messages == page.messages.map(\.fact))
        #expect(projection.state.entries.count == 1)
        let entry = try #require(projection.state.entries.first)
        #expect(entry.kind == .tool(OpenCodeToolSummary(
            toolID: "tool_1", name: "shell", display: .shell,
            summary: "safe-command", state: .completed
        )))

        let encodedState = String(
            decoding: try JSONEncoder().encode(projection.state), as: UTF8.self
        )
        let encodedSnapshot = String(
            decoding: try JSONEncoder().encode(projection.snapshot), as: UTF8.self
        )
        #expect(encodedState.contains("safe-command"))
        #expect(!encodedState.contains(toolBody))
        #expect(!encodedSnapshot.contains(toolBody))
        // Encoded state only proves wire retention. Private storage must be checked by
        // source audit; there is no approved diagnostic API for inspecting it.
    }

    @Test func revertHidesLaterEntries() throws {
        var projection = try makeProjection()
        let page = try testPage([
            userJSON("msg_u1", "first", created: 1),
            assistantJSON("msg_a1", created: 2, parts: [textPart("answer one")]),
            idleJSON("msg_idle1", created: 3),
            userJSON("msg_u2", "second", created: 4),
            assistantJSON("msg_a2", created: 5, parts: [textPart("answer two")]),
            idleJSON("msg_idle2", created: 6)
        ], next: nil)
        _ = projection.applyPage(page, older: false)

        #expect(projection.state.entries.map(\.messageID) == [
            "msg_u1", "msg_a1", "msg_u2", "msg_a2"
        ])
        #expect(projection.state.replyFooters.map(\.boundaryMessageID) == [
            "msg_idle1", "msg_idle2"
        ])
        #expect(projection.state.replyFooters.first?.nextMessageID == "msg_u2")

        _ = projection.apply(try testEvent("""
        {
          "id": "evt_revert_staged", "created": 7, "type": "session.revert.staged",
          "data": {"sessionID": "ses_root", "revert": {"messageID": "msg_u2"}}
        }
        """))

        #expect(projection.state.revertedAt == "msg_u2")
        #expect(projection.state.messages == Array(page.messages.prefix(3).map(\.fact)))
        #expect(projection.state.messages.map(\.id) == ["msg_u1", "msg_a1", "msg_idle1"])
        #expect(projection.state.messages.map(\.kind) == [.user, .assistant, .idle])
        #expect(projection.state.entries.map(\.id) == ["msg_u1:0", "msg_a1:0"])
        #expect(projection.state.entries.allSatisfy {
            $0.messageID != "msg_u2" && $0.messageID != "msg_a2"
        })
        #expect(projection.state.replyFooters == [
            OpenCodeReplyFooter(
                boundaryMessageID: "msg_idle1",
                lastEntryID: "msg_a1:0",
                nextMessageID: nil,
                finished: projectionDate(3),
                line: defaultTurnLine,
                duration: nil,
                interrupted: false
            )
        ])
        // The staged revert point is no longer resident, so Core's conservative copy
        // rule must expose neither the reverted boundary nor later reply text.
        #expect(projection.state.replyText(through: nil) == nil)
        #expect(projection.state.replyText(through: "msg_u2") == nil)
        #expect(projection.state.replyText(through: "msg_a2") == nil)
    }

    @Test func pendingPermissionSetsBottomNotTimeline() throws {
        var projection = try makeProjection()
        let asked = try testEvent(permissionAskedJSON("evt_permission", sessionID: "ses_root"))

        _ = projection.apply(asked)

        guard case .permissionAsked(_) = asked.data else {
            Issue.record("expected permission.asked data")
            return
        }
        #expect(projection.state.bottom.permission == OpenCodePendingPermission(
            id: "per_1",
            sessionID: selectedSession,
            title: "bash",
            body: "ls\nallow?",
            allowAlways: true
        ))
        #expect(projection.state.entries.isEmpty)
        #expect(projection.state.messages.isEmpty)
    }

    @Test func oversizeEventBecomesGap() throws {
        var projection = try makeProjection()
        _ = projection.applyPage(try testPage([
            assistantJSON("msg_a", parts: [textPart("complete")])
        ]), older: false)
        let entriesBefore = projection.state.entries

        // The transport reports an SSE frame above the decoder cap as overflow. The
        // client calls markGap() rather than appending a truncated frame. Only a
        // snapshot can carry state.gap through the update enum.
        let update = projection.markGap()

        #expect(projection.state.gap)
        #expect(projection.state.entries == entriesBefore)
        #expect(projection.state.entries.map(\.kind) == [.text("complete")])
        #expect(projection.state.replyFooters.isEmpty)

        guard case .snapshot(_, let snapshotState) = update else {
            Issue.record("expected markGap() to return a snapshot carrying state.gap")
            return
        }
        #expect(snapshotState.gap)
        #expect(snapshotState.entries == entriesBefore)
    }

    @Test func undecodableContentOnlyAffectsItsRow() throws {
        var projection = try makeProjection()
        _ = projection.applyPage(try testPage([
            assistantJSON("msg_mixed", parts: [
                textPart("before"),
                "{\"type\":\"text\"}",
                textPart("after")
            ])
        ]), older: false)

        #expect(projection.state.messages.map(\.id) == ["msg_mixed"])
        #expect(projection.state.entries.map(\.id) == ["msg_mixed:0", "msg_mixed:1", "msg_mixed:2"])
        #expect(projection.state.entries.map(\.kind) == [.text("before"), .unknown, .text("after")])
    }

    @Test func assistantStepCompletionDoesNotCloseReply() throws {
        var projection = try makeProjection()
        _ = projection.applyPage(try testPage([
            userJSON("msg_u", "question", created: 1),
            assistantJSON("msg_a", created: 2, completed: 3, parts: [textPart("step one")])
        ], next: nil), older: false)

        #expect(projection.state.messages.map(\.id) == ["msg_u", "msg_a"])
        let assistant = try #require(projection.state.messages.last { $0.id == "msg_a" })
        #expect(assistant.assistantCompleted == projectionDate(3))
        #expect(projection.state.replyFooters.isEmpty)

        _ = projection.apply(try testEvent(stepStartedJSON(
            "evt_step_start", messageID: "msg_a", created: 4
        )))
        _ = projection.apply(try testEvent(stepEndedJSON(
            "evt_step_end", messageID: "msg_a", created: 5
        )))

        #expect(projection.state.replyFooters.isEmpty)
        #expect(projection.state.messages.map(\.id) == ["msg_u", "msg_a"])
        #expect(projection.state.messages.allSatisfy { $0.kind != .idle })
    }

    @Test func idleBoundaryProducesHistoricalFooterButNoStatus() throws {
        var projection = try makeProjection()
        let tokens = #"{"input":1,"output":2,"reasoning":3,"cache":{"read":0,"write":0}}"#
        let firstPage = try testPage([
            userJSON("msg_u1", "question", created: 1),
            assistantJSON(
                "msg_a1", created: 2, completed: 3, tokens: tokens,
                parts: [textPart("first step")]
            ),
            assistantJSON(
                "msg_a2", created: 4, completed: 5, tokens: tokens,
                parts: [textPart("second step")]
            )
        ], next: nil)
        _ = projection.applyPage(firstPage, older: false)
        #expect(projection.state.replyFooters.isEmpty)
        #expect(projection.state.currentTurn != nil)

        let secondPage = try testPage([
            userJSON("msg_u1", "question", created: 1),
            assistantJSON(
                "msg_a1", created: 2, completed: 3, tokens: tokens,
                parts: [textPart("first step")]
            ),
            assistantJSON(
                "msg_a2", created: 4, completed: 5, tokens: tokens,
                parts: [textPart("second step")]
            ),
            idleJSON("msg_idle", created: 10),
            userJSON("msg_u2", "next question", created: 11)
        ], next: nil)
        let pageUpdates = projection.applyPage(secondPage, older: false)

        let expectedMessages = [
            firstPage.messages[0].fact,
            OpenCodeMessageFact(
                id: "msg_a1", kind: .assistant, created: projectionDate(2),
                assistantCompleted: projectionDate(3), generatedTokens: 5
            ),
            OpenCodeMessageFact(
                id: "msg_a2", kind: .assistant, created: projectionDate(4),
                assistantCompleted: projectionDate(5), generatedTokens: 5
            ),
            secondPage.messages[3].fact,
            secondPage.messages[4].fact
        ]
        #expect(projection.state.messages == expectedMessages)
        #expect(projection.state.messages.map(\.id) == [
            "msg_u1", "msg_a1", "msg_a2", "msg_idle", "msg_u2"
        ])
        #expect(projection.state.messages.map(\.kind) == [
            .user, .assistant, .assistant, .idle, .user
        ])
        let idleFact = try #require(expectedMessages.first { $0.id == "msg_idle" })
        #expect(idleFact.kind == .idle)
        #expect(projection.state.entries.allSatisfy { $0.messageID != "msg_idle" })

        let expectedFooter = OpenCodeReplyFooter(
            boundaryMessageID: "msg_idle",
            lastEntryID: "msg_a2:0",
            nextMessageID: "msg_u2",
            finished: projectionDate(10),
            line: defaultTurnLine,
            duration: projectionDate(5).timeIntervalSince(projectionDate(1)),
            interrupted: false
        )
        #expect(projection.state.replyFooters == [expectedFooter])

        let payload = try firstStatePayload(from: pageUpdates)
        #expect(payload.messages == expectedMessages)
        #expect(payload.footers == [expectedFooter])

        let hasNotice = projection.state.entries.contains { entry in
            if case .notice = entry.kind { return true }
            return false
        }
        #expect(!hasNotice)
        #expect(!projection.state.bottom.running)
        #expect(projection.state.bottom.permission == nil)
        #expect(projection.state.bottom.form == nil)
    }
    @Test func factsAndFootersSurviveSnapshotAndIncrementalUpdates() throws {
        var projection = try makeProjection()
        let newerPage = try testPage([
            userJSON("msg_u1", "question", created: 2),
            assistantJSON("msg_a1", created: 3, completed: 4, parts: [textPart("answer")]),
            idleJSON("msg_idle1", created: 5)
        ], next: "older-page")
        _ = projection.applyPage(newerPage, older: false)
        #expect(projection.state.replyFooters.isEmpty)

        let olderPage = try testPage([
            idleJSON("msg_idle0", created: 1)
        ], next: nil)
        let updates = projection.applyPage(olderPage, older: true)

        let expectedMessages = olderPage.messages.map(\.fact) + newerPage.messages.map(\.fact)
        let expectedFooter = OpenCodeReplyFooter(
            boundaryMessageID: "msg_idle1",
            lastEntryID: "msg_a1:0",
            nextMessageID: nil,
            finished: projectionDate(5),
            line: defaultTurnLine,
            duration: projectionDate(4).timeIntervalSince(projectionDate(2)),
            interrupted: false
        )
        #expect(projection.state.messages == expectedMessages)
        #expect(projection.state.messages.map(\.id) == [
            "msg_idle0", "msg_u1", "msg_a1", "msg_idle1"
        ])
        #expect(projection.state.replyFooters == [expectedFooter])

        // hasOlder changed with no ordered entry membership change, so the
        // reducer must publish a full state snapshot rather than an entries delta.
        let update = try #require(updates.first { statePayload(from: $0) != nil })
        let payload = try #require(statePayload(from: update))
        #expect(payload.messages == expectedMessages)
        #expect(payload.footers == [expectedFooter])

        let snapshot = projection.snapshot
        guard case .snapshot(_, let snapshotState) = snapshot else {
            Issue.record("expected a snapshot update")
            return
        }
        #expect(snapshotState == projection.state)
        #expect(snapshotState.messages == expectedMessages)
        #expect(snapshotState.replyFooters == [expectedFooter])
    }

    @Test func incompleteTurnAndEvictedAnchorHaveNoFooter() throws {
        var incomplete = try makeProjection()
        let newerPage = try testPage([
            userJSON("msg_u1", "question", created: 2),
            assistantJSON("msg_a1", created: 3, completed: 4, parts: [textPart("answer")]),
            idleJSON("msg_idle1", created: 5)
        ], next: "older-page")
        _ = incomplete.applyPage(newerPage, older: false)
        #expect(incomplete.state.replyFooters.isEmpty)

        let olderPage = try testPage([
            idleJSON("msg_idle0", created: 1)
        ], next: nil)
        _ = incomplete.applyPage(olderPage, older: true)
        let expectedFooter = OpenCodeReplyFooter(
            boundaryMessageID: "msg_idle1",
            lastEntryID: "msg_a1:0",
            nextMessageID: nil,
            finished: projectionDate(5),
            line: defaultTurnLine,
            duration: projectionDate(4).timeIntervalSince(projectionDate(2)),
            interrupted: false
        )
        #expect(incomplete.state.messages == (
            olderPage.messages.map(\.fact) + newerPage.messages.map(\.fact)
        ))
        #expect(incomplete.state.replyFooters == [expectedFooter])

        var evicted = try makeProjection(maxMessages: 4)
        let fullPage = try testPage([
            userJSON("msg_u1", "first", created: 1),
            assistantJSON("msg_a1", created: 2, completed: 3, parts: [textPart("first answer")]),
            idleJSON("msg_idle1", created: 4),
            userJSON("msg_u2", "second", created: 5),
            assistantJSON("msg_a2", created: 6, completed: 7, parts: [textPart("second answer")]),
            idleJSON("msg_idle2", created: 8)
        ], next: nil)
        _ = evicted.applyPage(fullPage, older: false)

        let expectedEvictedMessages = Array(fullPage.messages.suffix(4).map(\.fact))
        let expectedEvictedFooter = OpenCodeReplyFooter(
            boundaryMessageID: "msg_idle2",
            lastEntryID: "msg_a2:0",
            nextMessageID: nil,
            finished: projectionDate(8),
            line: defaultTurnLine,
            duration: projectionDate(7).timeIntervalSince(projectionDate(5)),
            interrupted: false
        )
        #expect(evicted.state.messages == expectedEvictedMessages)
        #expect(evicted.state.messages.map(\.id) == [
            "msg_idle1", "msg_u2", "msg_a2", "msg_idle2"
        ])
        #expect(evicted.state.hasOlder)
        #expect(evicted.state.replyFooters == [expectedEvictedFooter])
        #expect(evicted.state.entries.map(\.id) == ["msg_u2:0", "msg_a2:0"])
        #expect(evicted.state.entries.contains { $0.id == "msg_a2:0" })
    }

    @Test func compactionStatusControlsCopyNotBottomRunning() throws {
        var projection = try makeProjection()
        _ = projection.applyPage(try testPage([
            compactionJSON("msg_c1", status: "running", summary: "partial", created: 1)
        ], next: nil), older: false)

        #expect(projection.state.replyText(through: nil) == nil)
        #expect(!projection.state.bottom.running)

        let invalidation = projection.receive(try testEvent("""
        {
          "id": "evt_c1", "created": 2, "type": "session.compaction.ended",
          "data": {
            "sessionID": "ses_root", "reason": "manual", "text": "Final summary",
            "cost": 0.5,
            "tokens": {"input": 1, "output": 2, "reasoning": 3, "cache": {"read": 4, "write": 5}}
          }
        }
        """))
        #expect(invalidation.read == .window)
        // Event invalidation alone never mutates the summary.
        let running = try #require(projection.state.messages.first { $0.id == "msg_c1" })
        #expect(running.compaction == .running(summary: "partial"))

        let ticket = try projection.beginRead(
            target: .window, generation: 1, subscriptionGeneration: 0
        )
        let outcome = projection.finishRead(
            ticket: ticket,
            result: .window(try testPage([
                compactionJSON("msg_c1", status: "completed", summary: "Final summary", created: 1)
            ], next: nil))
        )
        guard case .applied = outcome else {
            Issue.record("expected the authoritative compaction page to apply")
            return
        }

        let fact = try #require(projection.state.messages.first { $0.id == "msg_c1" })
        #expect(fact.kind == .compaction)
        #expect(fact.compaction == .completed(summary: "Final summary", native: false))
        #expect(projection.state.replyText(through: "msg_c1") == "Final summary")
        #expect(projection.state.replyText(through: nil) == "Final summary")
        #expect(projection.state.messages.count == 1)
        #expect(projection.state.messages.allSatisfy { $0.kind != .idle })
        #expect(projection.state.replyFooters.isEmpty)
        #expect(!projection.state.bottom.running)
    }
    @Test func globalFormNeverBecomesSelectedSessionForm() throws {
        var supported = try makeProjection()
        _ = supported.apply(try testEvent(formCreatedJSON(
            "evt_form_supported", formID: "frm_supported", owner: "ses_root",
            fields: ["{\"key\":\"name\",\"type\":\"string\"}"]
        )))
        #expect(supported.state.bottom.form?.owner == .session(selectedSession))
        let supportedForm = try #require(supported.state.bottom.form)
        guard case .supported(let fields) = supportedForm.presentation else {
            Issue.record("expected the selected supported form to be presented")
            return
        }
        #expect(fields.map(\.key) == ["name"])
        #expect(supportedForm.presentation == .supported([
            OpenCodeFormField(key: "name", type: .string)
        ]))

        var unsupported = try makeProjection()
        _ = unsupported.apply(try testEvent(formCreatedJSON(
            "evt_form_unsupported", formID: "frm_unsupported", owner: "ses_root",
            fields: ["{\"key\":\"count\",\"type\":\"number\"}"]
        )))
        #expect(unsupported.state.bottom.form?.owner == .session(selectedSession))
        let unsupportedForm = try #require(unsupported.state.bottom.form)
        guard case .unsupported(let reason) = unsupportedForm.presentation else {
            Issue.record("expected the selected unsupported form to remain visible")
            return
        }
        #expect(!reason.isEmpty)

        var otherSession = try makeProjection()
        _ = otherSession.apply(try testEvent(formCreatedJSON(
            "evt_form_selected", formID: "frm_selected", owner: "ses_root",
            fields: ["{\"key\":\"name\",\"type\":\"string\"}"]
        )))
        let retained = otherSession.state.bottom.form
        _ = otherSession.apply(try testEvent(formCreatedJSON(
            "evt_form_child", formID: "frm_child", owner: "ses_child",
            fields: ["{\"key\":\"child\",\"type\":\"string\"}"]
        )))
        #expect(otherSession.state.bottom.form == retained)
        #expect(otherSession.state.bottom.form?.id == "frm_selected")

        // Task 7 supplies the client-scoped global-form event for the effective
        // location; the projection must preserve that owner without location logic.
        var global = try makeProjection()
        _ = global.apply(try testEvent(formCreatedJSON(
            "evt_form_global", formID: "frm_global", owner: "global",
            fields: ["{\"key\":\"account\",\"type\":\"string\"}"]
        )))
        let globalForm = try #require(global.state.bottom.form)
        #expect(globalForm.id == "frm_global")
        #expect(globalForm.title == "Form")
        #expect(globalForm.owner == .global)
        #expect(globalForm.owner != .session(selectedSession))
        guard case .unsupported(let globalReason) = globalForm.presentation else {
            Issue.record("expected the global form to use the unsupported presentation")
            return
        }
        #expect(!globalReason.isEmpty)
    }

    @Test func residentStreamDeltaPublishesInvalidationOnly() throws {
        var projection = try makeProjection()
        let page = try testPage([
            assistantJSON("msg_a", parts: [textPart("base")])
        ])
        _ = projection.applyPage(page, older: false)
        let event = try testEvent(textDeltaJSON(
            "evt_stream_new", messageID: "msg_a", ordinal: 0, delta: "A"
        ))

        let invalidation = projection.receive(event)
        #expect(invalidation.read == .message("msg_a"))
        #expect(invalidation.updates.isEmpty || invalidation.updates.contains { update in
            if case .snapshot = update { return true }
            return false
        })
        #expect(projection.state.messages == page.messages.map(\.fact))
        #expect(projection.state.entries.map(\.kind) == [.text("base")])
        #expect(projection.flush().isEmpty)
    }
    @Test func authoritativeWindowEvictsFactsRowsWithoutOrphanBuffers() throws {
        var projection = try makeProjection(maxMessages: 300)
        let messages = (0...300).map { index in
            userJSON("msg_\(index)", "x", created: Double(index + 1))
        }
        _ = projection.applyPage(try testPage(messages), older: false)

        #expect(projection.state.messages.map(\.id) == (1...300).map { "msg_\($0)" })
        #expect(projection.state.entries.map(\.id) == (1...300).map { "msg_\($0):0" })
        #expect(projection.state.hasOlder)
        #expect(projection.flush().isEmpty)
    }
    @Test func revertFenceRejectsPendingAndLateDeltas() throws {
        var resident = try makeProjection()
        _ = resident.applyPage(try testPage([
            userJSON("msg_u1", "first", created: 1),
            assistantJSON("msg_a1", created: 2, parts: [textPart("answer one")]),
            idleJSON("msg_idle1", created: 3),
            userJSON("msg_u2", "second", created: 4),
            assistantJSON("msg_a2", created: 5, parts: [textPart("answer two")]),
            idleJSON("msg_idle2", created: 6)
        ], next: nil), older: false)

        _ = resident.apply(try testEvent(textDeltaJSON(
            "evt_pending_after_boundary", messageID: "msg_a2", ordinal: 0, delta: " pending"
        )))
        _ = resident.apply(try testEvent("""
        {
          "id": "evt_revert_resident", "created": 7, "type": "session.revert.staged",
          "data": {"sessionID": "ses_root", "revert": {"messageID": "msg_u2"}}
        }
        """))

        #expect(resident.state.revertedAt == "msg_u2")
        #expect(resident.state.messages.map(\.id) == ["msg_u1", "msg_a1", "msg_idle1"])
        #expect(resident.flush().isEmpty)

        let residentLate = try testEvent(textDeltaJSON(
            "evt_late_after_boundary", messageID: "msg_a2", ordinal: 0, delta: " late"
        ))
        #expect(resident.apply(residentLate).isEmpty)
        #expect(resident.flush().isEmpty)
        #expect(resident.state.entries.allSatisfy { $0.messageID != "msg_a2" })
        #expect(resident.state.messages.allSatisfy {
            $0.id != "msg_u2" && $0.id != "msg_a2" && $0.id != "msg_idle2"
        })

        var nonresident = try makeProjection()
        _ = nonresident.applyPage(try testPage([
            userJSON("msg_u1", "first", created: 1),
            assistantJSON("msg_a1", created: 2, parts: [textPart("answer one")])
        ], next: nil), older: false)
        _ = nonresident.apply(try testEvent(textDeltaJSON(
            "evt_pending_nonresident", messageID: "msg_a1", ordinal: 0, delta: " pending"
        )))
        _ = nonresident.apply(try testEvent("""
        {
          "id": "evt_revert_nonresident", "created": 4, "type": "session.revert.staged",
          "data": {"sessionID": "ses_root", "revert": {"messageID": "msg_missing"}}
        }
        """))

        #expect(nonresident.state.revertedAt == "msg_missing")
        #expect(nonresident.state.messages.isEmpty)
        #expect(nonresident.state.entries.isEmpty)
        #expect(nonresident.flush().isEmpty)

        let nonresidentLate = try testEvent(textDeltaJSON(
            "evt_late_nonresident", messageID: "msg_u1", ordinal: 0, delta: " late"
        ))
        #expect(nonresident.apply(nonresidentLate).isEmpty)
        #expect(nonresident.flush().isEmpty)
        #expect(nonresident.state.messages.isEmpty)
        #expect(nonresident.state.entries.isEmpty)
    }

    @Test func authoritativeMessageReadReconcilesEndedTextAndReasoning() throws {
        var projection = try makeProjection()
        _ = projection.applyPage(try testPage([
            assistantJSON("msg_a", created: 1, completed: 2, parts: [
                textPart("old text"),
                "{\"type\":\"reasoning\",\"text\":\"old reason\"}"
            ])
        ], next: nil), older: false)

        _ = projection.receive(try testEvent(textDeltaJSON(
            "evt_stale_text_delta", messageID: "msg_a", ordinal: 0, delta: " stale"
        )))
        _ = projection.receive(try testEvent("""
        {
          "id": "evt_stale_reasoning_delta", "created": 3,
          "type": "session.reasoning.delta",
          "data": {"sessionID": "ses_root", "assistantMessageID": "msg_a",
                   "ordinal": 1, "delta": " stale"}
        }
        """))
        #expect(projection.state.entries.map(\.kind) == [
            .text("old text"), .reasoning("old reason")
        ])

        let ticket = try projection.beginRead(
            target: .message("msg_a"), generation: 1, subscriptionGeneration: 0
        )
        let replacement = try testMessage(assistantJSON(
            "msg_a", created: 1, completed: 2, parts: [
                textPart("final text"),
                "{\"type\":\"reasoning\",\"text\":\"final reason\"}"
            ]
        ))
        let outcome = projection.finishRead(ticket: ticket, result: .message(replacement))
        guard case .applied(let updates, _, _) = outcome else {
            Issue.record("expected the whole-message replacement to apply")
            return
        }
        #expect(updates.contains { update in
            if case .entries = update { return true }
            if case .snapshot = update { return true }
            return false
        })
        #expect(projection.state.entries.map(\.kind) == [
            .text("final text"), .reasoning("final reason")
        ])
        #expect(projection.flush().isEmpty)
    }
    @Test func compactionEndedObeysTextBudget() throws {
        // Hand-audited retained costs. Fixed control 64 + session 8 + reserved
        // read-ticket slot 64 = 136. Running: user 153 (fact 69 + entry 84) +
        // compaction 154 (fact 73 + entry 81) + fixed = 443. A completed
        // 20-byte summary adds 17 bytes to the fact and 17 to the notice
        // entry = 477. The budget fits running bookkeeping but not the
        // completed summary.
        let record = 64
        let fixed = 2 * record + selectedSession.rawValue.utf8.count
        let userCost = (record + "msg_u".utf8.count)
            + (record + "msg_u:0".utf8.count + "msg_u".utf8.count + "question".utf8.count)
        let runningCost = (record + "msg_c1".utf8.count + "run".utf8.count)
            + (record + "msg_c1:0".utf8.count + "msg_c1".utf8.count + "run".utf8.count)
        let runningBudget = fixed + userCost + runningCost
        let endedBudget = runningBudget + (("0123456789abcdefghij".utf8.count - 3) * 2)
        let budget = runningBudget
        #expect(runningBudget == 443)
        #expect(endedBudget == 477)
        #expect(budget == 443)

        var projection = try makeProjection(maxTextBytes: budget)
        let runningPage = try testPage([
            userJSON("msg_u", "question", created: 1),
            compactionJSON("msg_c1", status: "running", summary: "run", created: 2)
        ], next: nil)
        _ = projection.applyPage(runningPage, older: false)
        #expect(projection.state.messages.count == 2)
        #expect(projection.retainedBytes == runningBudget)

        let oversizedSummary = "0123456789abcdefghij"
        let invalidation = projection.receive(try testEvent("""
        {
          "id": "evt_c1", "created": 3, "type": "session.compaction.ended",
          "data": {"sessionID": "ses_root", "reason": "manual",
                   "text": "\(oversizedSummary)"}
        }
        """))
        #expect(invalidation.read == .window)
        #expect(projection.state.messages.count == 2)

        let ticket = try projection.beginRead(
            target: .window, generation: 1, subscriptionGeneration: 0
        )
        let outcome = projection.finishRead(
            ticket: ticket,
            result: .window(try testPage([
                userJSON("msg_u", "question", created: 1),
                compactionJSON("msg_c1", status: "completed", summary: oversizedSummary, created: 2)
            ], next: nil))
        )
        guard case .applied = outcome else {
            Issue.record("expected the completed compaction page to apply: \(outcome)")
            return
        }

        // The completed compaction keeps an ordered omission slot but retains
        // no summary and no copyable content.
        #expect(projection.state.messages.map(\.id) == ["msg_u", "msg_c1"])
        #expect(projection.state.entries.map(\.kind) == [
            .user(text: "question", canRevert: true)
        ])
        #expect(projection.state.syncReasons.contains(.locallyOmitted))
        // The omission placeholder is an answer slot with no text, so copy is
        // empty rather than falling back to an earlier reply.
        #expect(projection.state.replyText(through: nil) == "")
        #expect(projection.state.replyFooters.isEmpty)
        #expect(projection.retainedBytes <= budget)
        let encoded = String(
            decoding: try JSONEncoder().encode(projection.state), as: UTF8.self
        )
        #expect(!encoded.contains(oversizedSummary))
    }
    @Test func rawOrdinalEventsNeverInsertRows() throws {
        var projection = try makeProjection()
        let page = try testPage([
            assistantJSON("msg_a", parts: [textPart("zero"), textPart("one")])
        ])
        _ = projection.applyPage(page, older: false)
        let baseline = projection.state

        _ = projection.receive(try testEvent(textDeltaJSON(
            "evt_ordinal_one", messageID: "msg_a", ordinal: 1, delta: "one"
        )))
        _ = projection.receive(try testEvent(textDeltaJSON(
            "evt_ordinal_zero", messageID: "msg_a", ordinal: 0, delta: "zero"
        )))

        #expect(projection.state.entries == baseline.entries)
        #expect(projection.state.entries.map(\.id) == ["msg_a:0", "msg_a:1"])
        #expect(projection.flush().isEmpty)
    }
    @Test func toolLifecycleInvalidatesAndAuthoritativeReadCompletes() throws {
        let body = "TOOL_BODY_SENTINEL_4B"
        var projection = try makeProjection()
        _ = projection.applyPage(try testPage([
            assistantJSON("msg_tool", created: 1, parts: [
                historyToolPart(
                    id: "tool_shell", name: "shell",
                    status: "completed", command: "ls",
                    content: "SHELL_OUTPUT_SENTINEL", error: nil
                ),
                historyToolPart(
                    id: "tool_read", name: "read",
                    status: "error", path: "a",
                    content: body, error: "boom"
                )
            ])
        ]), older: false)

        let invalidation = projection.receive(try testEvent("""
        {
          "id": "evt_shell_success_replay", "created": 1004,
          "type": "session.tool.success",
          "data": {"sessionID": "ses_root", "assistantMessageID": "msg_tool",
                   "id": "tool_shell", "executed": true,
                   "content": [{"type": "text", "text": "SHELL_OUTPUT_SENTINEL"}]}
        }
        """))
        #expect(invalidation.read == .message("msg_tool"))
        #expect(projection.state.entries.count == 2)

        let ticket = try projection.beginRead(
            target: .message("msg_tool"), generation: 1, subscriptionGeneration: 0
        )
        let replacement = try testMessage(assistantJSON(
            "msg_tool", created: 1, parts: [
                historyToolPart(
                    id: "tool_shell", name: "shell",
                    status: "completed", command: "ls",
                    content: "SHELL_OUTPUT_SENTINEL", error: nil
                ),
                historyToolPart(
                    id: "tool_read", name: "read",
                    status: "error", path: "a",
                    content: body, error: "boom"
                )
            ]
        ))
        _ = projection.finishRead(ticket: ticket, result: .message(replacement))

        let shell = try #require(toolSummary(in: projection.state, toolID: "tool_shell"))
        #expect(shell.name == "shell")
        #expect(shell.state == .completed)
        let read = try #require(toolSummary(in: projection.state, toolID: "tool_read"))
        #expect(read.state == .failed)
        #expect(projection.state.entries.count == 2)
        let encoded = String(
            decoding: try JSONEncoder().encode(projection.state), as: UTF8.self
        )
        #expect(!encoded.contains(body))
        #expect(!encoded.contains("SHELL_OUTPUT_SENTINEL"))
    }

    /// 2.2.7 mid-output continuation: `failAssistant` publishes `session.step.failed`
    /// on the same assistant first, `retry.wait` then publishes
    /// `session.retry.scheduled` with the same error, and `Outcome.Continue`
    /// publishes `session.synthetic` before starting a new assistant. Both failure
    /// events are invalidations only; the wire row owns the completed, error and
    /// retry fields. The product suppresses the error notice while a retry notice
    /// is present. A terminal `session.step.failed` without retry shows the
    /// typed error. Replay of the old failure cannot resurrect a stale notice.
    @Test func durableProviderFailureAndRetryReplayMatchesFreshRead() throws {
        var projection = try makeProjection()
        _ = projection.applyPage(try testPage([
            userJSON("msg_u", "question", created: 1),
            assistantJSON("msg_a", created: 2, parts: [textPart("partial")])
        ], next: nil), older: false)
        let initial = projection.state

        let sameError = #"{"type":"provider.rate-limit","message":"Provider rate limit reached"}"#
        let failure = try testEvent(stepFailedJSON(
            "evt_step_failed", messageID: "msg_a", errorJSON: sameError, created: 4
        ))
        guard case .step(let failedStep) = failure.data else {
            Issue.record("expected a typed failed step event")
            return
        }
        #expect(failedStep.kind == .failed)
        #expect(failedStep.error == "Provider rate limit reached")
        #expect(failure.transcriptInvalidation?.messageID == "msg_a")
        let failureInvalidation = projection.receive(failure)
        #expect(failureInvalidation.read == .message("msg_a"))
        #expect(projection.state.entries == initial.entries)
        #expect(projection.state.messages == initial.messages)

        let retry = try testEvent(retryJSON(
            "evt_retry", messageID: "msg_a", attempt: 2, at: 3000, errorJSON: sameError
        ))
        guard case .retry(let retryEvent) = retry.data else {
            Issue.record("expected a typed retry event")
            return
        }
        #expect(retryEvent.sessionID == "ses_root")
        #expect(retryEvent.assistantMessageID == "msg_a")
        #expect(retryEvent.attempt == 2)
        #expect(retryEvent.error == "Provider rate limit reached")
        let retryInvalidation = projection.receive(retry)
        #expect(retryInvalidation.read == .message("msg_a"))
        #expect(projection.state.entries == initial.entries)
        #expect(projection.state.messages == initial.messages)

        // The mid-output continuation row keeps both the terminal error and the
        // retry on the completed assistant. The product shows only the retry notice.
        let midOutputRow = try testMessage(assistantJSON(
            "msg_a", created: 2, completed: 4,
            parts: [textPart("partial")],
            error: sameError,
            retry: #"{"attempt":2,"at":3000,"error":{"type":"provider.rate-limit","message":"Provider rate limit reached"}}"#
        ))
        let midTicket = try projection.beginRead(
            target: .message("msg_a"), generation: 1, subscriptionGeneration: 0
        )
        let midOutcome = projection.finishRead(ticket: midTicket, result: .message(midOutputRow))
        guard case .applied = midOutcome else {
            Issue.record("expected the mid-output assistant row to replace")
            return
        }
        let midNotices = entryNotices(in: projection.state)
        #expect(midNotices.map(\.kind) == [.retry])
        #expect(midNotices.map(\.text) == ["Provider rate limit reached"])
        #expect(midNotices.first?.retry == OpenCodeRetryNotice(attempt: 2, at: projectionDate(3000)))
        #expect(projection.state.entries.map(\.id) == [
            "msg_u:0", "msg_a:0", "msg_a:1"
        ])

        // The continuation publishes a synthetic row and then starts a new assistant.
        let synthetic = try testEvent("""
        {"id":"evt_synthetic","created":5,"type":"session.synthetic",
         "data":{"sessionID":"ses_root","text":"CONTINUE_AFTER_INCOMPLETE_STREAM"}}
        """)
        let syntheticInvalidation = projection.receive(synthetic)
        #expect(syntheticInvalidation.read == .window)
        #expect(projection.state.entries.map(\.id) == [
            "msg_u:0", "msg_a:0", "msg_a:1"
        ])

        let stepStarted = try testEvent(stepStartedJSON(
            "evt_step_started_b", messageID: "msg_b", created: 6
        ))
        let startedInvalidation = projection.receive(stepStarted)
        #expect(startedInvalidation.read == .window)
        #expect(projection.state.entries.map(\.id) == [
            "msg_u:0", "msg_a:0", "msg_a:1"
        ])

        let continuationPage = try testPage([
            userJSON("msg_u", "question", created: 1),
            assistantJSON(
                "msg_a", created: 2, completed: 4,
                parts: [textPart("partial")],
                error: sameError,
                retry: #"{"attempt":2,"at":3000,"error":{"type":"provider.rate-limit","message":"Provider rate limit reached"}}"#
            ),
            syntheticJSON("msg_continue", text: "CONTINUE_AFTER_INCOMPLETE_STREAM", created: 5),
            assistantJSON("msg_b", created: 6, parts: [textPart("fresh attempt")])
        ], next: nil)
        let windowTicket = try projection.beginRead(
            target: .window, generation: 1, subscriptionGeneration: 0
        )
        let windowOutcome = projection.finishRead(
            ticket: windowTicket, result: .window(continuationPage)
        )
        guard case .applied = windowOutcome else {
            Issue.record("expected the continuation window to apply")
            return
        }
        #expect(projection.state.entries.map(\.id) == [
            "msg_u:0", "msg_a:0", "msg_a:1", "msg_continue:0", "msg_b:0"
        ])
        #expect(entryNotices(in: projection.state).map(\.kind) == [.retry, .info])
        #expect(entryNotices(in: projection.state).map(\.text) == [
            "Provider rate limit reached", "CONTINUE_AFTER_INCOMPLETE_STREAM"
        ])

        // A fresh projection with the same continuation page must match exactly.
        var fresh = try makeProjection()
        _ = fresh.applyPage(try testPage([
            userJSON("msg_u", "question", created: 1),
            assistantJSON(
                "msg_a", created: 2, completed: 4,
                parts: [textPart("partial")],
                error: sameError,
                retry: #"{"attempt":2,"at":3000,"error":{"type":"provider.rate-limit","message":"Provider rate limit reached"}}"#
            ),
            syntheticJSON("msg_continue", text: "CONTINUE_AFTER_INCOMPLETE_STREAM", created: 5),
            assistantJSON("msg_b", created: 6, parts: [textPart("fresh attempt")])
        ], next: nil), older: false)
        #expect(fresh.state.messages == projection.state.messages)
        #expect(fresh.state.entries == projection.state.entries)
        #expect(fresh.state.replyFooters == projection.state.replyFooters)
        #expect(fresh.state.currentTurn == projection.state.currentTurn)
        #expect(fresh.state.bottom == projection.state.bottom)

        // Replay of the stale failure event only invalidates the row; a reread
        // returns the completed row with the same retry notice and no stale error.
        let replayInvalidation = projection.receive(failure)
        #expect(replayInvalidation.read == .message("msg_a"))
        #expect(projection.state.entries == fresh.state.entries)
        #expect(projection.state.currentTurn == fresh.state.currentTurn)
        #expect(projection.state.bottom == fresh.state.bottom)
        #expect(entryNotices(in: projection.state).map(\.kind) == [.retry, .info])

        let lateTicket = try projection.beginRead(
            target: .message("msg_a"), generation: 1, subscriptionGeneration: 0
        )
        let lateOutcome = projection.finishRead(ticket: lateTicket, result: .message(midOutputRow))
        guard case .applied = lateOutcome else {
            Issue.record("expected the late replay reread to apply")
            return
        }
        #expect(projection.state.entries == fresh.state.entries)
        #expect(projection.state.currentTurn == fresh.state.currentTurn)
        #expect(projection.state.bottom == fresh.state.bottom)
        #expect(entryNotices(in: projection.state).map(\.kind) == [.retry, .info])

        // A foreign assistant row cannot be applied to the A ticket.
        let foreignTicket = try projection.beginRead(
            target: .message("msg_a"), generation: 1, subscriptionGeneration: 0
        )
        let foreignOutcome = projection.finishRead(
            ticket: foreignTicket,
            result: .message(try testMessage(assistantJSON(
                "msg_b", created: 6, parts: [textPart("foreign row")]
            )))
        )
        #expect(foreignOutcome == .stale)
        #expect(projection.state.entries == fresh.state.entries)

        // A terminal `session.step.failed` with no `session.retry.scheduled` clears
        // any retry and shows the typed provider error. The event itself only
        // invalidates its assistant; the reread row carries the failure.
        let terminalPage = try testPage([
            userJSON("msg_u", "question", created: 1),
            assistantJSON("msg_c", created: 7, parts: [textPart("terminal attempt")])
        ], next: nil)
        var terminalProjection = try makeProjection()
        _ = terminalProjection.applyPage(terminalPage, older: false)
        let terminalFailure = try testEvent(stepFailedJSON(
            "evt_terminal_failed", messageID: "msg_c", errorJSON: sameError, created: 8
        ))
        guard case .step(let terminalStep) = terminalFailure.data else {
            Issue.record("expected a typed terminal failed step event")
            return
        }
        #expect(terminalStep.kind == .failed)
        #expect(terminalStep.error == "Provider rate limit reached")
        let terminalInvalidation = terminalProjection.receive(terminalFailure)
        #expect(terminalInvalidation.read == .message("msg_c"))
        #expect(entryNotices(in: terminalProjection.state).isEmpty)
        let terminalTicket = try terminalProjection.beginRead(
            target: .message("msg_c"), generation: 1, subscriptionGeneration: 0
        )
        let terminalRow = try testMessage(assistantJSON(
            "msg_c", created: 7, completed: 8,
            parts: [textPart("terminal attempt")],
            error: sameError
        ))
        let terminalOutcome = terminalProjection.finishRead(
            ticket: terminalTicket, result: .message(terminalRow)
        )
        guard case .applied = terminalOutcome else {
            Issue.record("expected the terminal row to replace")
            return
        }
        #expect(entryNotices(in: terminalProjection.state).map(\.kind) == [.error])
        #expect(entryNotices(in: terminalProjection.state).map(\.text) == [
            "Provider rate limit reached"
        ])
    }

    /// Before provider output, 2.4.x retry metadata projects onto the same
    /// assistant row. The retry event only invalidates it; the row keeps the
    /// retry notice until an authoritative replacement clears it.
    @Test func retryBeforeOutputReusesTheSameAssistantRow() throws {
        let sameError = #"{"type":"provider.rate-limit","message":"Provider rate limit reached"}"#
        let retry = #"{"attempt":1,"at":3000,"error":{"type":"provider.rate-limit","message":"Provider rate limit reached"}}"#
        var projection = try makeProjection()
        _ = projection.applyPage(try testPage([
            userJSON("msg_u", "question", created: 1),
            assistantJSON("msg_a", created: 2, parts: [])
        ], next: nil), older: false)

        let invalidation = projection.receive(try testEvent(retryJSON(
            "evt_retry_pre_output", messageID: "msg_a", attempt: 1, at: 3000,
            errorJSON: sameError
        )))
        #expect(invalidation.read == .message("msg_a"))
        #expect(projection.state.entries.map(\.messageID) == ["msg_u"])

        let ticket = try projection.beginRead(
            target: .message("msg_a"), generation: 1, subscriptionGeneration: 0
        )
        let outcome = projection.finishRead(
            ticket: ticket,
            result: .message(try testMessage(assistantJSON(
                "msg_a", created: 2, parts: [], retry: retry
            )))
        )
        guard case .applied = outcome else {
            Issue.record("expected the pre-output retry row to replace")
            return
        }
        #expect(projection.state.messages.map(\.id) == ["msg_u", "msg_a"])
        #expect(projection.state.entries.map(\.messageID) == ["msg_u", "msg_a"])
        #expect(entryNotices(in: projection.state).map(\.kind) == [.retry])

        // The next attempt reuses A. Its authoritative row clears the retry.
        let reused = try projection.beginRead(
            target: .message("msg_a"), generation: 1, subscriptionGeneration: 0
        )
        _ = projection.finishRead(
            ticket: reused,
            result: .message(try testMessage(assistantJSON(
                "msg_a", created: 2, completed: 3500,
                parts: [textPart("retried attempt")]
            )))
        )
        #expect(projection.state.messages.map(\.id) == ["msg_u", "msg_a"])
        #expect(projection.state.entries.map(\.messageID) == ["msg_u", "msg_a"])
        #expect(entryNotices(in: projection.state).isEmpty)
    }

    /// After provider output, 2.4.x retry creates a fresh assistant row and no
    /// synthetic continuation. While the retry is pending, the terminal row's
    /// error is suppressed only by its own retry metadata. The fresh Step.Started
    /// clears that retry, making the earlier error visible again; a later
    /// terminal failure on the fresh row has no retry metadata and stays visible.
    @Test func retryAfterOutputStartsFreshAssistantWithoutSyntheticContinuation() throws {
        let sameError = #"{"type":"provider.rate-limit","message":"Provider rate limit reached"}"#
        let retry = #"{"attempt":2,"at":3000,"error":{"type":"provider.rate-limit","message":"Provider rate limit reached"}}"#
        var projection = try makeProjection()
        _ = projection.applyPage(try testPage([
            userJSON("msg_u", "question", created: 1),
            assistantJSON("msg_a", created: 2, parts: [textPart("partial")])
        ], next: nil), older: false)

        // Replay order proven by 2.4.2: Step.Failed A, RetryScheduled A, then a
        // fresh Step.Started B. No synthetic transcript message is published.
        let failure = projection.receive(try testEvent(stepFailedJSON(
            "evt_step_failed_a", messageID: "msg_a", errorJSON: sameError, created: 2500
        )))
        #expect(failure.read == .message("msg_a"))
        let retryInvalidation = projection.receive(try testEvent(retryJSON(
            "evt_retry_a", messageID: "msg_a", attempt: 2, at: 3000,
            errorJSON: sameError
        )))
        #expect(retryInvalidation.read == .message("msg_a"))

        // The waiting row carries both error and retry; only its own retry
        // notice is display content while the retry is pending.
        let waitingTicket = try projection.beginRead(
            target: .message("msg_a"), generation: 1, subscriptionGeneration: 0
        )
        _ = projection.finishRead(
            ticket: waitingTicket,
            result: .message(try testMessage(assistantJSON(
                "msg_a", created: 2, completed: 2500,
                parts: [textPart("partial")], error: sameError, retry: retry
            )))
        )
        #expect(entryNotices(in: projection.state).map(\.kind) == [.retry])

        let started = projection.receive(try testEvent(stepStartedJSON(
            "evt_step_started_b", messageID: "msg_b", created: 3500
        )))
        #expect(started.read == .window)

        // Step.Started B clears A's retry and records A as completed at B's
        // start. A's provider error is then visible; no synthetic row exists.
        let page = try testPage([
            userJSON("msg_u", "question", created: 1),
            assistantJSON(
                "msg_a", created: 2, completed: 3500,
                parts: [textPart("partial")], error: sameError
            ),
            assistantJSON("msg_b", created: 3500, parts: [textPart("fresh attempt")])
        ], next: nil)
        let windowTicket = try projection.beginRead(
            target: .window, generation: 1, subscriptionGeneration: 0
        )
        let windowOutcome = projection.finishRead(
            ticket: windowTicket, result: .window(page)
        )
        guard case .applied = windowOutcome else {
            Issue.record("expected the retry continuation window to apply")
            return
        }
        #expect(projection.state.messages.map(\.id) == ["msg_u", "msg_a", "msg_b"])
        #expect(projection.state.messages.map(\.kind) == [.user, .assistant, .assistant])
        let noticeOwners = projection.state.entries.compactMap { entry -> String? in
            guard case .notice = entry.kind else { return nil }
            return entry.messageID
        }
        #expect(noticeOwners == ["msg_a"])
        #expect(entryNotices(in: projection.state).map(\.kind) == [.error])
        #expect(entryNotices(in: projection.state).map(\.text) == [
            "Provider rate limit reached"
        ])

        // A terminal failure on the fresh row also carries no retry metadata, so
        // its own typed provider error remains visible beside A's error.
        let authError = #"{"type":"provider.auth","message":"Authentication required"}"#
        let terminal = projection.receive(try testEvent(stepFailedJSON(
            "evt_step_failed_b", messageID: "msg_b", errorJSON: authError, created: 4000
        )))
        #expect(terminal.read == .message("msg_b"))
        let terminalTicket = try projection.beginRead(
            target: .message("msg_b"), generation: 1, subscriptionGeneration: 0
        )
        _ = projection.finishRead(
            ticket: terminalTicket,
            result: .message(try testMessage(assistantJSON(
                "msg_b", created: 3500, completed: 4000,
                parts: [textPart("fresh attempt")], error: authError
            )))
        )
        #expect(entryNotices(in: projection.state).map(\.kind) == [.error, .error])
        #expect(entryNotices(in: projection.state).map(\.text) == [
            "Provider rate limit reached", "Authentication required"
        ])
        #expect(projection.state.messages.map(\.kind) == [.user, .assistant, .assistant])
    }

    /// 2.2.7's durable `session.tool.failed` names both the owning assistant and
    /// the tool. It is an invalidation, not display content; the authoritative
    /// message read owns the failed tool state. Tool ids are per-message match
    /// keys, so the same id in another resident assistant stays untouched.
    @Test func toolFailureEventScopesToItsAssistantMessage() throws {
        var projection = try makeProjection()
        _ = projection.applyPage(try testPage([
            userJSON("msg_u", "question", created: 1),
            assistantJSON("msg_a", created: 2, parts: [
                textPart("first"),
                historyToolPart(
                    id: "tool_shared", name: "read", status: "completed",
                    path: "a", content: "ok", error: nil
                )
            ]),
            assistantJSON("msg_b", created: 3, parts: [
                textPart("second"),
                historyToolPart(
                    id: "tool_shared", name: "read", status: "running",
                    path: "b", content: nil, error: nil
                )
            ])
        ], next: nil), older: false)
        let initial = projection.state

        let failure = try testEvent(toolFailedJSON(
            "evt_tool_failed", messageID: "msg_b", toolID: "tool_shared",
            errorJSON: #"{"type":"tool.execution","message":"Tool execution failed"}"#,
            created: 4
        ))
        guard case .tool(let failedTool) = failure.data else {
            Issue.record("expected a typed failed tool event")
            return
        }
        #expect(failedTool.kind == .failed)
        #expect(failedTool.error == "Tool execution failed")
        #expect(failure.transcriptInvalidation?.messageID == "msg_b")
        #expect(failure.transcriptInvalidation?.part?.toolID == "tool_shared")
        let invalidation = projection.receive(failure)
        #expect(invalidation.read == .message("msg_b"))
        #expect(projection.state.entries == initial.entries)
        #expect(projection.state.messages == initial.messages)
        #expect(entryNotices(in: projection.state).isEmpty)

        let ticket = try projection.beginRead(
            target: .message("msg_b"), generation: 1, subscriptionGeneration: 0
        )
        let replacement = try testMessage(assistantJSON(
            "msg_b", created: 3, parts: [
                textPart("second"),
                historyToolPart(
                    id: "tool_shared", name: "read", status: "error",
                    path: "b", content: nil, error: "Tool execution failed",
                    errorType: "tool.execution"
                )
            ]
        ))
        let outcome = projection.finishRead(ticket: ticket, result: .message(replacement))
        guard case .applied = outcome else {
            Issue.record("expected the failed tool row to replace")
            return
        }

        #expect(toolSummary(
            in: projection.state, messageID: "msg_a", toolID: "tool_shared"
        )?.state == .completed)
        #expect(toolSummary(
            in: projection.state, messageID: "msg_b", toolID: "tool_shared"
        )?.state == .failed)
        #expect(projection.state.entries.filter { $0.messageID == "msg_a" }.count == 2)
        #expect(projection.state.entries.filter { $0.messageID == "msg_b" }.count == 2)
        #expect(entryNotices(in: projection.state).isEmpty)
    }

    /// Provider and tool failures stay on their authoritative sources: an
    /// assistant `error` frame is a typed provider notice, while a failed tool
    /// part remains a failed tool even in the same row. Neither event text is
    /// reconstructed from an invalidation.
    @Test func providerAndToolFailuresKeepTheirAuthoritativeSources() throws {
        var projection = try makeProjection()
        _ = projection.applyPage(try testPage([
            userJSON("msg_u", "question", created: 1),
            assistantJSON(
                "msg_a", created: 2, completed: 3,
                parts: [
                    textPart("answer"),
                    historyToolPart(
                        id: "tool_failed", name: "read", status: "error",
                        path: "a", content: nil, error: "Tool execution failed",
                        errorType: "tool.execution"
                    )
                ],
                error: #"{"type":"provider.auth","message":"Authentication required"}"#
            )
        ], next: nil), older: false)

        let notices = entryNotices(in: projection.state)
        #expect(notices.map(\.kind) == [.error])
        #expect(notices.map(\.text) == ["Authentication required"])
        let tool = try #require(toolSummary(in: projection.state, toolID: "tool_failed"))
        #expect(tool.state == .failed)
        #expect(projection.state.entries.map(\.kind).contains {
            if case .text("answer") = $0 { return true }
            return false
        })
    }

    /// 2.4.x message reads overlay live tool metadata only onto a running tool
    /// in the named assistant. Progress is an invalidation of that assistant and
    /// its tool part, never displayed text folded from the event; a terminal
    /// success reread clears the overlay.
    @Test func toolProgressOverlayInvalidatesItsAssistantAndEndsAtTerminalRead() throws {
        var projection = try makeProjection()
        _ = projection.applyPage(try testPage([
            userJSON("msg_u", "question", created: 1),
            assistantJSON("msg_a", created: 2, parts: [
                historyToolPart(
                    id: "tool_shared", name: "task", status: "completed",
                    path: "a", content: "first", error: nil
                )
            ]),
            assistantJSON("msg_b", created: 3, parts: [
                historyToolPart(
                    id: "tool_shared", name: "task", status: "completed",
                    path: "b", content: "second", error: nil
                )
            ])
        ], next: nil), older: false)
        let baseline = projection.state

        let progress = try testEvent(toolProgressJSON(
            "evt_tool_progress", messageID: "msg_b", toolID: "tool_shared",
            metadata: #"{"sessionID":"ses_child"}"#, created: 4
        ))
        guard case .tool(let progressEvent) = progress.data else {
            Issue.record("expected a typed tool progress event")
            return
        }
        #expect(progressEvent.kind == .progress)
        #expect(progress.transcriptInvalidation?.messageID == "msg_b")
        #expect(progress.transcriptInvalidation?.part?.toolID == "tool_shared")
        let invalidation = projection.receive(progress)
        #expect(invalidation.read == .message("msg_b"))
        #expect(projection.state.entries == baseline.entries)
        #expect(projection.state.messages == baseline.messages)
        #expect(subagentEntry(
            in: projection.state, messageID: "msg_a", toolID: "tool_shared"
        )?.background == false)

        // Running B's authoritative read carries the live overlay metadata.
        let runningTicket = try projection.beginRead(
            target: .message("msg_b"), generation: 1, subscriptionGeneration: 0
        )
        _ = projection.finishRead(
            ticket: runningTicket,
            result: .message(try testMessage(assistantJSON(
                "msg_b", created: 3, parts: [
                    historyToolPart(
                        id: "tool_shared", name: "task", status: "completed",
                        path: "b", content: "second", error: nil,
                        metadata: #"{"status":"running"}"#
                    )
                ]
            )))
        )
        #expect(subagentEntry(
            in: projection.state, messageID: "msg_b", toolID: "tool_shared"
        )?.background == true)
        #expect(subagentEntry(
            in: projection.state, messageID: "msg_a", toolID: "tool_shared"
        )?.background == false)

        // A terminal success event invalidates the same owner; the reread row no
        // longer carries the live overlay.
        let success = projection.receive(try testEvent(toolSuccessJSON(
            "evt_tool_success", messageID: "msg_b", toolID: "tool_shared", created: 5
        )))
        #expect(success.read == .message("msg_b"))
        let terminalTicket = try projection.beginRead(
            target: .message("msg_b"), generation: 1, subscriptionGeneration: 0
        )
        _ = projection.finishRead(
            ticket: terminalTicket,
            result: .message(try testMessage(assistantJSON(
                "msg_b", created: 3, completed: 5, parts: [
                    historyToolPart(
                        id: "tool_shared", name: "task", status: "completed",
                        path: "b", content: "second", error: nil
                    )
                ]
            )))
        )
        #expect(subagentEntry(
            in: projection.state, messageID: "msg_b", toolID: "tool_shared"
        )?.background == false)
        #expect(subagentEntry(
            in: projection.state, messageID: "msg_a", toolID: "tool_shared"
        )?.background == false)
    }

    // MARK: - TUI display facts (Task 4A)

    @Test func switchMessagesProjectAsNotices() throws {
        var projection = try makeProjection()
        _ = projection.applyPage(try testPage([
            #"{"id":"msg_agent_switch","type":"agent-switched","agent":"build","previous":"plan","time":{"created":1}}"#,
            #"{"id":"msg_model_switch","type":"model-switched","model":{"id":"claude","providerID":"anthropic"},"time":{"created":2}}"#,
            #"{"id":"msg_location_switch","type":"location-switched","location":{"directory":"/work/moved"},"time":{"created":3}}"#
        ], next: nil), older: false)

        #expect(projection.state.messages.map(\.kind) == [
            .agentSwitched, .modelSwitched, .locationSwitched
        ])
        let notices = entryNotices(in: projection.state)
        #expect(notices.map(\.kind) == [.agentSwitched, .modelSwitched, .moved])
        #expect(notices.map(\.text) == ["build", "anthropic/claude", "/work/moved"])
        #expect(notices.allSatisfy { $0.retry == nil && $0.resetAt == nil })
        #expect(!projection.state.bottom.running)
    }

    @Test func syntheticCompletionBecomesRowWithoutStatusEvidence() throws {
        var projection = try makeProjection()
        let page = try testPage([
            userJSON("msg_u", "Question", created: 1),
            assistantJSON("msg_a", created: 2, completed: 3, parts: [textPart("Answer")]),
            idleJSON("msg_idle", created: 4),
            syntheticCompletionJSON(
                id: "msg_done", source: "subagent", agent: "explore", state: "completed",
                description: "Audit complete", childID: "ses_child", created: 5
            ),
            syntheticCompletionJSON(
                id: "msg_shell_done", source: "shell", agent: nil, state: "cancelled",
                description: "Build cancelled", childID: nil, created: 6
            ),
            syntheticCompletionJSON(
                id: "msg_review_failed", source: "subagent", agent: "review", state: "error",
                description: "Review failed", childID: "ses_child_review", created: 7
            ),
            #"{"id":"msg_info","type":"synthetic","text":"model list refreshed","description":"Instructions updated","metadata":{"source":"mcp"},"time":{"created":8}}"#
        ], next: nil)
        _ = projection.applyPage(page, older: false)

        let completions = completionRows(in: projection.state)
        #expect(completions.map(\.source) == [.subagent, .shell, .subagent])
        #expect(completions.map(\.state) == [.completed, .cancelled, .failed])
        #expect(completions.map(\.description) == [
            "Audit complete", "Build cancelled", "Review failed"
        ])
        #expect(completions.map(\.agent) == ["explore", nil, "review"])
        #expect(completions.map(\.childSessionID) == [
            HarnessSessionID("ses_child"), nil, HarnessSessionID("ses_child_review")
        ])
        #expect(projection.state.entries.filter { $0.messageID == "msg_done" }.count == 1)

        let notices = entryNotices(in: projection.state)
        #expect(notices.map(\.kind) == [.info])
        #expect(notices.first?.text == "Instructions updated")

        // Completion rows are presentation only: they do not move the running state or
        // close/duplicate the reply footer produced by the idle boundary.
        #expect(!projection.state.bottom.running)
        #expect(projection.state.replyFooters.count == 1)
        #expect(projection.state.replyFooters.first?.boundaryMessageID == "msg_idle")
        #expect(projection.state.replyFooters.first?.lastEntryID == "msg_a:0")
    }

    @Test func compactionNativeCancelledAndTokensProject() throws {
        var projection = try makeProjection()
        _ = projection.applyPage(try testPage([
            compactionDisplayJSON(
                id: "msg_compaction_native", status: "completed", summary: "Provider window",
                reason: "auto", native: #"{"messages":[{"role":"user"}]}"#,
                tokens: #"{"input":1,"output":2,"reasoning":3,"cache":{"read":4,"write":5}}"#,
                created: 1
            ),
            compactionDisplayJSON(
                id: "msg_compaction_standard", status: "completed", summary: "Standard",
                reason: "manual", created: 2
            ),
            compactionDisplayJSON(
                id: "msg_compaction_cancelled", status: "failed", reason: "auto",
                error: #"{"type":"aborted","message":"cancelled"}"#, created: 3
            ),
            compactionDisplayJSON(
                id: "msg_compaction_failed", status: "failed", reason: "auto",
                error: #"{"type":"compaction","message":"boom"}"#, created: 4
            )
        ], next: nil), older: false)

        let native = try #require(projection.state.messages.first {
            $0.id == "msg_compaction_native"
        })
        #expect(native.compaction == .completed(summary: "Provider window", native: true))
        #expect(native.compactionTokens == OpenCodeCompactionTokens(input: 10, output: 5))
        let standard = try #require(projection.state.messages.first {
            $0.id == "msg_compaction_standard"
        })
        #expect(standard.compaction == .completed(summary: "Standard", native: false))
        #expect(standard.compactionTokens == nil)
        let cancelled = try #require(projection.state.messages.first {
            $0.id == "msg_compaction_cancelled"
        })
        #expect(cancelled.compaction == .cancelled)
        #expect(cancelled.compactionTokens == nil)
        let failed = try #require(projection.state.messages.first {
            $0.id == "msg_compaction_failed"
        })
        #expect(failed.compaction == .failed(error: "boom"))

        #expect(projection.state.entries.contains {
            $0.messageID == "msg_compaction_cancelled"
        })
        let notices = entryNotices(in: projection.state)
        #expect(notices.contains { $0.kind == .error && $0.text == "boom" })
        #expect(!notices.contains { $0.kind == .error && $0.text == "cancelled" })
        #expect(!projection.state.bottom.running)
    }

    @Test func pendingCompactionAppearsAndClearsWhenStarted() throws {
        var projection = try makeProjection()
        _ = projection.apply(try testEvent("""
        {
          "id": "evt_inbox_compaction", "created": 1000,
          "type": "session.inbox.enqueued",
          "data": {
            "sessionID": "ses_root", "inboxID": "msg_compaction_queued",
            "item": {"type": "compaction", "payload": {}, "delivery": "queue"}
          }
        }
        """))
        #expect(projection.state.pendingCompactionID == "msg_compaction_queued")

        _ = projection.apply(try testEvent("""
        {
          "id": "evt_compaction_started", "created": 2000,
          "type": "session.compaction.started",
          "data": {"sessionID": "ses_root", "reason": "manual", "inputID": "msg_compaction_queued"}
        }
        """))
        #expect(projection.state.pendingCompactionID == nil)

        var userInbox = try makeProjection()
        _ = userInbox.apply(try testEvent("""
        {
          "id": "evt_inbox_user", "created": 1000, "type": "session.inbox.enqueued",
          "data": {
            "sessionID": "ses_root", "inboxID": "msg_user_queued",
            "item": {"type": "user", "payload": {"text": "next"}, "delivery": "queue"}
          }
        }
        """))
        #expect(userInbox.state.pendingCompactionID == nil)
    }

    @Test func footerCarriesAgentProviderModelVariantDurationSpeedAndInterrupted() throws {
        var projection = try makeProjection()
        _ = projection.applyPage(try testPage([
            userJSON("msg_u", "Question", created: 1000),
            assistantJSON(
                "msg_a1", created: 2000, streamed: 3000, completed: 3500,
                agent: "plan", providerID: "anthropic", modelID: "claude", variant: "low",
                tokens: #"{"input":10,"output":20,"reasoning":10,"cache":{"read":1,"write":1}}"#,
                parts: [textPart("first")]
            ),
            assistantJSON(
                "msg_a2", created: 4000, streamed: 7000, completed: 8000,
                agent: "build", providerID: "openai", modelID: "gpt-5.5", variant: "high",
                tokens: #"{"input":10,"output":40,"reasoning":20,"cache":{"read":1,"write":1}}"#,
                parts: [textPart("second")]
            ),
            idleJSON("msg_idle", created: 9000)
        ], next: nil), older: false)

        let footer = try #require(projection.state.replyFooters.first)
        #expect(footer.line == OpenCodeTurnLine(
            agent: "build",
            providerID: "openai",
            modelID: "gpt-5.5",
            variant: "high",
            tokensPerSecond: 22.5
        ))
        #expect(footer.duration == 7)
        #expect(!footer.interrupted)

        let first = try #require(projection.state.messages.first { $0.id == "msg_a1" })
        #expect(first.assistantStreamed == projectionDate(3000))
        #expect(first.generatedTokens == 30)
        let second = try #require(projection.state.messages.first { $0.id == "msg_a2" })
        #expect(second.assistantStreamed == projectionDate(7000))
        #expect(second.generatedTokens == 60)
        #expect(!projection.state.bottom.running)
    }

    @Test func footerDurationAndSpeedAreNilWithoutLoadedInput() throws {
        var projection = try makeProjection()
        _ = projection.applyPage(try testPage([
            idleJSON("msg_idle_before", created: 1),
            assistantJSON(
                "msg_a", created: 2, streamed: 3000, completed: 5000,
                tokens: #"{"input":1,"output":10,"reasoning":5,"cache":{"read":0,"write":0}}"#,
                parts: [textPart("Answer")]
            ),
            idleJSON("msg_idle_after", created: 6000)
        ], next: nil), older: false)

        let footer = try #require(projection.state.replyFooters.first)
        #expect(footer.boundaryMessageID == "msg_idle_after")
        #expect(footer.duration == nil)
        #expect(footer.line == OpenCodeTurnLine(
            agent: "build",
            providerID: "provider",
            modelID: "model",
            variant: nil,
            tokensPerSecond: nil
        ))
        #expect(!footer.interrupted)
    }

    @Test func footerSpeedExcludesTimeToFirstTokenWhenPresent() throws {
        var current = try makeProjection(version: "2.4.2")
        _ = current.applyPage(try testPage([
            userJSON("msg_u", "Question", created: 1000),
            assistantJSON(
                "msg_a", created: 2000, firstToken: 2500, streamed: 3000, completed: 3500,
                tokens: #"{"input":1,"output":20,"reasoning":10,"cache":{"read":0,"write":0}}"#,
                parts: [textPart("answer")]
            ),
            idleJSON("msg_idle", created: 4000)
        ], next: nil), older: false)

        let footer = try #require(current.state.replyFooters.first)
        // 30 generated tokens over the 500 ms after the first streamed token.
        #expect(footer.line.tokensPerSecond == 60)
        #expect(footer.duration == 2.5)

        // 2.2.x has no firstToken field and keeps counting from request dispatch.
        var legacy = try makeProjection(version: "2.2.7")
        _ = legacy.applyPage(try testPage([
            userJSON("msg_u", "Question", created: 1000),
            assistantJSON(
                "msg_a", created: 2000, streamed: 3000, completed: 3500,
                tokens: #"{"input":1,"output":20,"reasoning":10,"cache":{"read":0,"write":0}}"#,
                parts: [textPart("answer")]
            ),
            idleJSON("msg_idle", created: 4000)
        ], next: nil), older: false)

        let legacyFooter = try #require(legacy.state.replyFooters.first)
        #expect(legacyFooter.line.tokensPerSecond == 30)
        #expect(legacyFooter.duration == 2.5)
    }

    @Test func runningSpeedExcludesTimeToFirstToken() throws {
        var current = try makeProjection(version: "2.4.2")
        _ = current.applyPage(try testPage([
            userJSON("msg_u", "Question", created: 1000),
            assistantJSON(
                "msg_a", created: 2000, firstToken: 2500, streamed: 3000,
                tokens: #"{"input":1,"output":10,"reasoning":10,"cache":{"read":0,"write":0}}"#,
                parts: [textPart("answer")]
            )
        ], next: nil), older: false)
        #expect(current.state.currentTurn?.line.tokensPerSecond == 40)

        var legacy = try makeProjection(version: "2.2.7")
        _ = legacy.applyPage(try testPage([
            userJSON("msg_u", "Question", created: 1000),
            assistantJSON(
                "msg_a", created: 2000, streamed: 3000,
                tokens: #"{"input":1,"output":10,"reasoning":10,"cache":{"read":0,"write":0}}"#,
                parts: [textPart("answer")]
            )
        ], next: nil), older: false)
        #expect(legacy.state.currentTurn?.line.tokensPerSecond == 20)
    }

    @Test func footerSpeedWeightsStepsByStreamedDuration() throws {
        var projection = try makeProjection()
        _ = projection.applyPage(try testPage([
            userJSON("msg_u", "Question", created: 1000),
            assistantJSON(
                "msg_a1", created: 2000, streamed: 3000, completed: 3500,
                tokens: #"{"input":1,"output":10,"reasoning":10,"cache":{"read":0,"write":0}}"#,
                parts: [textPart("first")]
            ),
            assistantJSON(
                "msg_a2", created: 4000, streamed: 7000, completed: 8000,
                tokens: #"{"input":1,"output":30,"reasoning":10,"cache":{"read":0,"write":0}}"#,
                parts: [textPart("second")]
            ),
            idleJSON("msg_idle", created: 9000)
        ], next: nil), older: false)

        let footer = try #require(projection.state.replyFooters.first)
        // (20 + 40) tokens / (1000 ms + 3000 ms) = 15 tokens/s, not a mean of
        // the per-step rates (20 and 13.33).
        #expect(footer.line.tokensPerSecond == 15)
        #expect(footer.duration == 7)
    }

    @Test func footerSpeedIsNilWhenAnyStepHasNotStreamed() throws {
        var mixed = try makeProjection()
        _ = mixed.applyPage(try testPage([
            userJSON("msg_u", "Question", created: 1000),
            assistantJSON(
                "msg_a1", created: 2000, streamed: 3000, completed: 3500,
                tokens: #"{"input":1,"output":10,"reasoning":10,"cache":{"read":0,"write":0}}"#,
                parts: [textPart("first")]
            ),
            assistantJSON(
                "msg_a2", created: 4000, completed: 5000,
                tokens: #"{"input":1,"output":20,"reasoning":20,"cache":{"read":0,"write":0}}"#,
                parts: [textPart("second")]
            ),
            idleJSON("msg_idle", created: 6000)
        ], next: nil), older: false)

        let mixedFooter = try #require(mixed.state.replyFooters.first)
        #expect(mixedFooter.duration == 4)
        #expect(mixedFooter.line.tokensPerSecond == nil)

        var zeroDuration = try makeProjection()
        _ = zeroDuration.applyPage(try testPage([
            userJSON("msg_u", "Question", created: 1000),
            assistantJSON(
                "msg_a", created: 2000, streamed: 2000, completed: 3000,
                tokens: #"{"input":1,"output":10,"reasoning":10,"cache":{"read":0,"write":0}}"#,
                parts: [textPart("answer")]
            ),
            idleJSON("msg_idle", created: 4000)
        ], next: nil), older: false)

        let zeroFooter = try #require(zeroDuration.state.replyFooters.first)
        #expect(zeroFooter.duration == 2)
        // A zero total duration is unavailable, not an infinite or zero speed.
        #expect(zeroFooter.line.tokensPerSecond == nil)

        var zeroTokens = try makeProjection()
        _ = zeroTokens.applyPage(try testPage([
            userJSON("msg_u", "Question", created: 1000),
            assistantJSON(
                "msg_a", created: 2000, streamed: 3000, completed: 4000,
                tokens: #"{"input":1,"output":0,"reasoning":0,"cache":{"read":0,"write":0}}"#,
                parts: [textPart("answer")]
            ),
            idleJSON("msg_idle", created: 5000)
        ], next: nil), older: false)

        let zeroTokenFooter = try #require(zeroTokens.state.replyFooters.first)
        #expect(zeroTokenFooter.duration == 3)
        #expect(zeroTokenFooter.line.tokensPerSecond == nil)
    }

    @Test func currentTurnHasNoSpeedDuringFirstStep() throws {
        var projection = try makeProjection()
        _ = projection.applyPage(try testPage([
            userJSON("msg_u", "Question", created: 1000)
        ], next: nil), older: false)

        let beforeAssistant = try #require(projection.state.currentTurn)
        #expect(beforeAssistant == OpenCodeRunningTurn(
            line: OpenCodeTurnLine(
                agent: nil, providerID: nil, modelID: nil, variant: nil, tokensPerSecond: nil
            ),
            startedAt: projectionDate(1000)
        ))
        #expect(projection.state.replyFooters.isEmpty)

        _ = projection.applyPage(try testPage([
            userJSON("msg_u", "Question", created: 1000),
            assistantJSON(
                "msg_a", created: 2000,
                agent: "build", providerID: "openai", modelID: "gpt-5.5", variant: "high",
                parts: [textPart("partial")]
            )
        ], next: nil), older: false)

        let running = try #require(projection.state.currentTurn)
        #expect(running == OpenCodeRunningTurn(
            line: OpenCodeTurnLine(
                agent: "build",
                providerID: "openai",
                modelID: "gpt-5.5",
                variant: "high",
                tokensPerSecond: nil
            ),
            startedAt: projectionDate(1000)
        ))

        // Text deltas are invalidations, never a token estimate. They also must not
        // mutate the authoritative text or produce a Host-timed turn update.
        let invalidation = projection.receive(try testEvent(textDeltaJSON(
            "evt_text_during_first_step", messageID: "msg_a", ordinal: 0, delta: " more"
        )))
        #expect(invalidation.read == .message("msg_a"))
        #expect(!invalidation.updates.contains { update in
            if case .textDelta = update { return true }
            return false
        })
        #expect(projection.state.currentTurn == running)
        #expect(projection.state.entries.map(\.kind).last == .text("partial"))
        #expect(projection.state.currentTurn?.line.tokensPerSecond == nil)
        #expect(projection.state.replyFooters.isEmpty)
        #expect(projection.flush().isEmpty)
    }
    @Test func currentTurnSpeedUpdatesWhenStepEndsAndHoldsDuringNextStep() throws {
        var projection = try makeProjection(version: "2.2.7")
        _ = projection.applyPage(try testPage([
            userJSON("msg_u", "Question", created: 1000),
            assistantJSON(
                "msg_a1", created: 2000, streamed: 3000,
                agent: "plan", providerID: "anthropic", modelID: "claude", variant: "low",
                parts: [textPart("working")]
            )
        ], next: nil), older: false)
        #expect(projection.state.currentTurn?.line.tokensPerSecond == nil)

        // Step completion is an M invalidation. Tokens arrive only from the
        // authoritative whole-message read.
        let invalidation = projection.receive(try testEvent(stepEndedTokensJSON(
            "evt_step_1_ended", messageID: "msg_a1", created: 3500,
            output: 90, reasoning: 10
        )))
        #expect(invalidation.read == .message("msg_a1"))
        let ticket = try projection.beginRead(
            target: .message("msg_a1"), generation: 1, subscriptionGeneration: 0
        )
        _ = projection.finishRead(
            ticket: ticket,
            result: .message(try testMessage(assistantJSON(
                "msg_a1", created: 2000, streamed: 3000,
                agent: "plan", providerID: "anthropic", modelID: "claude", variant: "low",
                tokens: #"{"input":1,"output":90,"reasoning":10,"cache":{"read":0,"write":0}}"#,
                parts: [textPart("working")]
            )))
        )
        let updated = try #require(projection.state.currentTurn)
        #expect(updated.line.tokensPerSecond == 100)
        #expect(updated.startedAt == projectionDate(1000))
        let first = try #require(projection.state.messages.first { $0.id == "msg_a1" })
        #expect(first.generatedTokens == 100)
        #expect(projection.state.replyFooters.isEmpty)

        // The previous step's completed rate remains visible while this step's
        // authoritative row is still unstreamed.
        _ = projection.applyPage(try testPage([
            userJSON("msg_u", "Question", created: 1000),
            assistantJSON(
                "msg_a1", created: 2000, streamed: 3000,
                agent: "plan", providerID: "anthropic", modelID: "claude", variant: "low",
                tokens: #"{"input":1,"output":90,"reasoning":10,"cache":{"read":0,"write":0}}"#,
                parts: [textPart("working")]
            ),
            assistantJSON(
                "msg_a2", created: 4000,
                agent: "review", providerID: "anthropic", modelID: "claude", variant: "high",
                parts: [textPart("next step")]
            )
        ], next: nil), older: false)

        let held = try #require(projection.state.currentTurn)
        #expect(held == OpenCodeRunningTurn(
            line: OpenCodeTurnLine(
                agent: "review",
                providerID: "anthropic",
                modelID: "claude",
                variant: "high",
                tokensPerSecond: 100
            ),
            startedAt: projectionDate(1000)
        ))
        #expect(projection.state.replyFooters.isEmpty)
    }

    /// 2.4.x distinguishes a new step from the previous completed one. A current
    /// step without its own streamed timestamp does not inherit the previous
    /// step's rate, and Step.Started withholds the old rate until an authoritative
    /// read accounts for the new assistant row. A delayed read and a superseding
    /// start keep the hold; a different turn or selection does not inherit it.
    @Test func currentTurnSpeedWithholdsUntil24StepStartIsAuthoritative() throws {
        var projection = try makeProjection(version: "2.4.2")
        _ = projection.applyPage(try testPage([
            userJSON("msg_u", "Question", created: 1000),
            assistantJSON(
                "msg_a1", created: 2000, firstToken: 2200, streamed: 3000,
                agent: "plan", providerID: "anthropic", modelID: "claude", variant: "low",
                tokens: #"{"input":1,"output":90,"reasoning":10,"cache":{"read":0,"write":0}}"#,
                parts: [textPart("working")]
            )
        ], next: nil), older: false)
        let initialRate = try #require(projection.state.currentTurn?.line.tokensPerSecond)
        #expect(abs(initialRate - 125) < 0.001)

        let started = projection.receive(try testEvent(stepStartedJSON(
            "evt_step_started_a2", messageID: "msg_a2", created: 4000
        )))
        #expect(started.read == .window)
        // The dirty snapshot must not republish A1's rate while A2 is unread.
        #expect(projection.state.syncReasons.contains(.recovering))
        #expect(projection.state.currentTurn?.line.tokensPerSecond == nil)
        #expect(projection.state.messages.map(\.id) == ["msg_u", "msg_a1"])

        // A window read captured before A2 existed cannot account for the step.
        let delayed = try projection.beginRead(
            target: .window, generation: 1, subscriptionGeneration: 0
        )
        _ = projection.finishRead(
            ticket: delayed,
            result: .window(try testPage([
                userJSON("msg_u", "Question", created: 1000),
                assistantJSON(
                    "msg_a1", created: 2000, firstToken: 2200, streamed: 3000,
                    agent: "plan", providerID: "anthropic", modelID: "claude", variant: "low",
                    tokens: #"{"input":1,"output":90,"reasoning":10,"cache":{"read":0,"write":0}}"#,
                    parts: [textPart("working")]
                )
            ], next: nil))
        )
        #expect(projection.state.currentTurn?.line.tokensPerSecond == nil)

        // A superseding step start owns the hold; a read that contains the older
        // A2 but not the newer A3 cannot clear it.
        let superseding = projection.receive(try testEvent(stepStartedJSON(
            "evt_step_started_a3", messageID: "msg_a3", created: 5000
        )))
        #expect(superseding.read == .window)
        let olderPage = try projection.beginRead(
            target: .window, generation: 1, subscriptionGeneration: 0
        )
        _ = projection.finishRead(
            ticket: olderPage,
            result: .window(try testPage([
                userJSON("msg_u", "Question", created: 1000),
                assistantJSON(
                    "msg_a1", created: 2000, firstToken: 2200, streamed: 3000,
                    agent: "plan", providerID: "anthropic", modelID: "claude", variant: "low",
                    tokens: #"{"input":1,"output":90,"reasoning":10,"cache":{"read":0,"write":0}}"#,
                    parts: [textPart("working")]
                ),
                assistantJSON(
                    "msg_a2", created: 4000,
                    agent: "review", providerID: "anthropic", modelID: "claude", variant: "high",
                    parts: [textPart("next step")]
                )
            ], next: nil))
        )
        #expect(projection.state.currentTurn?.line.tokensPerSecond == nil)

        // The authoritative window for A3 clears the hold, but A1+A2+A3 still has
        // an unstreamed step, so no rate is published yet.
        let current = try projection.beginRead(
            target: .window, generation: 1, subscriptionGeneration: 0
        )
        _ = projection.finishRead(
            ticket: current,
            result: .window(try testPage([
                userJSON("msg_u", "Question", created: 1000),
                assistantJSON(
                    "msg_a1", created: 2000, firstToken: 2200, streamed: 3000,
                    agent: "plan", providerID: "anthropic", modelID: "claude", variant: "low",
                    tokens: #"{"input":1,"output":90,"reasoning":10,"cache":{"read":0,"write":0}}"#,
                    parts: [textPart("working")]
                ),
                assistantJSON(
                    "msg_a2", created: 4000, firstToken: 4100, streamed: 4300, completed: 4500,
                    agent: "review", providerID: "anthropic", modelID: "claude", variant: "high",
                    tokens: #"{"input":1,"output":10,"reasoning":0,"cache":{"read":0,"write":0}}"#,
                    parts: [textPart("next step")]
                ),
                assistantJSON(
                    "msg_a3", created: 5000,
                    agent: "review", providerID: "anthropic", modelID: "claude", variant: "high",
                    parts: [textPart("third step")]
                )
            ], next: nil))
        )
        #expect(projection.state.currentTurn?.line.tokensPerSecond == nil)

        // A3's streamed row completes the turn and its own first-token window is
        // part of the weighted rate.
        let ended = projection.receive(try testEvent(stepEndedTokensJSON(
            "evt_step_ended_a3", messageID: "msg_a3", created: 5500,
            output: 30, reasoning: 10
        )))
        #expect(ended.read == .message("msg_a3"))
        let ticket = try projection.beginRead(
            target: .message("msg_a3"), generation: 1, subscriptionGeneration: 0
        )
        _ = projection.finishRead(
            ticket: ticket,
            result: .message(try testMessage(assistantJSON(
                "msg_a3", created: 5000, firstToken: 5100, streamed: 5500,
                agent: "review", providerID: "anthropic", modelID: "claude", variant: "high",
                tokens: #"{"input":1,"output":30,"reasoning":10,"cache":{"read":0,"write":0}}"#,
                parts: [textPart("third step")]
            )))
        )
        let complete = try #require(projection.state.currentTurn)
        let rate = try #require(complete.line.tokensPerSecond)
        #expect(abs(rate - 150.0 / 1.4) < 0.001)
        #expect(complete.startedAt == projectionDate(1000))
    }

    @Test func stepStartedBeforeInputResidentClearsWhenStepIsAdmitted() throws {
        var projection = try makeProjection(version: "2.4.2")
        _ = projection.applyPage(try testPage([
            userJSON("msg_u1", "First", created: 1000),
            assistantJSON(
                "msg_a1", created: 2000, firstToken: 2200, streamed: 3000,
                tokens: #"{"input":1,"output":90,"reasoning":10,"cache":{"read":0,"write":0}}"#,
                parts: [textPart("first")]
            ),
            idleJSON("msg_idle", created: 4000)
        ], next: nil), older: false)

        let early = projection.receive(try testEvent(stepStartedJSON(
            "evt_step_started_early", messageID: "msg_a2", created: 6000
        )))
        #expect(early.read == .window)

        // The window admits the exact step and its streamed body.
        _ = projection.applyPage(try testPage([
            userJSON("msg_u1", "First", created: 1000),
            assistantJSON(
                "msg_a1", created: 2000, firstToken: 2200, streamed: 3000,
                tokens: #"{"input":1,"output":90,"reasoning":10,"cache":{"read":0,"write":0}}"#,
                parts: [textPart("first")]
            ),
            idleJSON("msg_idle", created: 4000),
            userJSON("msg_u2", "Second", created: 5000),
            assistantJSON(
                "msg_a2", created: 6000, firstToken: 6100, streamed: 6200,
                tokens: #"{"input":1,"output":20,"reasoning":0,"cache":{"read":0,"write":0}}"#,
                parts: [textPart("second")]
            )
        ], next: nil), older: false)
        let rate = try #require(projection.state.currentTurn?.line.tokensPerSecond)
        #expect(abs(rate - 200) < 0.001)
    }

    @Test func stepStartAheadOfNewTurnWindowWithholdsNewTurnsPartialRate() throws {
        var projection = try makeProjection(version: "2.4.2")
        let turnA = [
            userJSON("msg_ua", "First", created: 1000),
            assistantJSON(
                "msg_a1", created: 2000, firstToken: 2200, streamed: 3000,
                tokens: #"{"input":1,"output":100,"reasoning":0,"cache":{"read":0,"write":0}}"#,
                parts: [textPart("first")]
            )
        ]
        _ = projection.applyPage(try testPage(turnA, next: nil), older: false)
        let initialRate = try #require(projection.state.currentTurn?.line.tokensPerSecond)
        #expect(abs(initialRate - 125) < 0.001)

        let delayed = try projection.beginRead(
            target: .window, generation: 1, subscriptionGeneration: 0
        )
        _ = projection.receive(try testEvent(stepStartedJSON(
            "evt_b2", messageID: "msg_b2", created: 7000
        )))
        let turnB = turnA + [
            idleJSON("msg_idle_a", created: 4000),
            userJSON("msg_ub", "Second", created: 5000),
            assistantJSON(
                "msg_b1", created: 6000, firstToken: 6100, streamed: 6600,
                tokens: #"{"input":1,"output":20,"reasoning":0,"cache":{"read":0,"write":0}}"#,
                parts: [textPart("second")]
            )
        ]
        let outcome = projection.finishRead(
            ticket: delayed, result: .window(try testPage(turnB, next: nil))
        )
        guard case .applied(_, _, let followUp) = outcome else {
            Issue.record("Expected partial window to be admitted")
            return
        }
        #expect(followUp == .window)
        #expect(projection.state.currentTurn?.startedAt == projectionDate(5000))
        #expect(projection.state.currentTurn?.line.tokensPerSecond == nil)

        let current = try projection.beginRead(
            target: .window, generation: 1, subscriptionGeneration: 0
        )
        _ = projection.finishRead(ticket: current, result: .window(try testPage(turnB + [
            assistantJSON(
                "msg_b2", created: 7000, firstToken: 7100, streamed: 7600,
                tokens: #"{"input":1,"output":40,"reasoning":0,"cache":{"read":0,"write":0}}"#,
                parts: [textPart("next step")]
            )
        ], next: nil)))
        #expect(projection.state.currentTurn?.line.tokensPerSecond == 60)
    }

    @Test func historyViewDoesNotAccountForUnadmittedStepOrBoundary() throws {
        var projection = try makeProjection(version: "2.4.2")
        let turn = [
            idleJSON("msg_idle_before", created: 1000),
            userJSON("msg_u", "Question", created: 2000),
            assistantJSON(
                "msg_a1", created: 3000, firstToken: 3500, streamed: 4000,
                tokens: #"{"input":1,"output":20,"reasoning":0,"cache":{"read":0,"write":0}}"#,
                parts: [textPart("first step")]
            )
        ]
        _ = projection.applyPage(try testPage(turn, next: "prev"), older: false)
        let older = try projection.beginRead(
            target: .older(cursor: "prev"), generation: 1, subscriptionGeneration: 0
        )
        _ = projection.finishRead(ticket: older, result: .older(try testPage([
            userJSON("msg_old", "History", created: 500)
        ], next: nil)))
        #expect(projection.state.currentTurn?.line.tokensPerSecond == 40)

        _ = projection.receive(try testEvent(stepStartedJSON(
            "evt_a2", messageID: "msg_a2", created: 5000
        )))
        let withStep = turn + [assistantJSON(
            "msg_a2", created: 5000, parts: [textPart("next step")]
        )]
        let ended = turn + [idleJSON("msg_idle_after", created: 6000)]
        for rows in [withStep, ended] {
            let ticket = try projection.beginRead(
                target: .window, generation: 1, subscriptionGeneration: 0
            )
            _ = projection.finishRead(ticket: ticket, result: .window(try testPage(rows)))
            #expect(projection.state.messages.map(\.id) == [
                "msg_old", "msg_idle_before", "msg_u", "msg_a1"
            ])
            #expect(projection.state.currentTurn?.startedAt == projectionDate(2000))
            #expect(projection.state.currentTurn?.line.tokensPerSecond == nil)
        }
        _ = projection.receive(try testEvent("""
        {"id":"evt_idle_after","created":6000,"type":"session.execution.succeeded",
         "data":{"sessionID":"ses_root"}}
        """))
        #expect(projection.state.currentTurn?.line.tokensPerSecond == nil)

        #expect(projection.requestRefresh(generation: 1) == .window)
        let refresh = try projection.beginRead(
            target: .window, generation: 1, subscriptionGeneration: 0
        )
        _ = projection.finishRead(ticket: refresh, result: .window(try testPage(ended)))
        #expect(projection.state.currentTurn == nil)
        _ = projection.applyPage(try testPage(ended + [
            userJSON("msg_next", "Next", created: 7000),
            assistantJSON(
                "msg_b1", created: 8000, firstToken: 8500, streamed: 9000,
                tokens: #"{"input":1,"output":30,"reasoning":0,"cache":{"read":0,"write":0}}"#,
                parts: [textPart("next turn")]
            )
        ]), older: false)
        #expect(projection.state.currentTurn?.line.tokensPerSecond == 60)
    }

    @Test func delayedReadOfSameAssistantCannotAccountForItsRestart() throws {
        var projection = try makeProjection(version: "2.4.2")
        let input = userJSON("msg_u", "Question", created: 1000)
        let old = assistantJSON(
            "msg_a", created: 2000, firstToken: 2500, streamed: 3000,
            tokens: #"{"input":1,"output":20,"reasoning":0,"cache":{"read":0,"write":0}}"#,
            parts: [textPart("old attempt")]
        )
        _ = projection.applyPage(try testPage([input, old]), older: false)
        #expect(projection.state.currentTurn?.line.tokensPerSecond == 40)

        let delayed = try projection.beginRead(
            target: .message("msg_a"), generation: 1, subscriptionGeneration: 0
        )
        _ = projection.receive(try testEvent(stepStartedJSON(
            "evt_restart", messageID: "msg_a", created: 4500, started: 4000
        )))
        _ = projection.finishRead(ticket: delayed, result: .message(try testMessage(old)))
        #expect(projection.state.currentTurn?.line.tokensPerSecond == nil)

        let fresh = try projection.beginRead(
            target: .window, generation: 1, subscriptionGeneration: 0
        )
        _ = projection.finishRead(ticket: fresh, result: .window(try testPage([input, assistantJSON(
            "msg_a", created: 4000, firstToken: 4500, streamed: 5000,
            tokens: #"{"input":1,"output":30,"reasoning":0,"cache":{"read":0,"write":0}}"#,
            parts: [textPart("new attempt")]
        )])))
        #expect(projection.state.currentTurn?.line.tokensPerSecond == 60)
    }

    /// The admitted turn boundary follows the held start time. A later turn
    /// or selection must not inherit the hold.
    @Test func currentTurnSpeedHoldDoesNotLeakAcrossTurnsOrSelection() throws {
        var projection = try makeProjection(version: "2.4.2")
        _ = projection.applyPage(try testPage([
            userJSON("msg_u1", "First", created: 1000),
            assistantJSON(
                "msg_a1", created: 2000, firstToken: 2200, streamed: 3000,
                tokens: #"{"input":1,"output":90,"reasoning":10,"cache":{"read":0,"write":0}}"#,
                parts: [textPart("first")]
            )
        ], next: nil), older: false)
        let initialRate = try #require(projection.state.currentTurn?.line.tokensPerSecond)
        #expect(abs(initialRate - 125) < 0.001)

        _ = projection.receive(try testEvent(stepStartedJSON(
            "evt_step_started_missing_a2", messageID: "msg_missing_a2", created: 3500
        )))
        #expect(projection.state.currentTurn?.line.tokensPerSecond == nil)

        // The authoritative page ends the first turn after the held start and
        // starts the second. The missing A2 must not suppress B's rate.
        _ = projection.applyPage(try testPage([
            userJSON("msg_u1", "First", created: 1000),
            assistantJSON(
                "msg_a1", created: 2000, firstToken: 2200, streamed: 3000,
                tokens: #"{"input":1,"output":90,"reasoning":10,"cache":{"read":0,"write":0}}"#,
                parts: [textPart("first")]
            ),
            idleJSON("msg_idle", created: 4000),
            userJSON("msg_u2", "Second", created: 5000),
            assistantJSON(
                "msg_a2", created: 6000, firstToken: 6100, streamed: 6200,
                tokens: #"{"input":1,"output":20,"reasoning":0,"cache":{"read":0,"write":0}}"#,
                parts: [textPart("second")]
            )
        ], next: nil), older: false)
        let secondTurnRate = try #require(projection.state.currentTurn?.line.tokensPerSecond)
        #expect(abs(secondTurnRate - 200) < 0.001)

        // A selection change also discards the old hold.
        _ = projection.receive(try testEvent(stepStartedJSON(
            "evt_step_started_a3", messageID: "msg_a3", created: 7000
        )))
        #expect(projection.state.currentTurn?.line.tokensPerSecond == nil)
        _ = projection.updateSelectionGeneration(2)
        #expect(projection.state.selectionGeneration == 2)
        let selectedRate = try #require(projection.state.currentTurn?.line.tokensPerSecond)
        #expect(abs(selectedRate - 200) < 0.001)
    }

    @Test func currentTurnClearsAtIdle() throws {
        var projection = try makeProjection()
        _ = projection.applyPage(try testPage([
            userJSON("msg_u", "Question", created: 1000),
            assistantJSON(
                "msg_a", created: 2000, streamed: 3000, completed: 4000,
                tokens: #"{"input":1,"output":20,"reasoning":10,"cache":{"read":0,"write":0}}"#,
                parts: [textPart("Answer")]
            ),
            idleJSON("msg_idle", created: 5000)
        ], next: nil), older: false)

        #expect(projection.state.currentTurn == nil)
        let footer = try #require(projection.state.replyFooters.first)
        #expect(footer.duration == 3)
        #expect(footer.line.tokensPerSecond == 30)
        #expect(!projection.state.bottom.running)
    }

    @Test func currentTurnNeverBecomesStatusEvidence() throws {
        var projection = try makeProjection()
        _ = projection.applyPage(try testPage([
            userJSON("msg_u", "Question", created: 1000),
            assistantJSON(
                "msg_a", created: 2000, streamed: 3000,
                parts: [textPart("working")]
            )
        ], next: nil), older: false)
        #expect(projection.state.currentTurn != nil)
        #expect(!projection.state.bottom.running)

        _ = projection.apply(try testEvent("""
        {
          "id": "evt_running_started", "created": 2500,
          "type": "session.execution.started", "data": {"sessionID": "ses_root"}
        }
        """))
        #expect(projection.state.bottom.running)

        let hydration = try projection.beginRead(
            target: .window, generation: 1, subscriptionGeneration: 0
        )
        _ = projection.finishRead(
            ticket: hydration,
            result: .window(try testPage([
                userJSON("msg_u", "Question", created: 1000),
                assistantJSON(
                    "msg_a", created: 2000, streamed: 3000,
                    parts: [textPart("working")]
                )
            ], next: nil))
        )

        let invalidation = projection.receive(try testEvent(stepEndedTokensJSON(
            "evt_status_step_ended", messageID: "msg_a", created: 3500,
            output: 90, reasoning: 10
        )))
        #expect(invalidation.read == .message("msg_a"))
        let ticket = try projection.beginRead(
            target: .message("msg_a"), generation: 1, subscriptionGeneration: 0
        )
        _ = projection.finishRead(
            ticket: ticket,
            result: .message(try testMessage(assistantJSON(
                "msg_a", created: 2000, streamed: 3000,
                tokens: #"{"input":1,"output":90,"reasoning":10,"cache":{"read":0,"write":0}}"#,
                parts: [textPart("working")]
            )))
        )
        #expect(projection.state.currentTurn?.line.tokensPerSecond == 100)
        // A running turn line is presentation only; it never closes the execution,
        // creates a footer, or substitutes a notice/completion row.
        #expect(projection.state.bottom.running)
        #expect(projection.state.replyFooters.isEmpty)
        #expect(entryNotices(in: projection.state).isEmpty)
        #expect(completionRows(in: projection.state).isEmpty)
    }
    @Test func footerTokenSumOverflowYieldsNilSpeed() throws {
        let assistant1 = OpenCodeV2Message(
            id: "msg_a1",
            fact: OpenCodeMessageFact(
                id: "msg_a1", kind: .assistant, created: projectionDate(2000),
                assistantCompleted: projectionDate(3500),
                assistantStreamed: projectionDate(3000),
                generatedTokens: 1 << 62
            ),
            turn: OpenCodeV2TurnMetadata(
                agent: "build", providerID: "provider", modelID: "model",
                variant: nil, interrupted: false
            ),
            parts: [OpenCodeV2MessagePart(kind: .text("first"), created: projectionDate(2000))]
        )
        let assistant2 = OpenCodeV2Message(
            id: "msg_a2",
            fact: OpenCodeMessageFact(
                id: "msg_a2", kind: .assistant, created: projectionDate(4000),
                assistantCompleted: projectionDate(6500),
                assistantStreamed: projectionDate(6000),
                generatedTokens: 1 << 62
            ),
            turn: OpenCodeV2TurnMetadata(
                agent: "build", providerID: "provider", modelID: "model",
                variant: nil, interrupted: false
            ),
            parts: [OpenCodeV2MessagePart(kind: .text("second"), created: projectionDate(4000))]
        )
        let page = OpenCodeV2MessagePage(
            messages: [
                OpenCodeV2Message(
                    id: "msg_u",
                    fact: OpenCodeMessageFact(
                        id: "msg_u", kind: .user, created: projectionDate(1000)
                    )
                ),
                assistant1,
                assistant2,
                OpenCodeV2Message(
                    id: "msg_idle",
                    fact: OpenCodeMessageFact(
                        id: "msg_idle", kind: .idle, created: projectionDate(7000)
                    )
                )
            ],
            next: nil,
            previous: nil
        )
        var projection = try makeProjection()
        _ = projection.applyPage(page, older: false)

        let footer = try #require(projection.state.replyFooters.first)
        #expect(footer.line.tokensPerSecond == nil)
        #expect(footer.duration != nil)
    }

    @Test func runningTokenSumOverflowYieldsNilSpeed() throws {
        let assistant1 = OpenCodeV2Message(
            id: "msg_a1",
            fact: OpenCodeMessageFact(
                id: "msg_a1", kind: .assistant, created: projectionDate(2000),
                assistantStreamed: projectionDate(3000),
                generatedTokens: 1 << 62
            ),
            turn: OpenCodeV2TurnMetadata(
                agent: "build", providerID: "provider", modelID: "model",
                variant: nil, interrupted: false
            ),
            parts: [OpenCodeV2MessagePart(kind: .text("first"), created: projectionDate(2000))]
        )
        let assistant2 = OpenCodeV2Message(
            id: "msg_a2",
            fact: OpenCodeMessageFact(
                id: "msg_a2", kind: .assistant, created: projectionDate(4000),
                assistantStreamed: projectionDate(6000),
                generatedTokens: 1 << 62
            ),
            turn: OpenCodeV2TurnMetadata(
                agent: "build", providerID: "provider", modelID: "model",
                variant: nil, interrupted: false
            ),
            parts: [OpenCodeV2MessagePart(kind: .text("second"), created: projectionDate(4000))]
        )
        let page = OpenCodeV2MessagePage(
            messages: [
                OpenCodeV2Message(
                    id: "msg_u",
                    fact: OpenCodeMessageFact(
                        id: "msg_u", kind: .user, created: projectionDate(1000)
                    )
                ),
                assistant1,
                assistant2
            ],
            next: nil,
            previous: nil
        )
        var projection = try makeProjection()
        _ = projection.applyPage(page, older: false)

        let running = try #require(projection.state.currentTurn)
        #expect(running.line.tokensPerSecond == nil)
        #expect(running.startedAt == projectionDate(1000))
    }

    @Test func currentTurnChangesReachIncrementalConsumers() throws {
        var projection = try makeProjection()
        var consumer = ConsumerTurnState()

        consumer.apply(projection.applyPage(try testPage([
            userJSON("msg_u", "Question", created: 1000)
        ], next: nil), older: false))
        #expect(consumer.currentTurn == OpenCodeRunningTurn(
            line: emptyTurnLine,
            startedAt: projectionDate(1000)
        ))

        consumer.apply(projection.applyPage(try testPage([
            userJSON("msg_u", "Question", created: 1000),
            assistantJSON(
                "msg_a1", created: 2000, streamed: 3000,
                agent: "plan", providerID: "anthropic", modelID: "claude", variant: "low",
                parts: [textPart("working")]
            )
        ], next: nil), older: false))
        #expect(consumer.currentTurn?.line == OpenCodeTurnLine(
            agent: "plan", providerID: "anthropic", modelID: "claude",
            variant: "low", tokensPerSecond: nil
        ))

        _ = projection.receive(try testEvent(stepEndedTokensJSON(
            "evt_consumer_step_ended", messageID: "msg_a1", created: 3500,
            output: 90, reasoning: 10
        )))
        let ticket = try projection.beginRead(
            target: .message("msg_a1"), generation: 1, subscriptionGeneration: 0
        )
        let completion = projection.finishRead(
            ticket: ticket,
            result: .message(try testMessage(assistantJSON(
                "msg_a1", created: 2000, streamed: 3000,
                agent: "plan", providerID: "anthropic", modelID: "claude", variant: "low",
                tokens: #"{"input":1,"output":90,"reasoning":10,"cache":{"read":0,"write":0}}"#,
                parts: [textPart("working")]
            )))
        )
        if case .applied(let updates, _, _) = completion {
            consumer.apply(updates)
        } else {
            Issue.record("expected the token replacement to apply")
        }
        #expect(consumer.currentTurn?.line.tokensPerSecond == 100)

        consumer.apply(projection.applyPage(try testPage([
            userJSON("msg_u", "Question", created: 1000),
            assistantJSON(
                "msg_a1", created: 2000, streamed: 3000,
                agent: "plan", providerID: "anthropic", modelID: "claude", variant: "low",
                tokens: #"{"input":1,"output":90,"reasoning":10,"cache":{"read":0,"write":0}}"#,
                parts: [textPart("working")]
            ),
            assistantJSON(
                "msg_a2", created: 4000,
                agent: "review", providerID: "anthropic", modelID: "claude", variant: "high",
                parts: [textPart("next")]
            )
        ], next: nil), older: false))
        // 2.2.x keeps the previous step's completed rate while the fresh step is
        // still unstreamed.
        #expect(consumer.currentTurn == OpenCodeRunningTurn(
            line: OpenCodeTurnLine(
                agent: "review", providerID: "anthropic", modelID: "claude",
                variant: "high", tokensPerSecond: 100
            ),
            startedAt: projectionDate(1000)
        ))

        consumer.apply(projection.applyPage(try testPage([
            userJSON("msg_u", "Question", created: 1000),
            assistantJSON(
                "msg_a1", created: 2000, streamed: 3000,
                agent: "plan", providerID: "anthropic", modelID: "claude", variant: "low",
                tokens: #"{"input":1,"output":90,"reasoning":10,"cache":{"read":0,"write":0}}"#,
                parts: [textPart("working")]
            ),
            assistantJSON(
                "msg_a2", created: 4000,
                agent: "review", providerID: "anthropic", modelID: "claude", variant: "high",
                parts: [textPart("next")]
            ),
            idleJSON("msg_idle", created: 5000)
        ], next: nil), older: false))
        #expect(consumer.currentTurn == nil)
    }
    @Test func authoritativePagesThatEvictTheTurnInputReachIncrementalConsumers() throws {
        let variants: [(label: String, newMessage: String, liveID: String, expectedEntryIDs: [String])] = [
            (
                "text",
                assistantJSON("msg_live_text", created: 3, parts: [textPart("new")]),
                "msg_live_text",
                ["msg_a:0", "msg_live_text:0"]
            ),
            (
                "empty",
                assistantJSON("msg_live_empty", created: 3, parts: []),
                "msg_live_empty",
                ["msg_a:0"]
            ),
            (
                "tool",
                assistantJSON("msg_live_tool", created: 3, parts: [
                    historyToolPart(
                        id: "tool_live", name: "shell", status: "completed",
                        command: "ls", content: "ok", error: nil
                    )
                ]),
                "msg_live_tool",
                ["msg_a:0", "msg_live_tool:0"]
            )
        ]

        for variant in variants {
            var projection = try makeProjection(maxMessages: 2)
            var consumer = ConsumerTurnState()
            consumer.apply(projection.applyPage(try testPage([
                userJSON("msg_u", "Question", created: 1000),
                assistantJSON("msg_a", created: 2000, parts: [textPart("working")])
            ], next: nil), older: false))
            #expect(consumer.currentTurn?.startedAt == projectionDate(1000))

            // The recent page overlaps on msg_a and appends one new row, so the
            // cap evicts the oldest complete unit (the user input).
            consumer.apply(projection.applyPage(try testPage([
                assistantJSON("msg_a", created: 2000, parts: [textPart("working")]),
                variant.newMessage
            ], next: nil), older: false))

            #expect(consumer.currentTurn == nil, "\(variant.label)")
            #expect(
                consumer.sequences.enumerated().allSatisfy { $0.offset + 1 == Int($0.element) },
                "\(variant.label): updates must not skip a sequence"
            )
            #expect(projection.state.currentTurn == nil, "\(variant.label)")
            #expect(
                projection.state.messages.map(\.id) == ["msg_a", variant.liveID],
                "\(variant.label)"
            )
            #expect(
                projection.state.entries.map(\.id) == variant.expectedEntryIDs,
                "\(variant.label)"
            )
            #expect(projection.state.replyFooters.isEmpty, "\(variant.label)")
        }
    }
    @Test func pageSubagentRowKeepsIdentityThroughAuthoritativeFailure() throws {
        let subagentTool = """
        {"type":"tool","id":"tool_page_sub","name":"subagent","time":{"created":2},"state":{"status":"running","input":{"description":"Audit","agent":"explore"},"metadata":{"sessionID":"ses_child_page"}}}
        """
        var projection = try makeProjection()
        _ = projection.applyPage(try testPage([
            assistantJSON("msg_page_sub", created: 1, parts: [subagentTool])
        ], next: nil), older: false)
        #expect(projection.state.entries.count == 1)

        _ = projection.receive(try testEvent("""
        {
          "id": "evt_page_sub_progress", "created": 3, "type": "session.tool.progress",
          "data": {"sessionID": "ses_root", "assistantMessageID": "msg_page_sub",
                   "id": "tool_page_sub", "metadata": {}}
        }
        """))
        #expect(projection.state.entries.count == 1)
        var row = try #require(subagentEntry(
            in: projection.state, sessionID: HarnessSessionID("ses_child_page")
        ))
        #expect(row.toolID == "tool_page_sub")
        #expect(row.state == .running)

        let failedTool = """
        {"type":"tool","id":"tool_page_sub","name":"subagent","time":{"created":4},"state":{"status":"error","input":{"description":"Audit","agent":"explore"},"error":{"type":"tool","message":"boom"},"metadata":{"sessionID":"ses_child_page"}}}
        """
        let ticket = try projection.beginRead(
            target: .message("msg_page_sub"), generation: 1, subscriptionGeneration: 0
        )
        let replacement = try testMessage(assistantJSON(
            "msg_page_sub", created: 1, parts: [failedTool]
        ))
        _ = projection.finishRead(ticket: ticket, result: .message(replacement))

        #expect(projection.state.entries.count == 1)
        row = try #require(subagentEntry(
            in: projection.state, sessionID: HarnessSessionID("ses_child_page")
        ))
        #expect(row.toolID == "tool_page_sub")
        #expect(row.state == .failed)
    }
    @Test func interruptedReplyHasNoErrorNoticeAndMarksFooter() throws {
        var projection = try makeProjection()
        _ = projection.applyPage(try testPage([
            userJSON("msg_u", "Run", created: 1000),
            displayAssistantJSON(
                "msg_a", created: 2000, completed: 4000, text: "Partial answer",
                errorType: "unknown", errorMessage: "Step interrupted"
            ),
            idleJSON("msg_idle", created: 5000)
        ], next: nil), older: false)

        let notices = entryNotices(in: projection.state)
        #expect(notices.isEmpty)
        let footer = try #require(projection.state.replyFooters.first)
        #expect(footer.interrupted)
        #expect(footer.duration == 3)
        #expect(footer.lastEntryID == "msg_a:0")
        #expect(!projection.state.bottom.running)
    }

    // MARK: - Fixtures and update access

    private func makeProjection(
        maxMessages: Int = 300,
        maxTextBytes: Int = 16 << 20,
        version: String = "2.2.7"
    ) throws -> OpenCodeConversationProjection {
        try OpenCodeConversationProjection.create(
            session: selectedSession,
            family: family,
            maxMessages: maxMessages,
            maxTextBytes: maxTextBytes,
            runtimeVersion: version
        )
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

    private func testMessage(_ json: String) throws -> OpenCodeV2Message {
        try #require(OpenCodeV2Decoding.message(Data(json.utf8)))
    }

    private func entriesPayload(
        from update: OpenCodeConversationUpdate
    ) -> (upserts: [OpenCodeConversationEntry], removed: [String],
          messages: [OpenCodeMessageFact], footers: [OpenCodeReplyFooter])? {
        guard case .entries(_, let upserts, let removed, let messages, let footers) = update else {
            return nil
        }
        return (upserts, removed, messages, footers)
    }

    private func textDeltaPayload(
        from update: OpenCodeConversationUpdate
    ) -> (entryID: String, delta: String)? {
        guard case .textDelta(_, let entryID, let delta) = update else { return nil }
        return (entryID, delta)
    }

    private func firstEntriesPayload(
        from updates: [OpenCodeConversationUpdate]
    ) throws -> (upserts: [OpenCodeConversationEntry], removed: [String],
                 messages: [OpenCodeMessageFact], footers: [OpenCodeReplyFooter]) {
        let update = try #require(updates.first { entriesPayload(from: $0) != nil })
        return try #require(entriesPayload(from: update))
    }

    private func statePayload(
        from update: OpenCodeConversationUpdate
    ) -> (messages: [OpenCodeMessageFact], footers: [OpenCodeReplyFooter])? {
        switch update {
        case .snapshot(_, let state):
            return (state.messages, state.replyFooters)
        case .entries(_, _, _, let messages, let footers):
            return (messages, footers)
        case .textDelta, .bottom:
            return nil
        }
    }

    private func firstStatePayload(
        from updates: [OpenCodeConversationUpdate]
    ) throws -> (messages: [OpenCodeMessageFact], footers: [OpenCodeReplyFooter]) {
        let update = try #require(updates.first { statePayload(from: $0) != nil })
        return try #require(statePayload(from: update))
    }

    private func firstTextDeltaPayload(
        from updates: [OpenCodeConversationUpdate]
    ) throws -> (entryID: String, delta: String) {
        let update = try #require(updates.first { textDeltaPayload(from: $0) != nil })
        return try #require(textDeltaPayload(from: update))
    }

    private func toolSummary(
        in state: OpenCodeConversationState,
        toolID: String
    ) -> OpenCodeToolSummary? {
        for entry in state.entries {
            guard case .tool(let summary) = entry.kind, summary.toolID == toolID else {
                continue
            }
            return summary
        }
        return nil
    }

    private func toolSummary(
        in state: OpenCodeConversationState,
        messageID: String,
        toolID: String
    ) -> OpenCodeToolSummary? {
        for entry in state.entries where entry.messageID == messageID {
            guard case .tool(let summary) = entry.kind, summary.toolID == toolID else {
                continue
            }
            return summary
        }
        return nil
    }

    private func subagentEntry(
        in state: OpenCodeConversationState,
        sessionID: HarnessSessionID
    ) -> OpenCodeSubagentRow? {
        for entry in state.entries {
            guard case .subagent(let row) = entry.kind,
                  row.sessionID == sessionID else { continue }
            return row
        }
        return nil
    }

    private func subagentEntry(
        in state: OpenCodeConversationState,
        messageID: String,
        toolID: String
    ) -> OpenCodeSubagentRow? {
        for entry in state.entries where entry.messageID == messageID {
            guard case .subagent(let row) = entry.kind, row.toolID == toolID else {
                continue
            }
            return row
        }
        return nil
    }

    private func projectionDate(_ milliseconds: Double) -> Date {
        Date(timeIntervalSince1970: milliseconds / 1000)
    }

    private var emptyTurnLine: OpenCodeTurnLine {
        OpenCodeTurnLine(
            agent: nil, providerID: nil, modelID: nil,
            variant: nil, tokensPerSecond: nil
        )
    }

    private var defaultTurnLine: OpenCodeTurnLine {
        OpenCodeTurnLine(
            agent: "build", providerID: "provider", modelID: "model",
            variant: nil, tokensPerSecond: nil
        )
    }

    private func userJSON(_ id: String, _ text: String, created: Double = 1) -> String {
        """
        {"id":"\(id)","type":"user","time":{"created":\(created)},"text":"\(text)"}
        """
    }

    private func assistantJSON(
        _ id: String,
        created: Double = 1,
        firstToken: Double? = nil,
        streamed: Double? = nil,
        completed: Double? = nil,
        agent: String = "build",
        providerID: String = "provider",
        modelID: String = "model",
        variant: String? = nil,
        tokens: String? = nil,
        parts: [String],
        error: String? = nil,
        retry: String? = nil
    ) -> String {
        let firstTokenField = firstToken.map { ",\"firstToken\":\($0)" } ?? ""
        let streamedField = streamed.map { ",\"streamed\":\($0)" } ?? ""
        let completedField = completed.map { ",\"completed\":\($0)" } ?? ""
        let variantField = variant.map { ",\"variant\":\"\($0)\"" } ?? ""
        let tokensField = tokens.map { ",\"tokens\":\($0)" } ?? ""
        let errorField = error.map { ",\"error\":\($0)" } ?? ""
        let retryField = retry.map { ",\"retry\":\($0)" } ?? ""
        return """
        {"id":"\(id)","type":"assistant","time":{"created":\(created)\(firstTokenField)\(streamedField)\(completedField)},"agent":"\(agent)","model":{"id":"\(modelID)","providerID":"\(providerID)"\(variantField)},"content":[\(parts.joined(separator: ","))]\(tokensField)\(errorField)\(retryField)}
        """
    }

    private func textPart(_ text: String) -> String {
        "{\"type\":\"text\",\"text\":\"\(text)\"}"
    }

    private func historyToolPart(
        id: String,
        name: String,
        status: String,
        command: String? = nil,
        path: String? = nil,
        content: String? = nil,
        error: String?,
        errorType: String = "tool",
        metadata: String? = nil
    ) -> String {
        let input: String
        if let command {
            input = "{\"command\":\"\(command)\"}"
        } else {
            input = "{\"path\":\"\(path ?? "")\"}"
        }
        let contentField = content.map { ",\"content\":[{\"type\":\"text\",\"text\":\"\($0)\"}]" } ?? ""
        let metadataField = metadata.map { ",\"metadata\":\($0)" } ?? ""
        let state: String
        if let error {
            state = """
            {"status":"\(status)","input":\(input),"error":{"type":"\(errorType)","message":"\(error)"}\(contentField)\(metadataField)}
            """
        } else {
            state = """
            {"status":"\(status)","input":\(input)\(contentField)\(metadataField)}
            """
        }
        return """
        {"type":"tool","id":"\(id)","name":"\(name)","time":{"created":2},"state":\(state)}
        """
    }

    private func syntheticJSON(_ id: String, text: String, created: Double = 1) -> String {
        """
        {"id":"\(id)","type":"synthetic","time":{"created":\(created)},"text":"\(text)","description":"\(text)"}
        """
    }

    private func idleJSON(_ id: String, created: Double = 1) -> String {
        """
        {"id":"\(id)","type":"idle","time":{"created":\(created)},"outcome":"succeeded"}
        """
    }

    private func compactionJSON(
        _ id: String,
        status: String,
        summary: String? = nil,
        reason: String = "auto",
        created: Double = 1
    ) -> String {
        let summaryField = summary.map { ",\"summary\":\"\($0)\"" } ?? ""
        return """
        {"id":"\(id)","type":"compaction","time":{"created":\(created)},"status":"\(status)","reason":"\(reason)"\(summaryField)}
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

    private func stepStartedJSON(
        _ id: String, messageID: String, created: Double, started: Double? = nil
    ) -> String {
        """
        {"id":"\(id)","created":\(created),"type":"session.step.started","data":{"sessionID":"ses_root","assistantMessageID":"\(messageID)","agent":"build","model":{"id":"model","providerID":"provider"},"started":\(started ?? created)}}
        """
    }

    private func stepEndedJSON(_ id: String, messageID: String, created: Double) -> String {
        """
        {"id":"\(id)","created":\(created),"type":"session.step.ended","data":{"sessionID":"ses_root","assistantMessageID":"\(messageID)","finish":"stop","cost":0.1,"tokens":{"input":1,"output":2,"reasoning":3,"cache":{"read":4,"write":5}}}}
        """
    }

    private func stepFailedJSON(
        _ id: String,
        messageID: String,
        errorJSON: String,
        created: Double
    ) -> String {
        """
        {"id":"\(id)","created":\(created),"type":"session.step.failed","data":{"sessionID":"ses_root","assistantMessageID":"\(messageID)","error":\(errorJSON),"cost":0.1,"tokens":{"input":1,"output":2,"reasoning":0,"cache":{"read":0,"write":0}}},"durable":{"aggregateID":"ses_root","seq":1,"version":1}}
        """
    }

    private func retryJSON(
        _ id: String,
        messageID: String,
        attempt: Int,
        at: Double,
        errorJSON: String
    ) -> String {
        """
        {"id":"\(id)","created":1,"type":"session.retry.scheduled","data":{"sessionID":"ses_root","assistantMessageID":"\(messageID)","attempt":\(attempt),"at":\(at),"error":\(errorJSON)},"durable":{"aggregateID":"ses_root","seq":2,"version":1}}
        """
    }

    private func toolFailedJSON(
        _ id: String,
        messageID: String,
        toolID: String,
        errorJSON: String,
        created: Double
    ) -> String {
        """
        {"id":"\(id)","created":\(created),"type":"session.tool.failed","data":{"sessionID":"ses_root","assistantMessageID":"\(messageID)","id":"\(toolID)","error":\(errorJSON),"executed":true},"durable":{"aggregateID":"ses_root","seq":1,"version":2}}
        """
    }

    private func toolProgressJSON(
        _ id: String,
        messageID: String,
        toolID: String,
        metadata: String,
        created: Double
    ) -> String {
        """
        {"id":"\(id)","created":\(created),"type":"session.tool.progress","data":{"sessionID":"ses_root","assistantMessageID":"\(messageID)","id":"\(toolID)","metadata":\(metadata)},"durable":{"aggregateID":"ses_root","seq":2,"version":2}}
        """
    }

    private func toolSuccessJSON(
        _ id: String,
        messageID: String,
        toolID: String,
        created: Double
    ) -> String {
        """
        {"id":"\(id)","created":\(created),"type":"session.tool.success","data":{"sessionID":"ses_root","assistantMessageID":"\(messageID)","id":"\(toolID)","content":[{"type":"text","text":"ok"}],"executed":true},"durable":{"aggregateID":"ses_root","seq":3,"version":2}}
        """
    }

    private func firstTokenJSON(
        _ id: String,
        messageID: String,
        created: Double
    ) -> String {
        """
        {"id":"\(id)","created":\(created),"type":"session.step.first-token","data":{"sessionID":"ses_root","assistantMessageID":"\(messageID)"},"durable":{"aggregateID":"ses_root","seq":1,"version":1}}
        """
    }

    private func stepEndedTokensJSON(
        _ id: String,
        messageID: String,
        created: Double,
        output: Int,
        reasoning: Int
    ) -> String {
        """
        {"id":"\(id)","created":\(created),"type":"session.step.ended","data":{"sessionID":"ses_root","assistantMessageID":"\(messageID)","finish":"stop","cost":0.1,"tokens":{"input":1,"output":\(output),"reasoning":\(reasoning),"cache":{"read":0,"write":0}}}}
        """
    }

    private func permissionAskedJSON(_ id: String, sessionID: String) -> String {
        """
        {"id":"\(id)","created":1,"type":"permission.asked","data":{"sessionID":"\(sessionID)","id":"per_1","action":"bash","resources":["ls"],"save":["ls"],"message":"allow?"}}
        """
    }

    private func formCreatedJSON(
        _ id: String,
        formID: String,
        owner: String,
        fields: [String]
    ) -> String {
        """
        {"id":"\(id)","created":1,"type":"form.created","data":{"form":{"id":"\(formID)","sessionID":"\(owner)","title":"Form","fields":[\(fields.joined(separator: ","))]}}}
        """
    }

    private func displayAssistantJSON(
        _ id: String,
        created: Double,
        completed: Double? = nil,
        agent: String = "build",
        providerID: String = "provider",
        modelID: String = "model",
        text: String? = nil,
        errorType: String? = nil,
        errorMessage: String? = nil
    ) -> String {
        let completedField = completed.map { ",\"completed\":\($0)" } ?? ""
        var fields = [
            "\"id\":\"\(id)\"",
            "\"type\":\"assistant\"",
            "\"time\":{\"created\":\(created)\(completedField)}",
            "\"agent\":\"\(agent)\"",
            "\"model\":{\"id\":\"\(modelID)\",\"providerID\":\"\(providerID)\"}"
        ]
        if let text {
            fields.append("\"content\":[{\"type\":\"text\",\"text\":\"\(text)\"}]")
        } else {
            fields.append("\"content\":[]")
        }
        if let errorType, let errorMessage {
            fields.append("\"error\":{\"type\":\"\(errorType)\",\"message\":\"\(errorMessage)\"}")
        }
        return "{\(fields.joined(separator: ","))}"
    }

    private func compactionDisplayJSON(
        id: String,
        status: String,
        summary: String? = nil,
        reason: String = "auto",
        native: String? = nil,
        tokens: String? = nil,
        error: String? = nil,
        created: Double
    ) -> String {
        var fields = [
            "\"id\":\"\(id)\"",
            "\"type\":\"compaction\"",
            "\"time\":{\"created\":\(created)}",
            "\"status\":\"\(status)\"",
            "\"reason\":\"\(reason)\""
        ]
        if let summary {
            fields.append("\"summary\":\"\(summary)\"")
        }
        if let native {
            fields.append("\"native\":\(native)")
        }
        if let tokens {
            fields.append("\"tokens\":\(tokens)")
        }
        if let error {
            fields.append("\"error\":\(error)")
        }
        return "{\(fields.joined(separator: ","))}"
    }

    private func syntheticCompletionJSON(
        id: String,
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

    private func entryNotices(
        in state: OpenCodeConversationState
    ) -> [OpenCodeConversationNotice] {
        state.entries.compactMap { entry in
            guard case .notice(let notice) = entry.kind else { return nil }
            return notice
        }
    }

    private func completionRows(
        in state: OpenCodeConversationState
    ) -> [OpenCodeBackgroundCompletion] {
        state.entries.compactMap { entry in
            guard case .completion(let completion) = entry.kind else { return nil }
            return completion
        }
    }
}

/// Minimal consumer equivalent: it applies only update payloads a real client
/// receives, so a getter-only currentTurn change cannot satisfy the test.
private struct ConsumerTurnState {
    var currentTurn: OpenCodeRunningTurn?
    var sequences: [UInt64] = []

    mutating func apply(_ updates: [OpenCodeConversationUpdate]) {
        for update in updates {
            switch update {
            case .snapshot(let sequence, let state):
                sequences.append(sequence)
                currentTurn = state.currentTurn
            case .entries(let sequence, _, _, _, _),
                 .textDelta(let sequence, _, _),
                 .bottom(let sequence, _):
                sequences.append(sequence)
            }
        }
    }
}
