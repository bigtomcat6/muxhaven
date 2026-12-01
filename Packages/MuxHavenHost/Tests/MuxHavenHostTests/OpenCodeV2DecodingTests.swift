import Foundation
import MuxHavenCore
@testable import MuxHavenHost
import Testing

struct OpenCodeV2DecodingTests {
    @Test func decodesAssistantWithTextReasoningAndTool() throws {
        let message = try #require(OpenCodeV2Decoding.message(wireData("""
        {
          "id": "msg_1",
          "type": "assistant",
          "time": {"created": 1000, "firstToken": 1250, "streamed": 1800, "completed": 2000},
          "agent": "build",
          "model": {"id": "model", "providerID": "provider"},
          "content": [
            {"type": "text", "text": "Hello"},
            {"type": "reasoning", "text": "Thinking"},
            {
              "type": "tool",
              "id": "tool_1",
              "name": "shell",
              "time": {"created": 1500},
              "state": {
                "status": "completed",
                "input": {"command": "ls -la"},
                "content": [{"type": "text", "text": "ok"}]
              }
            }
          ],
          "tokens": {"input": 1, "output": 2, "reasoning": 3, "cache": {"read": 4, "write": 5}},
          "cost": 0.25
        }
        """)))
        #expect(message.id == "msg_1")
        #expect(message.fact.id == "msg_1")
        #expect(message.fact.kind == .assistant)
        #expect(message.fact.created == wireDate(1000))
        #expect(message.fact.assistantStreamed == wireDate(1800))
        #expect(message.fact.assistantCompleted == wireDate(2000))
        #expect(message.turn?.firstToken == wireDate(1250))
        #expect(message.tokens == OpenCodeV2TokenUsage(input: 1, output: 2, reasoning: 3, cacheRead: 4, cacheWrite: 5))
        #expect(message.cost == 0.25)

        let entries = message.entries(ordinal: 7)
        #expect(entries.map(\.id) == ["msg_1:7", "msg_1:8", "msg_1:9"])
        #expect(entries.map(\.messageID) == ["msg_1", "msg_1", "msg_1"])
        #expect(entries.map(\.created) == [wireDate(1000), wireDate(1000), wireDate(1500)])
        #expect(entries[0].kind == .text("Hello"))
        #expect(entries[1].kind == .reasoning("Thinking"))
        #expect(entries[2].kind == .tool(OpenCodeToolSummary(
            toolID: "tool_1", name: "shell", display: .shell,
            summary: "ls -la", state: .completed
        )))
    }

    @Test func toolStatesMap() throws {
        let message = try #require(OpenCodeV2Decoding.message(wireData("""
        {
          "id": "msg_tools",
          "type": "assistant",
          "time": {"created": 1},
          "agent": "build",
          "model": {"id": "model", "providerID": "provider"},
          "content": [
            {
              "type": "tool", "id": "streaming", "name": "read",
              "time": {"created": 1}, "state": {"status": "streaming", "input": "{\\"path\\":\\"a"}
            },
            {
              "type": "tool", "id": "running", "name": "read",
              "time": {"created": 2},
              "state": {"status": "running", "input": {"path": "b"}, "metadata": {}}
            },
            {
              "type": "tool", "id": "completed", "name": "read",
              "time": {"created": 3},
              "state": {"status": "completed", "input": {"path": "c"}, "content": [{"type": "text", "text": "ok"}]}
            },
            {
              "type": "tool", "id": "error", "name": "read",
              "time": {"created": 4},
              "state": {
                "status": "error", "input": {"path": "d"},
                "error": {"type": "tool", "message": "boom"}
              }
            }
          ]
        }
        """)))
        let states = message.entries(ordinal: 0).compactMap { entry -> OpenCodeToolSummary.State? in
            guard case .tool(let tool) = entry.kind else { return nil }
            return tool.state
        }
        #expect(states == [.streaming, .running, .completed, .failed])
    }

    @Test func additionsAreIgnored() throws {
        let message = try #require(OpenCodeV2Decoding.message(wireData("""
        {
          "id": "msg_extra", "type": "assistant", "unexpected": true,
          "time": {"created": 1, "extra": "value"},
          "agent": "build",
          "model": {"id": "model", "providerID": "provider", "extra": 1},
          "content": [
            {"type": "text", "text": "ok", "extra": {"deep": [1, 2, 3]}},
            {
              "type": "tool", "id": "tool", "name": "read", "extra": false,
              "time": {"created": 2, "extra": null},
              "state": {
                "status": "completed", "input": {"path": "a"}, "extra": "kept",
                "content": [{"type": "text", "text": "body", "extra": 1}]
              }
            }
          ],
          "tokens": {"input": 1, "output": 2, "reasoning": 3, "cache": {"read": 4, "write": 5}, "extra": 6}
        }
        """)))
        #expect(message.entries(ordinal: 0).map(\.kind) == [
            .text("ok"),
            .tool(OpenCodeToolSummary(
                toolID: "tool", name: "read", display: .read,
                summary: "a", state: .completed
            ))
        ])

        let page = try OpenCodeV2Decoding.messagePage(wireData("""
        {
          "data": [{
            "id": "msg_page", "type": "synthetic", "text": "notice",
            "time": {"created": 1, "extra": true}, "extra": []
          }],
          "cursor": {"previous": null, "next": "older", "extra": 1},
          "extra": "value"
        }
        """))
        #expect(page.messages.map(\.id) == ["msg_page"])
        #expect(page.next == "older")
        #expect(page.previous == nil)
    }

    @Test func missingRequiredFieldIsUnknownRow() throws {
        let message = try #require(OpenCodeV2Decoding.message(wireData("""
        {
          "id": "msg_parts",
          "type": "assistant",
          "time": {"created": 1},
          "agent": "build",
          "model": {"id": "model", "providerID": "provider"},
          "content": [
            {"type": "text", "text": "ok"},
            {"type": "text"},
            {"type": "text", "text": "ok2"}
          ]
        }
        """)))
        #expect(message.entries(ordinal: 0).map(\.kind) == [.text("ok"), .unknown, .text("ok2")])
    }

    @Test func unknownToolIsGeneric() throws {
        let message = try #require(OpenCodeV2Decoding.message(wireData("""
        {
          "id": "msg_tool",
          "type": "assistant",
          "time": {"created": 1},
          "agent": "build",
          "model": {"id": "model", "providerID": "provider"},
          "content": [{
            "type": "tool", "id": "tool_new", "name": "x-new",
            "time": {"created": 1}, "state": {"status": "running", "input": {}, "metadata": {}}
          }]
        }
        """)))
        #expect(message.entries(ordinal: 0).map(\.kind) == [
            .tool(OpenCodeToolSummary(
                toolID: "tool_new", name: "x-new", display: .generic,
                summary: "", state: .running
            ))
        ])
    }

    @Test func unknownMessageTypeIsSkippedNotInvented() {
        #expect(OpenCodeV2Decoding.message(wireData("""
        {"id": "msg_selected", "type": "agent-selected", "time": {"created": 1}}
        """)) == nil)
        #expect(OpenCodeV2Decoding.message(wireData("""
        {"id": "msg_future", "type": "future-message", "time": {"created": 1}}
        """)) == nil)
    }

    @Test func subagentToolBecomesSubagentEntry() throws {
        let message = try #require(OpenCodeV2Decoding.message(wireData("""
        {
          "id": "msg_subagent",
          "type": "assistant",
          "time": {"created": 1},
          "agent": "build",
          "model": {"id": "model", "providerID": "provider"},
          "content": [{
            "type": "tool", "id": "tool_sub", "name": "subagent",
            "time": {"created": 2},
            "state": {
              "status": "running",
              "input": {"description": "Explore the parser", "agent": "explore"},
              "metadata": {"sessionID": "ses_child"}
            }
          }]
        }
        """)))
        #expect(message.entries(ordinal: 0).map(\.kind) == [
            .subagent(OpenCodeSubagentRow(
                toolID: "tool_sub",
                sessionID: HarnessSessionID("ses_child"),
                agent: "explore",
                description: "Explore the parser",
                model: nil,
                continued: false,
                background: false,
                state: .running
            ))
        ])
    }

    @Test func eventWithoutSessionHasNilSessionID() throws {
        let connected = try #require(wireEvent("""
        {"id": "evt_connected", "created": 1000, "type": "server.connected", "data": {}}
        """))
        #expect(connected.sessionID == nil)
        #expect(connected.data == .serverConnected)

        let rpc = try #require(wireEvent("""
        {
          "id": "evt_rpc", "created": 2000, "type": "rpc.ping",
          "location": {"directory": "/work"}, "data": {"value": 1}
        }
        """))
        #expect(rpc.sessionID == nil)
        #expect(rpc.data == .rpc)
        #expect(rpc.location?.directory == "/work")
    }

    @Test func malformedEventIsNil() {
        #expect(wireEvent(#"{"created": 1, "type": "server.connected", "data": {}}"#) == nil)
        #expect(wireEvent(#"{"id": "evt_missing_created", "type": "server.connected", "data": {}}"#) == nil)
        #expect(wireEvent(#"{"id": "evt_missing_data", "created": 1, "type": "server.connected"}"#) == nil)
        #expect(wireEvent("""
        {"id": "evt_missing_session", "created": 1, "type": "session.execution.succeeded", "data": {}}
        """) == nil)
        #expect(wireEvent("""
        {"id": "evt_bad_reply", "created": 1, "type": "permission.replied",
         "data": {"sessionID": "ses_a", "requestID": "per_1", "reply": "maybe"}}
        """) == nil)
        #expect(wireEvent(#"{"id": "evt_future", "created": 1, "type": "future.event", "data": {}}"#) == nil)
    }

    @Test func eventUsesDataAndNestedSessionOwnership() throws {
        let selected = try #require(wireEvent("""
        {
          "id": "evt_agent", "created": 1000, "type": "session.agent.selected",
          "sessionID": "ses_wire_top_level", "data": {"sessionID": "ses_data", "agent": "build"},
          "durable": {"aggregateID": "ses_data", "seq": 7, "version": 2}
        }
        """))
        #expect(selected.id == "evt_agent")
        #expect(selected.type == "session.agent.selected")
        #expect(selected.created == wireDate(1000))
        #expect(selected.sessionID == "ses_data")
        #expect(selected.durable == OpenCodeV2EventDurable(aggregateID: "ses_data", seq: 7, version: 2))
        #expect(selected.data == .selection(.agent(sessionID: "ses_data", agent: "build", previous: nil)))

        let globalForm = try #require(wireEvent("""
        {
          "id": "evt_form", "created": 2000, "type": "form.created",
          "data": {"form": {
            "id": "frm_1", "sessionID": "global", "title": "Sign in",
            "fields": [{"key": "name", "type": "string"}]
          }}
        }
        """))
        #expect(globalForm.sessionID == nil)
        guard case .formCreated(let formEvent) = globalForm.data else {
            Issue.record("expected form.created data")
            return
        }
        #expect(formEvent.form.id == "frm_1")
        #expect(formEvent.form.owner == .global)
        #expect(formEvent.form.title == "Sign in")

        let connected = try #require(wireEvent("""
        {"id": "evt_connected", "created": 3000, "type": "server.connected", "data": {}}
        """))
        #expect(connected.sessionID == nil)

        let rpc = try #require(wireEvent("""
        {"id": "evt_rpc", "created": 4000, "type": "rpc.call", "data": {"any": true}}
        """))
        #expect(rpc.sessionID == nil)

        let delta = try #require(wireEvent("""
        {
          "id": "evt_delta", "created": 5000, "type": "session.text.delta",
          "data": {"sessionID": "ses_a", "assistantMessageID": "msg_a", "ordinal": 2, "delta": "Hi"}
        }
        """))
        #expect(delta.sessionID == "ses_a")
        #expect(delta.data == .stream(OpenCodeV2StreamEvent(
            kind: .textDelta, sessionID: "ses_a", assistantMessageID: "msg_a",
            ordinal: 2, delta: "Hi", text: nil
        )))
    }

    @Test func switchedTagsDecodeAndSelectedTagsAreUnknown() throws {
        let agent = try #require(OpenCodeV2Decoding.message(wireData("""
        {
          "id": "msg_agent", "type": "agent-switched", "time": {"created": 1},
          "agent": "build", "previous": "plan"
        }
        """)))
        #expect(agent.fact.kind == .agentSwitched)
        #expect(agent.entries(ordinal: 0).map(\.kind) == [
            .notice(OpenCodeConversationNotice(kind: .agentSwitched, text: "build"))
        ])

        let model = try #require(OpenCodeV2Decoding.message(wireData("""
        {
          "id": "msg_model", "type": "model-switched", "time": {"created": 2},
          "model": {"id": "model", "providerID": "provider", "variant": "high"}
        }
        """)))
        #expect(model.fact.kind == .modelSwitched)
        #expect(model.entries(ordinal: 0).map(\.kind) == [
            .notice(OpenCodeConversationNotice(kind: .modelSwitched, text: "provider/model"))
        ])

        #expect(OpenCodeV2Decoding.message(wireData("""
        {"id": "msg_agent_selected", "type": "agent-selected", "time": {"created": 1}, "agent": "build"}
        """)) == nil)
        #expect(OpenCodeV2Decoding.message(wireData("""
        {"id": "msg_model_selected", "type": "model-selected", "time": {"created": 1},
         "model": {"id": "model", "providerID": "provider"}}
        """)) == nil)
    }

    @Test func compactionEndedTextBecomesCompletedSummary() throws {
        let event = try #require(wireEvent("""
        {
          "id": "evt_compact", "created": 1000, "type": "session.compaction.ended",
          "data": {
            "sessionID": "ses_a", "reason": "manual", "text": "Summary of work",
            "native": {"messages": []}, "cost": 0.5,
            "tokens": {"input": 1, "output": 2, "reasoning": 3, "cache": {"read": 4, "write": 5}}
          }
        }
        """))
        #expect(event.sessionID == "ses_a")
        guard case .compaction(let compaction) = event.data else {
            Issue.record("expected compaction data")
            return
        }
        #expect(compaction.kind == .ended)
        #expect(compaction.reason == .manual)
        #expect(compaction.summary == "Summary of work")
        #expect(compaction.delta == nil)
        #expect(compaction.native)
        #expect(compaction.cost == 0.5)
        #expect(compaction.tokens == OpenCodeV2TokenUsage(input: 1, output: 2, reasoning: 3, cacheRead: 4, cacheWrite: 5))
    }

    @Test func assistantCompletedDoesNotMeanReplyCompleted() throws {
        let message = try #require(OpenCodeV2Decoding.message(wireData("""
        {
          "id": "msg_assistant", "type": "assistant", "time": {"created": 1000, "completed": 2000},
          "agent": "build", "model": {"id": "model", "providerID": "provider"},
          "content": [{"type": "text", "text": "one step"}]
        }
        """)))
        #expect(message.fact.kind == .assistant)
        #expect(message.fact.assistantCompleted == wireDate(2000))
        #expect(message.fact.compaction == nil)
        #expect(message.fact.kind != .idle)
    }

    @Test func formsSupportOptionsAndTypedDefaults() throws {
        let form = try OpenCodeV2Decoding.form(wireData("""
        {
          "id": "frm_supported", "sessionID": "ses_root", "title": "Profile",
          "fields": [
            {
              "key": "name", "title": "Name", "description": "Your name", "type": "string",
              "options": [
                {"value": "a", "label": "Option A", "description": "First"},
                {"value": "b", "label": "Option B"}
              ],
              "default": "b", "placeholder": "ignored"
            },
            {"key": "enabled", "type": "boolean", "default": true},
            {
              "key": "tags", "type": "multiselect", "required": true,
              "options": [{"value": "x", "label": "X"}, {"value": "y", "label": "Y"}],
              "default": ["x"]
            }
          ]
        }
        """))
        #expect(form.id == "frm_supported")
        #expect(form.owner == .session(HarnessSessionID("ses_root")))
        #expect(form.title == "Profile")
        guard case .supported(let fields) = form.presentation else {
            Issue.record("expected supported form")
            return
        }
        #expect(fields == [
            OpenCodeFormField(
                key: "name", title: "Name", description: "Your name", type: .string,
                options: [
                    OpenCodeFormOption(value: "a", label: "Option A", description: "First"),
                    OpenCodeFormOption(value: "b", label: "Option B")
                ],
                required: false, defaultValue: .text("b")
            ),
            OpenCodeFormField(key: "enabled", type: .boolean, required: false, defaultValue: .bool(true)),
            OpenCodeFormField(
                key: "tags", type: .multiselect,
                options: [
                    OpenCodeFormOption(value: "x", label: "X"),
                    OpenCodeFormOption(value: "y", label: "Y")
                ],
                required: true, defaultValue: .choices(["x"])
            )
        ])
    }

    @Test func unsupportedFormsPreserveIDOwnerAndTitle() throws {
        let unsupportedFields = [
            #"{"key":"n","type":"number"}"#,
            #"{"key":"i","type":"integer"}"#,
            #"{"key":"e","type":"external","url":"https://example.com"}"#,
            #"{"key":"w","type":"string","when":[{"key":"other","op":"eq","value":"x"}]}"#,
            #"{"key":"h","type":"string","hidden":true}"#,
            #"{"key":"v","type":"string","format":"email"}"#,
            #"{"key":"l","type":"string","minLength":2}"#,
            #"{"key":"p","type":"string","pattern":"^x"}"#,
            #"{"key":"m","type":"multiselect","options":[],"maxItems":2}"#,
            #"{"key":"c","type":"string","custom":true}"#,
            #"{"key":"u","type":"future"}"#
        ]
        for field in unsupportedFields {
            let form = try OpenCodeV2Decoding.form(wireData("""
            {
              "id": "frm_unsupported", "sessionID": "ses_requested", "title": "Questions",
              "fields": [\(field)]
            }
            """))
            #expect(form.id == "frm_unsupported")
            #expect(form.owner == .session(HarnessSessionID("ses_requested")))
            #expect(form.title == "Questions")
            guard case .unsupported(let reason) = form.presentation else {
                Issue.record("expected unsupported form for \(field)")
                continue
            }
            #expect(!reason.isEmpty)
        }

        for owner in ["global", "external-owner"] {
            let form = try OpenCodeV2Decoding.form(wireData("""
            {
              "id": "frm_owner", "sessionID": "\(owner)", "title": "Owner",
              "fields": [{"key": "name", "type": "string"}]
            }
            """))
            let expectedOwner: OpenCodeFormOwner = owner == "global" ? .global : .unknown(owner)
            #expect(form.owner == expectedOwner)
            guard case .unsupported = form.presentation else {
                Issue.record("expected unsupported ownership for \(owner)")
                continue
            }
        }
    }

    @Test func messagePageSkipsUnknownRowsAndPreservesNullableCursors() throws {
        let page = try OpenCodeV2Decoding.messagePage(wireData("""
        {
          "data": [
            {"id": "msg_unknown", "type": "future-message", "time": {"created": 1}},
            {"id": "msg_user", "type": "user", "text": "Hello", "time": {"created": 2}},
            {"id": "msg_bad", "type": "user", "time": {"created": 3}}
          ],
          "cursor": {"previous": null, "next": "older"}
        }
        """))
        #expect(page.messages.map(\.id) == ["msg_user"])
        #expect(page.previous == nil)
        #expect(page.next == "older")
        #expect(throws: (any Error).self) {
            _ = try OpenCodeV2Decoding.messagePage(wireData(
                #"{"data":[]}"#
            ))
        }
    }

    @Test func compactionMessageKeepsCompletedStatusAndMetadata() throws {
        let running = try #require(OpenCodeV2Decoding.message(wireData("""
        {"id": "msg_c1", "type": "compaction", "status": "running", "reason": "auto",
         "summary": "partial", "time": {"created": 1}}
        """)))
        #expect(running.fact.kind == .compaction)
        #expect(running.fact.compaction == .running(summary: "partial"))

        let completed = try #require(OpenCodeV2Decoding.message(wireData("""
        {"id": "msg_c2", "type": "compaction", "status": "completed", "reason": "manual",
         "summary": "  final summary  ", "time": {"created": 2},
         "cost": 0.75, "tokens": {"input": 1, "output": 2, "reasoning": 3, "cache": {"read": 4, "write": 5}}}
        """)))
        #expect(completed.fact.compaction == .completed(summary: "  final summary  ", native: false))
        #expect(completed.cost == 0.75)
        #expect(completed.tokens?.total == 15)

        let failed = try #require(OpenCodeV2Decoding.message(wireData("""
        {"id": "msg_c3", "type": "compaction", "status": "failed", "reason": "auto",
         "error": {"type": "compaction", "message": "boom"}, "time": {"created": 3}}
        """)))
        #expect(failed.fact.compaction == .failed(error: "boom"))
    }

    @Test func shellToolSummaryUsesCommand() throws {
        let shellMessage = try #require(OpenCodeV2Decoding.message(wireData("""
        {"id": "msg_shell", "type": "shell", "shellID": "sh_1", "command": "npm test",
         "status": "exited", "exit": 0, "time": {"created": 10, "completed": 20}}
        """)))
        #expect(shellMessage.fact.kind == .shell)
        #expect(shellMessage.entries(ordinal: 0).map(\.kind) == [
            .tool(OpenCodeToolSummary(
                toolID: "sh_1", name: "shell", display: .shell,
                summary: "npm test", state: .completed
            ))
        ])

        let assistant = try #require(OpenCodeV2Decoding.message(wireData("""
        {
          "id": "msg_shell_tool", "type": "assistant", "time": {"created": 1},
          "agent": "build", "model": {"id": "model", "providerID": "provider"},
          "content": [{
            "type": "tool", "id": "tool_shell", "name": "shell",
            "time": {"created": 1},
            "state": {"status": "running", "input": {"command": "swift test"}, "metadata": {}}
          }]
        }
        """)))
        #expect(assistant.entries(ordinal: 0).map(\.kind) == [
            .tool(OpenCodeToolSummary(
                toolID: "tool_shell", name: "shell", display: .shell,
                summary: "swift test", state: .running
            ))
        ])
    }

    @Test func toolDetailUnwrapsMessageAndSelectsExactTool() throws {
        let response = wireData("""
        {
          "data": {
            "id": "msg_detail", "type": "assistant", "time": {"created": 1},
            "agent": "build", "model": {"id": "model", "providerID": "provider"},
            "content": [
              {
                "type": "tool", "id": "tool_first", "name": "read",
                "time": {"created": 1},
                "state": {"status": "completed", "input": {"path": "first"},
                          "content": [{"type": "text", "text": "one"}]}
              },
              {
                "type": "tool", "id": "tool_second", "name": "shell",
                "time": {"created": 2},
                "state": {"status": "completed", "input": {"command": "ls"},
                          "content": [{"type": "text", "text": "two"}]}
              }
            ]
          }
        }
        """)
        let detail = try OpenCodeV2Decoding.toolDetail(response, toolID: "tool_second")
        #expect(detail.input == #"{"command":"ls"}"#)
        #expect(detail.content == [.text("two")])
        #expect(detail.error == nil)
        #expect(detail.files == nil)
        #expect(detail.locallyLimited == false)
        #expect(detail.providerCompleteness == .unknown)

        #expect(throws: (any Error).self) {
            try OpenCodeV2Decoding.toolDetail(response, toolID: "tool_absent")
        }

        let streaming = try OpenCodeV2Decoding.toolDetail(wireData("""
        {
          "data": {
            "id": "msg_streaming", "type": "assistant", "time": {"created": 1},
            "agent": "build", "model": {"id": "model", "providerID": "provider"},
            "content": [{
              "type": "tool", "id": "tool_stream", "name": "write",
              "time": {"created": 1},
              "state": {"status": "streaming", "input": "{\\"path\\":\\"draft"}
            }]
          }
        }
        """), toolID: "tool_stream")
        #expect(streaming.input == #"{"path":"draft"#)
    }

    @Test func toolDetailPreservesFileReferencesAndUnknownCompleteness() throws {
        let detail = try OpenCodeV2Decoding.toolDetail(wireData("""
        {
          "data": {
            "id": "msg_files", "type": "assistant", "time": {"created": 1},
            "agent": "build", "model": {"id": "model", "providerID": "provider"},
            "content": [{
              "type": "tool", "id": "tool_files", "name": "read",
              "time": {"created": 1},
              "state": {
                "status": "completed", "input": {"path": "image.bin"},
                "content": [
                  {"type": "text", "text": "loaded"},
                  {"type": "file", "uri": "data:image/png;base64,AAAA", "mime": "image/png", "name": "image.png"}
                ]
              }
            }]
          }
        }
        """), toolID: "tool_files")
        #expect(detail.input == #"{"path":"image.bin"}"#)
        #expect(detail.content == [
            .text("loaded"),
            .file(uri: "data:image/png;base64,AAAA", mime: "image/png", name: "image.png")
        ])
        #expect(detail.error == nil)
        #expect(detail.files == nil)
        #expect(detail.locallyLimited == false)
        #expect(detail.providerCompleteness == .unknown)
        #expect(!detail.content.contains(.text("provider truncated")))
    }

    @Test func detailLocalLimitIsExplicit() throws {
        let oversized = String(repeating: "a", count: OpenCodeV2Decoding.detailDisplayBudget + 1024)
        let detail = try OpenCodeV2Decoding.toolDetail(wireData("""
        {
          "data": {
            "id": "msg_large", "type": "assistant", "time": {"created": 1},
            "agent": "build", "model": {"id": "model", "providerID": "provider"},
            "content": [{
              "type": "tool", "id": "tool_large", "name": "write",
              "time": {"created": 1},
              "state": {"status": "streaming", "input": "\(oversized)"}
            }]
          }
        }
        """), toolID: "tool_large")
        #expect(detail.locallyLimited)
        #expect(detail.input.utf8.count <= OpenCodeV2Decoding.detailDisplayBudget)
        #expect(detail.providerCompleteness == .unknown)
    }

    @Test func detailBudgetIncludesErrorWithoutSplittingUnicode() throws {
        let budget = OpenCodeV2Decoding.detailDisplayBudget
        let oversizedError = String(repeating: "é", count: budget / 2 + 1024)
        let detail = try OpenCodeV2Decoding.toolDetail(wireData("""
        {
          "data": {
            "id": "msg_error_budget", "type": "assistant", "time": {"created": 1},
            "agent": "build", "model": {"id": "m", "providerID": "p"},
            "content": [{
              "type": "tool", "id": "tool_error_budget", "name": "read", "time": {"created": 1},
              "state": {
                "status": "error", "input": {},
                "error": {"type": "tool", "message": "\(oversizedError)"},
                "content": [{"type": "text", "text": "partial"}]
              }
            }]
          }
        }
        """), toolID: "tool_error_budget")
        let input = detail.input
        let content = detail.content
        let limited = detail.locallyLimited
        let errorBytes = detail.error?.utf8.count ?? 0
        let completeness = detail.providerCompleteness
        #expect(input == "{}")
        #expect(content == [.text("partial")])
        #expect(limited)
        #expect(errorBytes > 0)
        #expect(errorBytes <= budget)
        #expect(completeness == .unknown)

        let short = try OpenCodeV2Decoding.toolDetail(wireData("""
        {
          "data": {
            "id": "msg_short_error", "type": "assistant", "time": {"created": 1},
            "agent": "build", "model": {"id": "m", "providerID": "p"},
            "content": [{
              "type": "tool", "id": "tool_short_error", "name": "read", "time": {"created": 1},
              "state": {
                "status": "error", "input": {},
                "error": {"type": "tool", "message": "short failure"}
              }
            }]
          }
        }
        """), toolID: "tool_short_error")
        #expect(short.error == "short failure")
        #expect(!short.locallyLimited)
    }

    @Test func projectedFilesAndPromptFilesAreDistinct() throws {
        let projected = try #require(OpenCodeV2Decoding.message(wireData("""
        {
          "id": "msg_user_files", "type": "user", "text": "See attached", "time": {"created": 1},
          "files": [{
            "data": "YWJj", "mime": "text/plain", "source": {"type": "inline"},
            "name": "note.txt", "description": "A note"
          }]
        }
        """)))
        #expect(projected.files == [
            OpenCodeV2UserFile(
                dataBytes: 3, mime: "text/plain", source: .inline,
                name: "note.txt", description: "A note"
            )
        ])
        #expect(projected.entries(ordinal: 0).map(\.kind) == [.user(text: "See attached", canRevert: true)])

        let prompt = try #require(OpenCodeV2Decoding.message(wireData("""
        {
          "id": "msg_prompt_file", "type": "user", "text": "Send this", "time": {"created": 2},
          "files": [{"uri": "file:///tmp/note.txt", "name": "note.txt"}]
        }
        """)))
        #expect(prompt.files.isEmpty)
        #expect(prompt.entries(ordinal: 0).map(\.kind) == [.user(text: "Send this", canRevert: true)])

        let uriSource = try #require(OpenCodeV2Decoding.message(wireData("""
        {
          "id": "msg_uri_source", "type": "user", "text": "Remote", "time": {"created": 3},
          "files": [{
            "data": "YWJj", "mime": "text/plain",
            "source": {"type": "uri", "uri": "https://example.com/note.txt"}
          }]
        }
        """)))
        #expect(uriSource.files.first?.source == .uri("https://example.com/note.txt"))
    }

    @Test func permissionAndAgentColourMapAtBoundary() throws {
        let permission = try OpenCodeV2Decoding.permission(wireData("""
        {
          "id": "per_1", "sessionID": "ses_a", "action": "bash",
          "resources": ["npm test", "ls"], "save": ["npm test"], "message": "Review first"
        }
        """))
        #expect(permission == OpenCodePendingPermission(
            id: "per_1", sessionID: HarnessSessionID("ses_a"), title: "bash",
            body: "npm test\nls\nReview first", allowAlways: true
        ))

        let withoutSave = try OpenCodeV2Decoding.permission(wireData("""
        {"id": "per_2", "sessionID": "ses_a", "action": "read", "resources": ["file.txt"]}
        """))
        #expect(withoutSave.allowAlways == false)
        #expect(withoutSave.body == "file.txt")

        let agents = try OpenCodeV2Decoding.agents(wireData("""
        {"data": [
          {"id": "build", "name": "Build", "color": "#4EC9B0"},
          {"id": "plan", "name": "Plan", "color": "abc"},
          {"id": "named", "name": "Named", "color": "warning"},
          {"id": "none", "name": "None"}
        ]}
        """))
        #expect(agents == [
            OpenCodeAgentOption(name: "build", colour: 0x4EC9B0),
            OpenCodeAgentOption(name: "plan", colour: 0xAABBCC),
            OpenCodeAgentOption(name: "named", colour: nil),
            OpenCodeAgentOption(name: "none", colour: nil)
        ])
    }

    @Test func toolEventsPreserveChildSessionMetadata() throws {
        let progress = try #require(wireEvent("""
        {
          "id": "evt_progress", "created": 1000, "type": "session.tool.progress",
          "data": {
            "sessionID": "ses_root", "assistantMessageID": "msg_a", "id": "tool_sub",
            "metadata": {"sessionID": "ses_child"}
          }
        }
        """))
        guard case .tool(let progressTool) = progress.data else {
            Issue.record("expected tool progress data")
            return
        }
        #expect(progressTool.kind == .progress)
        #expect(progressTool.childSessionID == "ses_child")

        let success = try #require(wireEvent("""
        {
          "id": "evt_success_child", "created": 2000, "type": "session.tool.success",
          "data": {
            "sessionID": "ses_root", "assistantMessageID": "msg_a", "id": "tool_sub",
            "executed": true, "content": [{"type": "text", "text": "done"}],
            "metadata": {"sessionId": "ses_child"}
          }
        }
        """))
        guard case .tool(let successTool) = success.data else {
            Issue.record("expected tool success data")
            return
        }
        #expect(successTool.kind == .success)
        #expect(successTool.childSessionID == "ses_child")

        let failed = try #require(wireEvent("""
        {
          "id": "evt_failed_child", "created": 3000, "type": "session.tool.failed",
          "data": {
            "sessionID": "ses_root", "assistantMessageID": "msg_a", "id": "tool_sub",
            "executed": true, "content": [{"type": "text", "text": "failed detail"}],
            "error": {"type": "tool", "message": "boom"},
            "metadata": {"sessionID": "ses_child"}
          }
        }
        """))
        guard case .tool(let failedTool) = failed.data else {
            Issue.record("expected tool failed data")
            return
        }
        #expect(failedTool.kind == .failed)
        #expect(failedTool.content == [.text("failed detail")])
        #expect(failedTool.childSessionID == "ses_child")
    }

    @Test func requiredAssistantAndPermissionFieldsRejectMalformedAdditionsTolerate() throws {
        let missingAgent = #"{"id":"msg_1","type":"assistant","time":{"created":1},"model":{"id":"m","providerID":"p"},"content":[]}"#
        let retypedAgent = #"{"id":"msg_2","type":"assistant","time":{"created":1},"agent":{"name":"build"},"model":{"id":"m","providerID":"p"},"content":[]}"#
        let missingModel = #"{"id":"msg_3","type":"assistant","time":{"created":1},"agent":"build","content":[]}"#
        let retypedModel = #"{"id":"msg_4","type":"assistant","time":{"created":1},"agent":"build","model":"m","content":[]}"#
        for json in [missingAgent, retypedAgent, missingModel, retypedModel] {
            #expect(OpenCodeV2Decoding.message(wireData(json)) == nil)
        }

        let retryMissingAt = """
        {
          "id": "msg_retry_missing", "type": "assistant", "time": {"created": 1},
          "agent": "build", "model": {"id": "m", "providerID": "p"},
          "content": [{"type": "text", "text": "partial"}],
          "retry": {"attempt": 1, "error": {"type": "provider", "message": "retry"}}
        }
        """
        #expect(OpenCodeV2Decoding.message(wireData(retryMissingAt)) == nil)

        let retryWithAdditions = """
        {
          "id": "msg_retry", "type": "assistant", "time": {"created": 1, "extra": true},
          "agent": "build", "model": {"id": "m", "providerID": "p", "extra": "value"},
          "content": [{"type": "text", "text": "partial"}],
          "retry": {
            "attempt": 1, "at": 2000, "extra": "value",
            "error": {"type": "provider", "message": "retry", "extra": true}
          },
          "extra": "message"
        }
        """
        let retry = try #require(OpenCodeV2Decoding.message(wireData(retryWithAdditions)))
        #expect(retry.entries(ordinal: 0).map(\.kind) == [
            .text("partial"),
            .notice(OpenCodeConversationNotice(
                kind: .retry,
                text: "retry",
                retry: OpenCodeRetryNotice(attempt: 1, at: wireDate(2000))
            ))
        ])

        let askedWithoutID = """
        {
          "id": "evt_permission_missing", "created": 1, "type": "permission.asked",
          "data": {"sessionID": "ses_a", "action": "bash", "resources": ["ls"]}
        }
        """
        #expect(wireEvent(askedWithoutID) == nil)

        let askedWithRetypedID = """
        {
          "id": "evt_permission_retyped", "created": 1, "type": "permission.asked",
          "data": {"id": 1, "sessionID": "ses_a", "action": "bash", "resources": ["ls"]}
        }
        """
        #expect(wireEvent(askedWithRetypedID) == nil)

        let askedWithAdditions = """
        {
          "id": "evt_permission", "created": 1, "type": "permission.asked",
          "extra": "event",
          "data": {"id": "per_1", "sessionID": "ses_a", "action": "bash",
                   "resources": ["ls"], "save": [], "extra": true}
        }
        """
        let asked = try #require(wireEvent(askedWithAdditions))
        guard case .permissionAsked(let request) = asked.data else {
            Issue.record("expected permission.asked data")
            return
        }
        #expect(request.id == "per_1")
        #expect(request.pendingPermission.id == "per_1")
    }

    @Test func malformedRecognizedToolContentUnknownsTimelineAndThrowsDetail() throws {
        let response = """
        {
          "data": {
            "id": "msg_bad_tools", "type": "assistant", "time": {"created": 1},
            "agent": "build", "model": {"id": "m", "providerID": "p"},
            "content": [
              {"type": "text", "text": "before"},
              {
                "type": "tool", "id": "tool_bad", "name": "read", "time": {"created": 1},
                "state": {
                  "status": "completed", "input": {"path": "x"},
                  "content": [
                    {"type": "text", "text": "valid"},
                    {"type": "file", "uri": "file:///x", "name": "missing-mime"}
                  ]
                }
              },
              {
                "type": "tool", "id": "tool_error_bad", "name": "read", "time": {"created": 2},
                "state": {
                  "status": "error", "input": {},
                  "error": {"type": "tool", "message": "boom"},
                  "content": [{"type": "text"}]
                }
              },
              {"type": "text", "text": "after"}
            ]
          }
        }
        """
        let message = try #require(OpenCodeV2Decoding.message(responseMessageData(wireData(response))))
        #expect(message.entries(ordinal: 0).map(\.kind) == [
            .text("before"),
            .unknown,
            .unknown,
            .text("after")
        ])
        #expect(throws: OpenCodeV2DecodingError.toolMalformed("tool_bad")) {
            _ = try OpenCodeV2Decoding.toolDetail(wireData(response), toolID: "tool_bad")
        }
        #expect(throws: OpenCodeV2DecodingError.toolMalformed("tool_error_bad")) {
            _ = try OpenCodeV2Decoding.toolDetail(wireData(response), toolID: "tool_error_bad")
        }

        let unknownVariant = """
        {
          "data": {
            "id": "msg_future_content", "type": "assistant", "time": {"created": 1},
            "agent": "build", "model": {"id": "m", "providerID": "p"},
            "content": [{
              "type": "tool", "id": "tool_future", "name": "read", "time": {"created": 1},
              "state": {
                "status": "completed", "input": {"path": "x"},
                "content": [{"type": "future", "text": "ignored"}, {"type": "text", "text": "ok"}]
              }
            }]
          }
        }
        """
        let futureMessage = try #require(OpenCodeV2Decoding.message(responseMessageData(wireData(unknownVariant))))
        #expect(futureMessage.entries(ordinal: 0).map(\.kind) == [
            .tool(OpenCodeToolSummary(
                toolID: "tool_future", name: "read", display: .read,
                summary: "x", state: .completed
            ))
        ])
        let futureDetail = try OpenCodeV2Decoding.toolDetail(wireData(unknownVariant), toolID: "tool_future")
        #expect(futureDetail.content == [.text("ok")])
    }

    @Test func eventFamiliesDecodeTypedData() throws {
        let started = try #require(wireEvent("""
        {"id": "evt_start", "created": 1000, "type": "session.execution.started",
         "data": {"sessionID": "ses_a"}}
        """))
        #expect(started.data == .execution(OpenCodeV2ExecutionEvent(
            sessionID: "ses_a", outcome: .started, error: nil, reason: nil
        )))

        let interrupted = try #require(wireEvent("""
        {"id": "evt_stop", "created": 2000, "type": "session.execution.interrupted",
         "data": {"sessionID": "ses_a", "reason": "user"}}
        """))
        #expect(interrupted.data == .execution(OpenCodeV2ExecutionEvent(
            sessionID: "ses_a", outcome: .interrupted, error: nil, reason: .user
        )))

        let tool = try #require(wireEvent("""
        {"id": "evt_tool", "created": 3000, "type": "session.tool.called",
         "data": {"sessionID": "ses_a", "assistantMessageID": "msg_a", "id": "tool_1",
                  "input": {"command": "ls"}, "executed": true}}
        """))
        #expect(tool.data == .tool(OpenCodeV2ToolEvent(
            kind: .called, sessionID: "ses_a", assistantMessageID: "msg_a", toolID: "tool_1",
            name: nil, delta: nil, text: nil, input: #"{"command":"ls"}"#,
            content: [], error: nil, executed: true, childSessionID: nil
        )))

        let asked = try #require(wireEvent("""
        {"id": "evt_permission", "created": 4000, "type": "permission.asked",
         "data": {"sessionID": "ses_a", "id": "per_1", "action": "bash",
                  "resources": ["ls"], "save": ["ls"]}}
        """))
        guard case .permissionAsked(let request) = asked.data else {
            Issue.record("expected permission.asked data")
            return
        }
        #expect(request.id == "per_1")
        #expect(request.sessionID == "ses_a")
        #expect(request.action == "bash")
        #expect(request.pendingPermission == OpenCodePendingPermission(
            id: "per_1", sessionID: HarnessSessionID("ses_a"), title: "bash",
            body: "ls", allowAlways: true
        ))

        let retry = try #require(wireEvent("""
        {"id": "evt_retry", "created": 5000, "type": "session.retry.scheduled",
         "data": {"sessionID": "ses_a", "assistantMessageID": "msg_a", "attempt": 2, "at": 6000,
                  "error": {"type": "provider", "message": "try again"}}}
        """))
        #expect(retry.data == .retry(OpenCodeV2RetryEvent(
            sessionID: "ses_a", assistantMessageID: "msg_a", attempt: 2, error: "try again"
        )))
    }

    @Test func executionFailuresDecodeTypedData() throws {
        let succeeded = try #require(wireEvent("""
        {"id": "evt_ok", "created": 1000, "type": "session.execution.succeeded",
         "data": {"sessionID": "ses_a"},
         "durable": {"aggregateID": "ses_a", "seq": 1, "version": 1}}
        """))
        #expect(succeeded.data == .execution(OpenCodeV2ExecutionEvent(
            sessionID: "ses_a", outcome: .succeeded, error: nil, reason: nil
        )))
        #expect(succeeded.durable == OpenCodeV2EventDurable(aggregateID: "ses_a", seq: 1, version: 1))

        let failed = try #require(wireEvent("""
        {"id": "evt_failed", "created": 2000, "type": "session.execution.failed",
         "data": {"sessionID": "ses_a", "error": {"type": "provider", "message": "provider failed"}},
         "durable": {"aggregateID": "ses_a", "seq": 2, "version": 1}}
        """))
        #expect(failed.data == .execution(OpenCodeV2ExecutionEvent(
            sessionID: "ses_a", outcome: .failed, error: "provider failed", reason: nil
        )))

        let interrupted = try #require(wireEvent("""
        {"id": "evt_interrupted", "created": 3000, "type": "session.execution.interrupted",
         "data": {"sessionID": "ses_a", "reason": "shutdown"},
         "durable": {"aggregateID": "ses_a", "seq": 3, "version": 1}}
        """))
        #expect(interrupted.data == .execution(OpenCodeV2ExecutionEvent(
            sessionID: "ses_a", outcome: .interrupted, error: nil, reason: .shutdown
        )))
    }

    @Test func remainingEventFamiliesDecodeAtBoundary() throws {
        let cancelled = try #require(wireEvent("""
        {"id": "evt_form_cancel", "created": 1000, "type": "form.cancelled",
         "data": {"id": "frm_1", "sessionID": "ses_a"}}
        """))
        #expect(cancelled.data == .formCancelled(OpenCodeV2FormCancelled(
            owner: .session(.init("ses_a")), formID: "frm_1"
        )))

        let archived = try #require(wireEvent("""
        {"id": "evt_archived", "created": 1000, "type": "session.archived",
         "data": {"sessionID": "ses_a"}}
        """))
        #expect(archived.data == .session(.archived(sessionID: "ses_a")))

        let compactionDelta = try #require(wireEvent("""
        {"id": "evt_compaction_delta", "created": 1000, "type": "session.compaction.delta",
         "data": {"sessionID": "ses_a", "text": "chunk"}}
        """))
        #expect(compactionDelta.sessionID == "ses_a")

        let compactionFailed = try #require(wireEvent("""
        {"id": "evt_compaction_failed", "created": 1000, "type": "session.compaction.failed",
         "data": {"sessionID": "ses_a", "reason": "manual", "inputID": "msg_prev",
                  "error": {"type": "provider", "message": "no"},
                  "cost": 0.25,
                  "tokens": {"input": 2, "output": 3, "reasoning": 4, "cache": {"read": 5, "write": 6}}}}
        """))
        guard case .compaction(let compaction) = compactionFailed.data else {
            Issue.record("expected compaction failure")
            return
        }
        #expect(compaction.kind == .failed && compaction.error == "no")
        #expect(compaction.inputID == "msg_prev")
        #expect(compaction.cost == 0.25)
        #expect(compaction.tokens == OpenCodeV2TokenUsage(input: 2, output: 3, reasoning: 4, cacheRead: 5, cacheWrite: 6))

        let deleted = try #require(wireEvent("""
        {"id": "evt_deleted", "created": 1000, "type": "session.deleted",
         "data": {"sessionID": "ses_a"}}
        """))
        #expect(deleted.data == .session(.deleted(sessionID: "ses_a")))

        let inboxCancelled = try #require(wireEvent("""
        {"id": "evt_inbox_cancel", "created": 1000, "type": "session.inbox.cancelled",
         "data": {"sessionID": "ses_a", "inboxID": "msg_1"}}
        """))
        #expect(inboxCancelled.data == .inbox(.cancelled(sessionID: "ses_a", inboxID: "msg_1")))
        let inboxDelivered = try #require(wireEvent("""
        {"id": "evt_inbox_deliver", "created": 1000, "type": "session.inbox.delivered",
         "data": {"sessionID": "ses_a", "inboxID": "msg_1"}}
        """))
        #expect(inboxDelivered.data == .inbox(.delivered(sessionID: "ses_a", inboxID: "msg_1")))

        let instructions = try #require(wireEvent("""
        {"id": "evt_instructions", "created": 1000, "type": "session.instructions.updated",
         "data": {"sessionID": "ses_a", "delta": {"op": "add"}}}
        """))
        guard case .session(.instructions(let instructionsID, let text)) = instructions.data else {
            Issue.record("expected instructions update")
            return
        }
        #expect(instructionsID == "ses_a" && text == nil)

        let renamed = try #require(wireEvent("""
        {"id": "evt_renamed", "created": 1000, "type": "session.renamed",
         "data": {"sessionID": "ses_a", "title": "Renamed"}}
        """))
        #expect(renamed.data == .session(.renamed(sessionID: "ses_a", title: "Renamed")))

        let cleared = try #require(wireEvent("""
        {"id": "evt_revert_clear", "created": 1000, "type": "session.revert.cleared",
         "data": {"sessionID": "ses_a"}}
        """))
        #expect(cleared.data == .revert(.cleared(sessionID: "ses_a")))
        let committed = try #require(wireEvent("""
        {"id": "evt_revert_commit", "created": 1000, "type": "session.revert.committed",
         "data": {"sessionID": "ses_a", "to": "msg_1"}}
        """))
        #expect(committed.data == .revert(.committed(sessionID: "ses_a", to: "msg_1")))

        let skill = try #require(wireEvent("""
        {"id": "evt_skill", "created": 1000, "type": "session.skill.activated",
         "data": {"sessionID": "ses_a", "id": "skill_1", "name": "Skill", "text": "body"}}
        """))
        #expect(skill.data == .session(.skill(sessionID: "ses_a", name: "Skill", text: "body")))

        let stepStarted = try #require(wireEvent("""
        {"id": "evt_step_started", "created": 1000, "type": "session.step.started",
         "data": {"sessionID": "ses_a", "assistantMessageID": "msg_1", "agent": "build",
                  "model": {"providerID": "provider", "id": "model"}, "started": 1000},
         "durable": {"aggregateID": "ses_a", "seq": 1, "version": 1}}
        """))
        guard case .step(let started) = stepStarted.data else {
            Issue.record("expected started step")
            return
        }
        #expect(started.kind == .started && started.assistantMessageID == "msg_1")

        let stepFailed = try #require(wireEvent("""
        {"id": "evt_step_failed", "created": 1000, "type": "session.step.failed",
         "data": {"sessionID": "ses_a", "assistantMessageID": "msg_1",
                  "error": {"type": "provider", "message": "failed"}}}
        """))
        guard case .step(let step) = stepFailed.data else {
            Issue.record("expected failed step")
            return
        }
        #expect(step.kind == .failed && step.error == "failed")
        let stepStreamed = try #require(wireEvent("""
        {"id": "evt_step_streamed", "created": 1000, "type": "session.step.streamed",
         "data": {"sessionID": "ses_a", "assistantMessageID": "msg_1"}}
        """))
        guard case .step(let streamed) = stepStreamed.data else {
            Issue.record("expected streamed step")
            return
        }
        #expect(streamed.kind == .streamed)

        let synthetic = try #require(wireEvent("""
        {"id": "evt_synthetic", "created": 1000, "type": "session.synthetic",
         "data": {"sessionID": "ses_a", "text": "synthetic"}}
        """))
        #expect(synthetic.data == .session(.synthetic(sessionID: "ses_a", text: "synthetic", description: nil)))

        let inputDelta = try #require(wireEvent("""
        {"id": "evt_input_delta", "created": 1000, "type": "session.tool.input.delta",
         "data": {"sessionID": "ses_a", "assistantMessageID": "msg_1", "id": "tool_1", "delta": "x"}}
        """))
        #expect(inputDelta.sessionID == "ses_a")
        let inputEnded = try #require(wireEvent("""
        {"id": "evt_input_ended", "created": 1000, "type": "session.tool.input.ended",
         "data": {"sessionID": "ses_a", "assistantMessageID": "msg_1", "id": "tool_1", "text": "{}"}}
        """))
        guard case .tool(let input) = inputEnded.data else {
            Issue.record("expected tool input end")
            return
        }
        #expect(input.kind == .inputEnded && input.text == "{}")

        let unarchived = try #require(wireEvent("""
        {"id": "evt_unarchived", "created": 1000, "type": "session.unarchived",
         "data": {"sessionID": "ses_a"}}
        """))
        #expect(unarchived.data == .session(.unarchived(sessionID: "ses_a")))
    }

    @Test func additionalEventFamiliesDecodeAtBoundary() throws {
        let shellStarted = try #require(wireEvent("""
        {
          "id": "evt_shell", "created": 1000, "type": "session.shell.started",
          "data": {
            "sessionID": "ses_a",
            "shell": {
              "id": "sh_1", "status": "running", "command": "npm test",
              "cwd": "/work", "shell": "/bin/zsh", "file": "sh_1",
              "metadata": {}, "time": {"started": 1000}
            }
          }
        }
        """))
        #expect(shellStarted.sessionID == "ses_a")
        guard case .shell(let shell) = shellStarted.data else {
            Issue.record("expected shell data")
            return
        }
        #expect(shell.kind == .started)
        #expect(shell.shell == OpenCodeV2ShellInfo(
            id: "sh_1", command: "npm test", status: .running, exit: nil
        ))

        let shellEnded = try #require(wireEvent("""
        {
          "id": "evt_shell_end", "created": 2000, "type": "session.shell.ended",
          "data": {
            "sessionID": "ses_a",
            "shell": {
              "id": "sh_1", "status": "exited", "command": "npm test", "exit": 1,
              "cwd": "/work", "shell": "/bin/zsh", "file": "sh_1",
              "metadata": {}, "time": {"started": 1000}
            },
            "output": {"output": "failed", "cursor": 6, "size": 6, "truncated": false}
          }
        }
        """))
        guard case .shell(let ended) = shellEnded.data else {
            Issue.record("expected shell ended data")
            return
        }
        #expect(ended.kind == .ended)
        #expect(ended.output == OpenCodeV2ShellOutput(text: "failed", truncated: false))

        let created = try #require(wireEvent("""
        {
          "id": "evt_created", "created": 3000, "type": "session.created",
          "data": {
            "sessionID": "ses_new", "projectID": "prj_1", "location": {"directory": "/work"},
            "slug": "new-session", "version": "2.2.0", "parentID": "ses_parent", "title": "New"
          }
        }
        """))
        #expect(created.data == .session(.created(sessionID: "ses_new", parentID: "ses_parent", title: "New")))

        let delivery = try #require(wireEvent("""
        {
          "id": "evt_delivery", "created": 4000, "type": "session.inbox.delivery.changed",
          "data": {"sessionID": "ses_a", "inboxID": "msg_q", "delivery": "steer"}
        }
        """))
        #expect(delivery.data == .inbox(.deliveryChanged(sessionID: "ses_a", inboxID: "msg_q")))

        let step = try #require(wireEvent("""
        {
          "id": "evt_step", "created": 5000, "type": "session.step.ended",
          "data": {
            "sessionID": "ses_a", "assistantMessageID": "msg_a", "finish": "stop",
            "cost": 0.25, "tokens": {"input": 1, "output": 2, "reasoning": 3, "cache": {"read": 4, "write": 5}}
          }
        }
        """))
        guard case .step(let stepEvent) = step.data else {
            Issue.record("expected step data")
            return
        }
        #expect(stepEvent.kind == .ended)
        #expect(stepEvent.cost == 0.25)
        #expect(stepEvent.tokens?.total == 15)

        let toolSuccess = try #require(wireEvent("""
        {
          "id": "evt_success", "created": 6000, "type": "session.tool.success",
          "data": {
            "sessionID": "ses_a", "assistantMessageID": "msg_a", "id": "tool_1",
            "executed": true, "content": [{"type": "text", "text": "ok"}]
          }
        }
        """))
        guard case .tool(let success) = toolSuccess.data else {
            Issue.record("expected tool success data")
            return
        }
        #expect(success.kind == .success)
        #expect(success.content == [.text("ok")])
        #expect(success.executed == true)

        let permissionReply = try #require(wireEvent("""
        {
          "id": "evt_reply", "created": 7000, "type": "permission.replied",
          "data": {"sessionID": "ses_a", "requestID": "per_1", "reply": "always"}
        }
        """))
        #expect(permissionReply.data == .permissionReplied(OpenCodeV2PermissionReply(
            sessionID: "ses_a", requestID: "per_1", decision: .always
        )))

        let formReply = try #require(wireEvent("""
        {
          "id": "evt_form_reply", "created": 8000, "type": "form.replied",
          "data": {"sessionID": "ses_a", "id": "frm_1", "answer": {"name": "Ada"}}
        }
        """))
        #expect(formReply.data == .formReplied(OpenCodeV2FormReply(
            owner: .session(HarnessSessionID("ses_a")), formID: "frm_1"
        )))

        let model = try #require(wireEvent("""
        {
          "id": "evt_model", "created": 9000, "type": "session.model.selected",
          "data": {
            "sessionID": "ses_a",
            "model": {"id": "model", "providerID": "provider", "variant": "high"}
          }
        }
        """))
        #expect(model.data == .selection(.model(
            sessionID: "ses_a", providerID: "provider", modelID: "model",
            variant: "high", previous: nil
        )))

        let moved = try #require(wireEvent("""
        {
          "id": "evt_moved", "created": 9500, "type": "session.moved",
          "data": {
            "sessionID": "ses_a", "projectID": "prj_1",
            "location": {"directory": "/new-work"}
          }
        }
        """))
        #expect(moved.data == .selection(.location(sessionID: "ses_a", directory: "/new-work")))

        let usage = try #require(wireEvent("""
        {
          "id": "evt_usage", "created": 10000, "type": "session.usage.updated",
          "data": {
            "sessionID": "ses_a", "cost": 0.5,
            "tokens": {"input": 1, "output": 2, "reasoning": 3, "cache": {"read": 4, "write": 5}}
          }
        }
        """))
        #expect(usage.data == .session(.usage(
            sessionID: "ses_a", cost: 0.5,
            tokens: OpenCodeV2TokenUsage(input: 1, output: 2, reasoning: 3, cacheRead: 4, cacheWrite: 5)
        )))

        let revert = try #require(wireEvent("""
        {
          "id": "evt_revert", "created": 11000, "type": "session.revert.staged",
          "data": {"sessionID": "ses_a", "revert": {"messageID": "msg_user"}}
        }
        """))
        #expect(revert.data == .revert(.staged(sessionID: "ses_a", messageID: "msg_user")))
    }

    // MARK: - TUI display facts (Task 4A)

    @Test func toolNamesMapToDisplayAndUnknownIsGeneric() throws {
        let tools = [
            completedToolJSON(id: "tool_bash", name: "bash", input: #"{"command":"swift test"}"#),
            completedToolJSON(id: "tool_shell", name: "shell", input: #"{"command":"ls"}"#),
            completedToolJSON(
                id: "tool_apply_patch", name: "apply_patch",
                input: #"{"patchText":"*** Begin Patch"}"#
            ),
            completedToolJSON(id: "tool_read", name: "read", input: #"{"path":"Sources/App.swift"}"#),
            completedToolJSON(id: "tool_glob", name: "glob", input: #"{"pattern":"*.swift"}"#),
            completedToolJSON(id: "tool_grep", name: "grep", input: #"{"pattern":"needle"}"#),
            completedToolJSON(
                id: "tool_webfetch", name: "webfetch",
                input: #"{"url":"https://example.com"}"#
            ),
            completedToolJSON(id: "tool_websearch", name: "websearch", input: #"{"query":"swift"}"#),
            completedToolJSON(id: "tool_write", name: "write", input: #"{"path":"out.txt"}"#),
            completedToolJSON(id: "tool_edit", name: "edit", input: #"{"path":"App.swift"}"#),
            completedToolJSON(id: "tool_execute", name: "execute", input: #"{"tool":"shell"}"#),
            completedToolJSON(
                id: "tool_patch", name: "patch", input: #"{"patchText":"*** Begin Patch"}"#
            ),
            completedToolJSON(id: "tool_todowrite", name: "todowrite", input: #"{"todos":[]}"#),
            completedToolJSON(id: "tool_question", name: "question", input: #"{"questions":[]}"#),
            completedToolJSON(id: "tool_skill", name: "skill", input: #"{"name":"brainstorming"}"#),
            completedToolJSON(id: "tool_future", name: "x-new", input: #"{"pattern":"*.md"}"#),
            completedToolJSON(id: "tool_future_empty", name: "future-empty", input: "{}")
        ]
        let message = try #require(OpenCodeV2Decoding.message(wireData(
            assistantMessageJSON(id: "msg_display", content: tools)
        )))
        let summaries = toolSummaries(in: message)

        #expect(summaries.map(\.name) == [
            "bash", "shell", "apply_patch", "read", "glob", "grep", "webfetch",
            "websearch", "write", "edit", "execute", "patch", "todowrite",
            "question", "skill", "x-new", "future-empty"
        ])
        #expect(summaries.map(\.display) == [
            .shell, .shell, .patch, .read, .glob, .grep, .webfetch, .websearch,
            .write, .edit, .execute, .patch, .todowrite, .question, .skill,
            .generic, .generic
        ])
        // Canonical task -> subagent is covered by the subagent row test, which also
        // verifies an optional child session. Summary is input-derived, including the
        // empty input-derived value; the display name is never used as a fallback.
        #expect(toolSummary("tool_bash", in: summaries)?.summary == "swift test")
        #expect(toolSummary("tool_read", in: summaries)?.summary == "Sources/App.swift")
        #expect(toolSummary("tool_future", in: summaries)?.summary == "*.md")
        #expect(toolSummary("tool_future_empty", in: summaries)?.summary == "")
    }

    @Test func declinedToolIsDeniedNotFailed() throws {
        let deniedMessages = [
            "QuestionRejectedError: the user rejected the question",
            "The request was rejected permission by policy",
            "The tool specified a rule that forbids it",
            "The user dismissed the prompt"
        ]
        var tools = deniedMessages.enumerated().map { index, message in
            failedToolJSON(
                id: "tool_denied_\(index)", name: "read",
                input: #"{"path":"Sources/Denied.swift"}"#, message: message
            )
        }
        tools.append(failedToolJSON(
            id: "tool_failed", name: "read",
            input: #"{"path":"Sources/Denied.swift"}"#, message: "boom"
        ))

        let message = try #require(OpenCodeV2Decoding.message(wireData(
            assistantMessageJSON(id: "msg_denied", content: tools)
        )))
        let summaries = toolSummaries(in: message)

        #expect(summaries.map(\.state) == [.denied, .denied, .denied, .denied, .failed])
        #expect(summaries.map(\.display) == [.read, .read, .read, .read, .read])
        #expect(summaries.allSatisfy { $0.summary == "Sources/Denied.swift" })
        #expect(OpenCodeToolSummary.State.denied != .failed)

        // The provider error stays available to the expanding row through tool detail.
        let detail = try OpenCodeV2Decoding.toolDetail(
            toolDetailResponse(assistantMessageJSON(id: "msg_denied", content: tools)),
            toolID: "tool_denied_0"
        )
        #expect(detail.error == deniedMessages[0])
    }

    @Test func subagentRowCarriesAgentDescriptionModelContinuedAndBackground() throws {
        let background = completedToolJSON(
            id: "tool_sub_bg", name: "subagent",
            input: #"{"description":"Audit the parser","agent":"explore","model":"anthropic/claude#high","sessionID":"ses_continued"}"#,
            content: #"[{"type":"text","text":"SUBAGENT_BODY_CANARY_0421"}]"#,
            metadata: #"{"sessionID":"ses_child","status":"running"}"#
        )
        let finishedForeground = completedToolJSON(
            id: "tool_sub_fg", name: "subagent",
            input: #"{"description":"Review files","agent":"review"}"#,
            content: #"[{"type":"text","text":"SUBAGENT_BODY_CANARY_0421"}]"#,
            metadata: #"{"sessionID":"ses_child_two","status":"completed"}"#
        )
        let taskNamed = completedToolJSON(
            id: "tool_task_named", name: "task",
            input: #"{"description":"Plan work","agent":"plan"}"#,
            content: #"[{"type":"text","text":"SUBAGENT_BODY_CANARY_0421"}]"#
        )
        let message = try #require(OpenCodeV2Decoding.message(wireData(
            assistantMessageJSON(
                id: "msg_subagent_display",
                content: [background, finishedForeground, taskNamed]
            )
        )))
        let entries = message.entries(ordinal: 0)
        let rows = entries.compactMap { entry -> OpenCodeSubagentRow? in
            guard case .subagent(let row) = entry.kind else { return nil }
            return row
        }

        #expect(rows == [
            OpenCodeSubagentRow(
                toolID: "tool_sub_bg",
                sessionID: HarnessSessionID("ses_child"),
                agent: "explore",
                description: "Audit the parser",
                model: "anthropic/claude#high",
                continued: true,
                background: true,
                state: .completed
            ),
            OpenCodeSubagentRow(
                toolID: "tool_sub_fg",
                sessionID: HarnessSessionID("ses_child_two"),
                agent: "review",
                description: "Review files",
                model: nil,
                continued: false,
                background: false,
                state: .completed
            ),
            OpenCodeSubagentRow(
                toolID: "tool_task_named",
                sessionID: nil,
                agent: "plan",
                description: "Plan work",
                model: nil,
                continued: false,
                background: false,
                state: .completed
            )
        ])
        let encoded = String(decoding: try JSONEncoder().encode(entries), as: UTF8.self)
        #expect(!encoded.contains("SUBAGENT_BODY_CANARY_0421"))
    }

    @Test func editAndPatchFilesDecodeFromFixtures() throws {
        let editMetadata = #"""
        {"files":[{"file":"Sources/App.swift","patch":"@@ -1,2 +1,2 @@\n let title = App\n-let count = 1\n+let count = DIFF_CANARY_EDIT","additions":1,"deletions":1,"status":"modified"}]}
        """#
        let patchMetadata = #"""
        {"files":[{"file":"Sources/New.swift","patch":"@@ -0,0 +1,2 @@\n+import Foundation\n+let value = 1","additions":2,"deletions":0,"status":"added"},{"file":"Sources/Legacy.swift","patch":"@@ -1 +0,0 @@\n-let legacy = true","additions":0,"deletions":1,"status":"deleted"}]}
        """#
        let editTool = completedToolJSON(
            id: "tool_edit_diff", name: "edit",
            input: #"{"path":"Sources/App.swift","oldString":"old","newString":"new"}"#,
            content: #"[{"type":"text","text":"Edited Sources/App.swift"}]"#,
            metadata: editMetadata
        )
        let patchTool = completedToolJSON(
            id: "tool_patch_diff", name: "patch",
            input: #"{"patchText":"*** Begin Patch"}"#,
            content: #"[{"type":"text","text":"Patched two files"}]"#,
            metadata: patchMetadata
        )
        let message = assistantMessageJSON(id: "msg_edit_patch", content: [editTool, patchTool])

        let editDetail = try OpenCodeV2Decoding.toolDetail(
            toolDetailResponse(message), toolID: "tool_edit_diff"
        )
        let editFiles = try #require(editDetail.files)
        #expect(editFiles == [
            OpenCodeToolFileDiff(
                path: "Sources/App.swift",
                additions: 1,
                deletions: 1,
                lines: [
                    DiffLine(kind: .header, text: "@@ -1,2 +1,2 @@"),
                    DiffLine(kind: .context, text: "let title = App"),
                    DiffLine(kind: .removed, text: "let count = 1"),
                    DiffLine(kind: .added, text: "let count = DIFF_CANARY_EDIT")
                ]
            )
        ])
        #expect(editDetail.input.contains("Sources/App.swift"))

        let patchDetail = try OpenCodeV2Decoding.toolDetail(
            toolDetailResponse(message), toolID: "tool_patch_diff"
        )
        let patchFiles = try #require(patchDetail.files)
        #expect(patchFiles == [
            OpenCodeToolFileDiff(
                path: "Sources/New.swift",
                additions: 2,
                deletions: 0,
                lines: [
                    DiffLine(kind: .header, text: "@@ -0,0 +1,2 @@"),
                    DiffLine(kind: .added, text: "import Foundation"),
                    DiffLine(kind: .added, text: "let value = 1")
                ]
            ),
            OpenCodeToolFileDiff(
                path: "Sources/Legacy.swift",
                additions: 0,
                deletions: 1,
                lines: [
                    DiffLine(kind: .header, text: "@@ -1 +0,0 @@"),
                    DiffLine(kind: .removed, text: "let legacy = true")
                ]
            )
        ])

        // Diffs are detail-read on demand; their lines are never retained in projection state.
        var projection = try OpenCodeConversationProjection.create(
            session: HarnessSessionID("ses_root"), family: ["ses_root"]
        )
        _ = projection.applyPage(
            try OpenCodeV2Decoding.messagePage(messagePageData([message])), older: false
        )
        #expect(projection.state.entries.count == 2)
        let encodedState = String(
            decoding: try JSONEncoder().encode(projection.state), as: UTF8.self
        )
        #expect(!encodedState.contains("DIFF_CANARY_EDIT"))
    }

    @Test func malformedFilesLeaveDiffNil() throws {
        let tools = [
            completedToolJSON(
                id: "tool_files_object", name: "edit",
                input: #"{"path":"Sources/Bad.swift"}"#,
                metadata: #"{"files":{"file":"Sources/Bad.swift"}}"#
            ),
            completedToolJSON(
                id: "tool_files_retyped", name: "edit",
                input: #"{"path":"Sources/Bad.swift"}"#,
                metadata: #"{"files":[{"file":"Sources/Bad.swift","patch":"@@","additions":"two","deletions":1,"status":"modified"}]}"#
            ),
            completedToolJSON(
                id: "tool_files_missing", name: "patch",
                input: #"{"patchText":"*** Begin Patch"}"#
            )
        ]
        let message = assistantMessageJSON(id: "msg_bad_files", content: tools)

        for toolID in ["tool_files_object", "tool_files_retyped", "tool_files_missing"] {
            let detail = try OpenCodeV2Decoding.toolDetail(
                toolDetailResponse(message), toolID: toolID
            )
            #expect(detail.files == nil)
            #expect(detail.content == [.text("ok")])
            #expect(!detail.input.isEmpty)
        }
    }

    @Test func otherToolMetadataFilesAreIgnored() throws {
        let validMetadata = #"""
        {"files":[{"file":"Other.swift","patch":"@@ -1 +1 @@\n-a\n+b","additions":1,"deletions":1,"status":"modified"}]}
        """#
        let tools = [
            completedToolJSON(
                id: "tool_read_metadata", name: "read",
                input: #"{"path":"Other.swift"}"#, metadata: validMetadata
            ),
            completedToolJSON(
                id: "tool_write_metadata", name: "write",
                input: #"{"path":"Other.swift"}"#, metadata: validMetadata
            ),
            completedToolJSON(
                id: "tool_shell_metadata", name: "shell",
                input: #"{"command":"echo hi"}"#, metadata: validMetadata
            )
        ]
        let message = assistantMessageJSON(id: "msg_other_metadata", content: tools)

        for toolID in ["tool_read_metadata", "tool_write_metadata", "tool_shell_metadata"] {
            let detail = try OpenCodeV2Decoding.toolDetail(
                toolDetailResponse(message), toolID: toolID
            )
            #expect(detail.files == nil)
            #expect(detail.content == [.text("ok")])
        }
    }

    @Test func retryReplacesErrorNoticeAndCarriesAttemptAndTime() throws {
        let message = try #require(OpenCodeV2Decoding.message(wireData(
            assistantMessageJSON(
                id: "msg_retry_display",
                content: [#"{"type":"text","text":"partial"}"#],
                error: #"{"type":"provider","message":"Provider unavailable"}"#,
                retry: #"{"attempt":2,"at":9000,"error":{"type":"provider","message":"try again"}}"#
            )
        )))
        let entries = message.entries(ordinal: 0)
        #expect(entries.count == 2)
        #expect(entries.first?.kind == .text("partial"))

        let notices = entryNotices(in: entries)
        #expect(notices.count == 1)
        let notice = try #require(notices.first)
        #expect(notice.kind == .retry)
        #expect(notice.text == "try again")
        #expect(notice.retry == OpenCodeRetryNotice(attempt: 2, at: wireDate(9000)))
        #expect(notice.resetAt == nil)
    }

    @Test func freeLimitNoticeCarriesResetTime() throws {
        let freeLimit = try #require(OpenCodeV2Decoding.message(wireData(
            assistantMessageJSON(
                id: "msg_free_limit", created: 1000, completed: 2000,
                error: #"{"type":"provider.free-limit","message":"You've used today's free messages.","retryAfterMs":60000}"#
            )
        )))
        let freeLimitNotices = entryNotices(in: freeLimit.entries(ordinal: 0))
        #expect(freeLimitNotices.count == 1)
        let notice = try #require(freeLimitNotices.first)
        #expect(notice.kind == .freeLimit)
        #expect(notice.text == "You've used today's free messages.")
        #expect(notice.retry == nil)
        #expect(notice.resetAt == wireDate(62000))

        let usageLimit = try #require(OpenCodeV2Decoding.message(wireData(
            assistantMessageJSON(
                id: "msg_usage_limit",
                error: #"{"type":"provider.usage-limit","message":"Usage limit reached"}"#
            )
        )))
        let usageNotices = entryNotices(in: usageLimit.entries(ordinal: 0))
        #expect(usageNotices.map(\.kind) == [.error])
        #expect(usageNotices.first?.text == "Usage limit reached")
    }

    @Test func malformedDiffCountsUseCheckedIntConversion() throws {
        let nearBoundary = 9_007_199_254_740_992
        let validTool = completedToolJSON(
            id: "tool_count_valid",
            name: "edit",
            input: #"{"path":"boundary.swift"}"#,
            metadata: diffMetadata(additions: "\(nearBoundary)", file: "boundary.swift")
        )
        let valid = try OpenCodeV2Decoding.toolDetail(
            toolDetailResponse(assistantMessageJSON(id: "msg_file_valid", content: [validTool])),
            toolID: "tool_count_valid"
        )
        #expect(valid.files?.first?.additions == nearBoundary)
        #expect(valid.files?.first?.deletions == 0)

        let counts: [(toolID: String, additions: String)] = [
            ("tool_count_boundary", "9223372036854775807"),
            ("tool_count_fractional", "1.5"),
            ("tool_count_negative", "-1")
        ]
        for item in counts {
            let tool = completedToolJSON(
                id: item.toolID,
                name: "patch",
                input: #"{"patchText":"x"}"#,
                metadata: diffMetadata(additions: item.additions, file: "bad.swift")
            )
            let detail = try OpenCodeV2Decoding.toolDetail(
                toolDetailResponse(assistantMessageJSON(id: "msg_file_counts", content: [tool])),
                toolID: item.toolID
            )
            #expect(detail.files == nil)
        }

        // A non-finite JSON number cannot be represented by JSONSerialization's
        // typed response path. The safe outcome is a typed malformed response, not
        // an Int conversion trap; it must never reach the Host as a crash.
        let nonfiniteTool = completedToolJSON(
            id: "tool_count_nonfinite",
            name: "patch",
            input: #"{"patchText":"x"}"#,
            metadata: diffMetadata(additions: "1e400", file: "bad.swift")
        )
        do {
            let detail = try OpenCodeV2Decoding.toolDetail(
                toolDetailResponse(assistantMessageJSON(
                    id: "msg_file_nonfinite", content: [nonfiniteTool]
                )),
                toolID: "tool_count_nonfinite"
            )
            #expect(detail.files == nil)
        } catch OpenCodeV2DecodingError.malformedResponse {
            // Expected safe rejection of a non-representable number.
        } catch {
            Issue.record("non-finite diff count escaped as \(error)")
        }
    }

    @Test func detailFilesShareDisplayBudget() throws {
        let budget = OpenCodeV2Decoding.detailDisplayBudget
        let huge = String(repeating: "a", count: budget + 1024)
        let hugeFiles = """
        {"files":[{"file":"huge.swift","patch":"@@ -0,0 +1 @@\\n+\(huge)","additions":1,"deletions":0,"status":"added"}]}
        """
        let smallFiles = diffMetadata(additions: "1", file: "small.swift")

        let half = budget / 2 - 1024
        let bigPath = String(repeating: "p", count: half)
        let bigText = String(repeating: "c", count: half)
        let combinedFiles = """
        {"files":[{"file":"combined.swift","patch":"@@ -0,0 +1 @@\\n+\(String(repeating: "d", count: 4096))","additions":1,"deletions":0,"status":"added"}]}
        """
        let tools = [
            completedToolJSON(
                id: "tool_small_files", name: "edit",
                input: #"{"path":"small.swift"}"#, metadata: smallFiles
            ),
            completedToolJSON(
                id: "tool_files_only", name: "patch",
                input: #"{"patchText":"x"}"#, metadata: hugeFiles
            ),
            completedToolJSON(
                id: "tool_combined_files", name: "edit",
                input: "{\"path\":\"\(bigPath)\"}",
                content: "[{\"type\":\"text\",\"text\":\"\(bigText)\"}]",
                metadata: combinedFiles
            ),
            completedToolJSON(
                id: "tool_other_files", name: "read",
                input: #"{"path":"huge.swift"}"#, metadata: hugeFiles
            )
        ]
        let response = toolDetailResponse(
            assistantMessageJSON(id: "msg_files_budget", content: tools)
        )

        let small = try OpenCodeV2Decoding.toolDetail(response, toolID: "tool_small_files")
        #expect(small.files?.count == 1)
        #expect(small.locallyLimited == false)

        let filesOnly = try OpenCodeV2Decoding.toolDetail(response, toolID: "tool_files_only")
        #expect(filesOnly.files == nil)
        #expect(filesOnly.locallyLimited)
        #expect(filesOnly.providerCompleteness == .unknown)

        let combined = try OpenCodeV2Decoding.toolDetail(response, toolID: "tool_combined_files")
        #expect(combined.files == nil)
        #expect(combined.locallyLimited)
        #expect(combined.input.utf8.count <= budget)
        #expect(combined.providerCompleteness == .unknown)

        let other = try OpenCodeV2Decoding.toolDetail(response, toolID: "tool_other_files")
        #expect(other.files == nil)
        #expect(other.locallyLimited == false)
        #expect(other.providerCompleteness == .unknown)
    }

    /// 2.4.0-.2 publish `session.step.first-token` as durable v1 before the first
    /// output-bearing provider event. The envelope timestamp is the first token;
    /// it is not a step registration and names only its assistant message.
    @Test func firstTokenEventDecodesAsAnAssistantInvalidation() throws {
        let event = try #require(wireEvent("""
        {"id":"evt_first_token","created":2500,"type":"session.step.first-token",
         "data":{"sessionID":"ses_a","assistantMessageID":"msg_a"},
         "durable":{"aggregateID":"ses_a","seq":7,"version":1}}
        """))
        #expect(event.type == "session.step.first-token")
        #expect(event.sessionID == "ses_a")
        #expect(event.created == wireDate(2500))
        #expect(event.durable == OpenCodeV2EventDurable(aggregateID: "ses_a", seq: 7, version: 1))
        guard case .step(let step) = event.data else {
            Issue.record("expected a typed step event")
            return
        }
        #expect(step.kind == .firstToken)
        #expect(step.assistantMessageID == "msg_a")
        #expect(step.cost == nil && step.tokens == nil && step.error == nil)

        let invalidation = try #require(event.transcriptInvalidation)
        #expect(invalidation.scope == .message)
        #expect(invalidation.messageID == "msg_a")
        #expect(invalidation.part?.kind == .step)
        #expect(invalidation.stepStartedAt == nil)
    }

    @Test func decodedEnvelopesEmitPinnedTranscriptReadScopes() throws {
        func window(_ sessionID: String = "ses_a") -> OpenCodeV2TranscriptInvalidation {
            OpenCodeV2TranscriptInvalidation(
                sessionID: sessionID, messageID: nil, scope: .window,
                part: nil, stepStartedAt: nil
            )
        }
        func message(
            _ kind: OpenCodeV2TranscriptPartIdentity.Kind,
            _ messageID: String = "msg_a",
            sessionID: String = "ses_a",
            ordinal: Int? = nil,
            toolID: String? = nil
        ) -> OpenCodeV2TranscriptInvalidation {
            OpenCodeV2TranscriptInvalidation(
                sessionID: sessionID, messageID: messageID, scope: .message,
                part: OpenCodeV2TranscriptPartIdentity(
                    kind: kind, ordinal: ordinal, toolID: toolID
                ),
                stepStartedAt: nil
            )
        }

        let cases: [(String, OpenCodeV2TranscriptInvalidation?)] = [
            (#"{"id":"evt_connected","created":1,"type":"server.connected","data":{}}"#, nil),
            (#"{"id":"evt_rpc","created":1,"type":"rpc.ping","data":{}}"#, nil),
            (#"{"id":"evt_exec_start","created":1,"type":"session.execution.started","data":{"sessionID":"ses_a"}}"#, window()),
            (#"{"id":"evt_exec_ok","created":1,"type":"session.execution.succeeded","data":{"sessionID":"ses_a"}}"#, window()),
            (#"{"id":"evt_exec_fail","created":1,"type":"session.execution.failed","data":{"sessionID":"ses_a","error":{"type":"x","message":"boom"}}}"#, window()),
            (#"{"id":"evt_exec_stop","created":1,"type":"session.execution.interrupted","data":{"sessionID":"ses_a","reason":"shutdown"}}"#, window()),
            (
                #"{"id":"evt_step_started","created":2,"type":"session.step.started","data":{"sessionID":"ses_a","assistantMessageID":"msg_a","agent":"build","model":{"id":"model","providerID":"provider"},"started":1}}"#,
                OpenCodeV2TranscriptInvalidation(
                    sessionID: "ses_a", messageID: "msg_a", scope: .windowAndMessage,
                    part: OpenCodeV2TranscriptPartIdentity(kind: .step, ordinal: nil, toolID: nil),
                    stepStartedAt: wireDate(1)
                )
            ),
            (
                #"{"id":"evt_step_first_token","created":1,"type":"session.step.first-token","data":{"sessionID":"ses_a","assistantMessageID":"msg_a"}}"#,
                OpenCodeV2TranscriptInvalidation(
                    sessionID: "ses_a", messageID: "msg_a", scope: .message,
                    part: OpenCodeV2TranscriptPartIdentity(kind: .step, ordinal: nil, toolID: nil),
                    stepStartedAt: nil
                )
            ),
            (#"{"id":"evt_step_streamed","created":1,"type":"session.step.streamed","data":{"sessionID":"ses_a","assistantMessageID":"msg_a"}}"#, message(.step)),
            (#"{"id":"evt_step_ended","created":1,"type":"session.step.ended","data":{"sessionID":"ses_a","assistantMessageID":"msg_a","finish":"stop","cost":0.1,"tokens":{"input":1,"output":2,"reasoning":3,"cache":{"read":4,"write":5}}}}"#, message(.step)),
            (#"{"id":"evt_step_failed","created":1,"type":"session.step.failed","data":{"sessionID":"ses_a","assistantMessageID":"msg_a","error":{"type":"x","message":"boom"}}}"#, message(.step)),
            (#"{"id":"evt_text_started","created":1,"type":"session.text.started","data":{"sessionID":"ses_a","assistantMessageID":"msg_a","ordinal":0}}"#, message(.text, ordinal: 0)),
            (#"{"id":"evt_text_delta","created":1,"type":"session.text.delta","data":{"sessionID":"ses_a","assistantMessageID":"msg_a","ordinal":0,"delta":"x"}}"#, message(.text, ordinal: 0)),
            (#"{"id":"evt_text_ended","created":1,"type":"session.text.ended","data":{"sessionID":"ses_a","assistantMessageID":"msg_a","ordinal":0,"text":"x"}}"#, message(.text, ordinal: 0)),
            (#"{"id":"evt_reasoning_started","created":1,"type":"session.reasoning.started","data":{"sessionID":"ses_a","assistantMessageID":"msg_a","ordinal":0}}"#, message(.reasoning, ordinal: 0)),
            (#"{"id":"evt_reasoning_delta","created":1,"type":"session.reasoning.delta","data":{"sessionID":"ses_a","assistantMessageID":"msg_a","ordinal":0,"delta":"x"}}"#, message(.reasoning, ordinal: 0)),
            (#"{"id":"evt_reasoning_ended","created":1,"type":"session.reasoning.ended","data":{"sessionID":"ses_a","assistantMessageID":"msg_a","ordinal":0,"text":"x"}}"#, message(.reasoning, ordinal: 0)),
            (#"{"id":"evt_tool_input_started","created":1,"type":"session.tool.input.started","data":{"sessionID":"ses_a","assistantMessageID":"msg_a","id":"tool_1","name":"shell"}}"#, message(.tool, toolID: "tool_1")),
            (#"{"id":"evt_tool_input_delta","created":1,"type":"session.tool.input.delta","data":{"sessionID":"ses_a","assistantMessageID":"msg_a","id":"tool_1","delta":"x"}}"#, message(.tool, toolID: "tool_1")),
            (#"{"id":"evt_tool_input_ended","created":1,"type":"session.tool.input.ended","data":{"sessionID":"ses_a","assistantMessageID":"msg_a","id":"tool_1","text":"x"}}"#, message(.tool, toolID: "tool_1")),
            (#"{"id":"evt_tool_called","created":1,"type":"session.tool.called","data":{"sessionID":"ses_a","assistantMessageID":"msg_a","id":"tool_1","input":{},"executed":true}}"#, message(.tool, toolID: "tool_1")),
            (#"{"id":"evt_tool_progress","created":1,"type":"session.tool.progress","data":{"sessionID":"ses_a","assistantMessageID":"msg_a","id":"tool_1","metadata":{}}}"#, message(.tool, toolID: "tool_1")),
            (#"{"id":"evt_tool_success","created":1,"type":"session.tool.success","data":{"sessionID":"ses_a","assistantMessageID":"msg_a","id":"tool_1","executed":true,"content":[{"type":"text","text":"ok"}]}}"#, message(.tool, toolID: "tool_1")),
            (#"{"id":"evt_tool_failed","created":1,"type":"session.tool.failed","data":{"sessionID":"ses_a","assistantMessageID":"msg_a","id":"tool_1","executed":true,"error":{"type":"x","message":"boom"}}}"#, message(.tool, toolID: "tool_1")),
            (#"{"id":"evt_retry","created":1,"type":"session.retry.scheduled","data":{"sessionID":"ses_a","assistantMessageID":"msg_a","attempt":2,"at":1,"error":{"type":"x","message":"retry"}}}"#, message(.retry)),
            (#"{"id":"evt_inbox_delivered","created":1,"type":"session.inbox.delivered","data":{"sessionID":"ses_a","inboxID":"inbox_1"}}"#, window()),
            (#"{"id":"evt_inbox_enqueued","created":1,"type":"session.inbox.enqueued","data":{"sessionID":"ses_a","inboxID":"inbox_1","item":{"type":"user"}}}"#, nil),
            (#"{"id":"evt_inbox_cancelled","created":1,"type":"session.inbox.cancelled","data":{"sessionID":"ses_a","inboxID":"inbox_1"}}"#, nil),
            (#"{"id":"evt_inbox_delivery","created":1,"type":"session.inbox.delivery.changed","data":{"sessionID":"ses_a","inboxID":"inbox_1","delivery":"queue"}}"#, nil),
            (#"{"id":"evt_synthetic","created":1,"type":"session.synthetic","data":{"sessionID":"ses_a","text":"done"}}"#, window()),
            (#"{"id":"evt_agent","created":1,"type":"session.agent.selected","data":{"sessionID":"ses_a","agent":"build"}}"#, window()),
            (#"{"id":"evt_model","created":1,"type":"session.model.selected","data":{"sessionID":"ses_a","model":{"id":"model","providerID":"provider"}}}"#, window()),
            (#"{"id":"evt_moved","created":1,"type":"session.moved","data":{"sessionID":"ses_a","projectID":"prj","location":{"directory":"/work"}}}"#, window()),
            (#"{"id":"evt_instructions","created":1,"type":"session.instructions.updated","data":{"sessionID":"ses_a","delta":{},"text":"rules"}}"#, window()),
            (#"{"id":"evt_instructions_empty","created":1,"type":"session.instructions.updated","data":{"sessionID":"ses_a","delta":{}}}"#, nil),
            (#"{"id":"evt_skill","created":1,"type":"session.skill.activated","data":{"sessionID":"ses_a","id":"skill_1","name":"brainstorming","text":"body"}}"#, window()),
            (#"{"id":"evt_shell_started","created":1,"type":"session.shell.started","data":{"sessionID":"ses_a","shell":{"id":"shell_1","status":"running","command":"ls","cwd":"/work","shell":"/bin/zsh","file":"/tmp/out","metadata":{},"time":{"started":1}}}}"#, window()),
            (#"{"id":"evt_shell_ended","created":1,"type":"session.shell.ended","data":{"sessionID":"ses_a","shell":{"id":"shell_1","status":"exited","command":"ls","cwd":"/work","shell":"/bin/zsh","file":"/tmp/out","metadata":{},"time":{"started":1},"exit":0},"output":{"output":"ok","cursor":0,"size":2,"truncated":false}}}"#, window()),
            (#"{"id":"evt_compaction_started","created":1,"type":"session.compaction.started","data":{"sessionID":"ses_a","reason":"manual"}}"#, window()),
            (#"{"id":"evt_compaction_delta","created":1,"type":"session.compaction.delta","data":{"sessionID":"ses_a","text":"x"}}"#, window()),
            (#"{"id":"evt_compaction_ended","created":1,"type":"session.compaction.ended","data":{"sessionID":"ses_a","reason":"manual","text":"summary"}}"#, window()),
            (#"{"id":"evt_compaction_failed","created":1,"type":"session.compaction.failed","data":{"sessionID":"ses_a","reason":"manual","error":{"type":"x","message":"boom"}}}"#, window()),
            (#"{"id":"evt_permission_asked","created":1,"type":"permission.asked","data":{"sessionID":"ses_a","id":"per_1","action":"bash","resources":[]}}"#, nil),
            (#"{"id":"evt_permission_replied","created":1,"type":"permission.replied","data":{"sessionID":"ses_a","requestID":"per_1","reply":"once"}}"#, nil),
            (#"{"id":"evt_form_created","created":1,"type":"form.created","data":{"form":{"id":"frm_1","sessionID":"ses_a","title":"Form","fields":[{"key":"name","type":"string"}]}}}"#, nil),
            (#"{"id":"evt_form_replied","created":1,"type":"form.replied","data":{"sessionID":"ses_a","id":"frm_1","answer":{}}}"#, nil),
            (#"{"id":"evt_form_cancelled","created":1,"type":"form.cancelled","data":{"sessionID":"ses_a","id":"frm_1"}}"#, nil),
            (#"{"id":"evt_session_created","created":1,"type":"session.created","data":{"sessionID":"ses_a","projectID":"prj","location":{"directory":"/work"},"slug":"s","version":"1"}}"#, nil),
            (#"{"id":"evt_session_deleted","created":1,"type":"session.deleted","data":{"sessionID":"ses_a"}}"#, nil),
            (#"{"id":"evt_session_renamed","created":1,"type":"session.renamed","data":{"sessionID":"ses_a","title":"T"}}"#, nil),
            (#"{"id":"evt_session_archived","created":1,"type":"session.archived","data":{"sessionID":"ses_a"}}"#, nil),
            (#"{"id":"evt_session_unarchived","created":1,"type":"session.unarchived","data":{"sessionID":"ses_a"}}"#, nil),
            (#"{"id":"evt_session_usage","created":1,"type":"session.usage.updated","data":{"sessionID":"ses_a","cost":0.1,"tokens":{"input":1,"output":2,"reasoning":3,"cache":{"read":4,"write":5}}}}"#, nil),
            (#"{"id":"evt_revert_staged","created":1,"type":"session.revert.staged","data":{"sessionID":"ses_a","revert":{"messageID":"msg_user"}}}"#, window()),
            (#"{"id":"evt_revert_cleared","created":1,"type":"session.revert.cleared","data":{"sessionID":"ses_a"}}"#, window()),
            (#"{"id":"evt_revert_committed","created":1,"type":"session.revert.committed","data":{"sessionID":"ses_a","to":"msg_a"}}"#, window())
        ]

        for (json, expected) in cases {
            let event = try #require(wireEvent(json), "\(json)")
            #expect(event.transcriptInvalidation == expected, "\(event.type)")
        }
    }

    @Test func denseDiffLinesAreOmittedBeforeSplittingRows() throws {
        let lineCount = 300_000
        // Each JSON-escaped "\\n" decodes to one patch newline. The additions patch
        // ends with a trailing newline; the empty patch has no visible rows but
        // still creates one split subsequence per newline plus the trailing empty.
        let denseAdditions = String(repeating: "+\\n", count: lineCount)
        let emptyLines = String(repeating: "\\n", count: lineCount)
        let decodedAdditions = String(repeating: "+\n", count: lineCount)
        let decodedEmptyLines = String(repeating: "\n", count: lineCount)
        #expect(decodedAdditions.utf8.count < OpenCodeV2Decoding.detailDisplayBudget)
        #expect(decodedEmptyLines.utf8.count < OpenCodeV2Decoding.detailDisplayBudget)

        let tools = [
            completedToolJSON(
                id: "tool_dense_additions", name: "patch",
                input: #"{"patchText":"x"}"#,
                metadata: """
                {"files":[{"file":"dense.swift","patch":"\(denseAdditions)","additions":\(lineCount),"deletions":0,"status":"added"}]}
                """
            ),
            completedToolJSON(
                id: "tool_dense_empty", name: "patch",
                input: #"{"patchText":"x"}"#,
                metadata: """
                {"files":[{"file":"empty.swift","patch":"\(emptyLines)","additions":0,"deletions":0,"status":"modified"}]}
                """
            ),
            completedToolJSON(
                id: "tool_normal_diff", name: "patch",
                input: #"{"patchText":"x"}"#,
                metadata: diffMetadata(additions: "1", file: "normal.swift")
            )
        ]
        let response = toolDetailResponse(
            assistantMessageJSON(id: "msg_dense_diffs", content: tools)
        )

        for toolID in ["tool_dense_additions", "tool_dense_empty"] {
            let detail = try OpenCodeV2Decoding.toolDetail(response, toolID: toolID)
            #expect(detail.files == nil, "\(toolID)")
            #expect(detail.locallyLimited, "\(toolID)")
            #expect(detail.providerCompleteness == .unknown, "\(toolID)")
        }

        let normal = try OpenCodeV2Decoding.toolDetail(response, toolID: "tool_normal_diff")
        let normalFiles = try #require(normal.files)
        #expect(normalFiles.count == 1)
        #expect(normalFiles[0].path == "normal.swift")
        #expect(normalFiles[0].lines.map(\.kind) == [.header, .removed, .added])
        #expect(normalFiles[0].lines.map(\.text) == ["@@ -1 +1 @@", "a", "b"])
        #expect(normal.locallyLimited == false)
        #expect(normal.providerCompleteness == .unknown)
    }

    @Test func reasoningTimeAndInstructionPathsDecodeAsTypedFacts() throws {
        let message = try #require(OpenCodeV2Decoding.message(wireData("""
        {
          "id": "msg_group", "type": "assistant", "time": {"created": 1000},
          "agent": "build", "model": {"id": "model", "providerID": "provider"},
          "content": [{
            "type": "reasoning", "text": "**Inspecting**\\n\\nbody",
            "time": {"created": 1500, "completed": 2500}
          }]
        }
        """)))
        let entry = try #require(message.entries(ordinal: 0).first)
        #expect(entry.kind == .reasoning("**Inspecting**\n\nbody"))
        #expect(entry.created == wireDate(1500))
        #expect(entry.reasoningCompleted == wireDate(2500))

        let missingTime = try #require(OpenCodeV2Decoding.message(wireData("""
        {
          "id": "msg_no_time", "type": "assistant", "time": {"created": 1000},
          "agent": "build", "model": {"id": "model", "providerID": "provider"},
          "content": [{"type": "reasoning", "text": "**Pending**"}]
        }
        """)))
        let missingEntry = try #require(missingTime.entries(ordinal: 0).first)
        #expect(missingEntry.reasoningCompleted == nil)
        #expect(missingEntry.created == wireDate(1000))

        let instructions = try #require(OpenCodeV2Decoding.message(wireData("""
        {
          "id": "msg_instructions", "type": "synthetic", "time": {"created": 1},
          "text": "model text", "description": "Loaded instructions",
          "metadata": {"instruction": {"paths": ["/repo/AGENTS.md", "/repo/.claude/CLAUDE.md"]}}
        }
        """)))
        let notice = try #require(entriesNotices(instructions.entries(ordinal: 0)).first)
        #expect(notice.instructionPaths == ["/repo/AGENTS.md", "/repo/.claude/CLAUDE.md"])
        #expect(notice.kind == .info)
    }

    @Test func instructionSourcesKeysNeverBecomePathsOrFileCounts() throws {
        let system = try #require(OpenCodeV2Decoding.message(wireData("""
        {
          "id": "msg_system", "type": "system", "time": {"created": 1},
          "text": "model text", "description": "Instructions updated",
          "metadata": {"instructionSources": ["README.md", "AGENTS.md"]}
        }
        """)))
        let systemNotice = try #require(entriesNotices(system.entries(ordinal: 0)).first)
        #expect(systemNotice.instructionPaths == nil)

        let synthetic = try #require(OpenCodeV2Decoding.message(wireData("""
        {
          "id": "msg_synthetic", "type": "synthetic", "time": {"created": 1},
          "text": "model text", "description": "Notice",
          "metadata": {"instructionSources": {"README.md": true}}
        }
        """)))
        let syntheticNotice = try #require(entriesNotices(synthetic.entries(ordinal: 0)).first)
        #expect(syntheticNotice.instructionPaths == nil)

        let wrongShape = try #require(OpenCodeV2Decoding.message(wireData("""
        {
          "id": "msg_wrong", "type": "synthetic", "time": {"created": 1},
          "text": "model text", "description": "Notice",
          "metadata": {"instruction": {"paths": [3, null, "kept.md"]}}
        }
        """)))
        let wrongNotice = try #require(entriesNotices(wrongShape.entries(ordinal: 0)).first)
        #expect(wrongNotice.instructionPaths == ["kept.md"])
    }

    // MARK: Peer question-form decoding

    @Test func peerQuestionFormRetainsQuestionOptionsCustomAndMultiSelect() throws {
        let formJSON = """
        {
          "id": "frm_q", "sessionID": "ses_root", "title": "Questions",
          "metadata": {"kind": "question", "tool": {"id": "tool_q", "messageID": "msg_q"}},
          "fields": [
            {
              "key": "q0", "title": "Color", "description": "Pick a color", "type": "string",
              "options": [
                {"value": "Red", "label": "Red", "description": "Warm"},
                {"value": "Blue", "label": "Blue"}
              ],
              "custom": true
            },
            {
              "key": "q1", "title": "Tags", "description": "Pick tags", "type": "multiselect",
              "required": true, "custom": true,
              "options": [
                {"value": "Fast", "label": "Fast"},
                {"value": "Careful", "label": "Careful"}
              ]
            }
          ]
        }
        """
        let forms = try OpenCodeV2Decoding.peerForms(
            wireData("{\"data\":[\(formJSON)]}"),
            session: HarnessSessionID("ses_root")
        )
        #expect(forms.count == 1)
        let form = try #require(forms.first)
        #expect(form.id == "frm_q")
        #expect(form.session == HarnessSessionID("ses_root"))
        #expect(form.title == "Questions")
        #expect(form.fields == [
            OpenCodeAgentMessageQuestionField(
                key: "q0", header: "Color", question: "Pick a color",
                options: [
                    OpenCodeAgentMessageQuestionOption(value: "Red", label: "Red", description: "Warm"),
                    OpenCodeAgentMessageQuestionOption(value: "Blue", label: "Blue", description: nil),
                ],
                multiSelect: false, custom: true, required: false
            ),
            OpenCodeAgentMessageQuestionField(
                key: "q1", header: "Tags", question: "Pick tags",
                options: [
                    OpenCodeAgentMessageQuestionOption(value: "Fast", label: "Fast", description: nil),
                    OpenCodeAgentMessageQuestionOption(value: "Careful", label: "Careful", description: nil),
                ],
                multiSelect: true, custom: true, required: true
            ),
        ])
        let pending = try #require(form.pending)
        #expect(pending.kind == .question)
        #expect(pending.requestID == "frm_q")
        #expect(pending.questions == [
            AgentMessagingQuestion(
                header: "Color", question: "Pick a color",
                options: [
                    AgentMessagingQuestion.Option(label: "Red", description: "Warm"),
                    AgentMessagingQuestion.Option(label: "Blue"),
                ],
                multiSelect: false, custom: true
            ),
            AgentMessagingQuestion(
                header: "Tags", question: "Pick tags",
                options: [
                    AgentMessagingQuestion.Option(label: "Fast"),
                    AgentMessagingQuestion.Option(label: "Careful"),
                ],
                multiSelect: true, custom: true
            ),
        ])

        // The native conversation decoder keeps its explicit TUI fallback for
        // custom question fields; the peer path above is separate.
        let native = try OpenCodeV2Decoding.form(wireData(formJSON))
        guard case .unsupported = native.presentation else {
            Issue.record("native form decoding must keep custom fields on the TUI fallback")
            return
        }
    }

    @Test func peerQuestionFormRejectsOrSkipsShapesThePeerMustNotAnswer() throws {
        func form(_ metadata: String, fields: String, session: String = "ses_root") -> Data {
            wireData("""
            {"data":[{
              "id":"frm_case","sessionID":"\(session)","title":"Questions",
              "metadata":\(metadata),"fields":\(fields)
            }]}
            """)
        }

        // Non-question forms are native UI/TUI business, not peer questions.
        #expect(try OpenCodeV2Decoding.peerForms(
            form(#"{"kind":"auth"}"#, fields: #"[{"key":"q0","description":"Name","type":"string","custom":true}]"#),
            session: HarnessSessionID("ses_root")
        ).isEmpty)
        #expect(try OpenCodeV2Decoding.peerForms(
            form(#"{"kind":"question"}"#, fields: #"[{"key":"q0","description":"Name","type":"string","hidden":true,"custom":true}]"#),
            session: HarnessSessionID("ses_root")
        ).isEmpty)
        #expect(try OpenCodeV2Decoding.peerForms(
            form(#"{"kind":"question"}"#, fields: #"[{"key":"q0","description":"Name","type":"number","custom":true}]"#),
            session: HarnessSessionID("ses_root")
        ).isEmpty)

        // Wrong-session or structurally malformed forms fail closed.
        #expect(throws: (any Error).self) {
            _ = try OpenCodeV2Decoding.peerForms(
                form(#"{"kind":"question"}"#, fields: #"[{"key":"q1","description":"Name","type":"string","custom":true}]"#),
                session: HarnessSessionID("ses_root")
            )
        }
        #expect(throws: (any Error).self) {
            _ = try OpenCodeV2Decoding.peerForms(
                form(#"{"kind":"question"}"#, fields: #"[{"key":"q0","description":"Name","type":"string","custom":true}]"#, session: "ses_other"),
                session: HarnessSessionID("ses_root")
            )
        }
        #expect(throws: (any Error).self) {
            _ = try OpenCodeV2Decoding.peerForms(
                form(#"{"kind":"question"}"#, fields: #"[]"#),
                session: HarnessSessionID("ses_root")
            )
        }
        #expect(throws: (any Error).self) {
            _ = try OpenCodeV2Decoding.peerForms(
                form(#"{"kind":"question"}"#, fields: #"[{"key":"q0","type":"string","custom":true}]"#),
                session: HarnessSessionID("ses_root")
            )
        }
        #expect(throws: (any Error).self) {
            _ = try OpenCodeV2Decoding.peerForms(
                form(#"{"kind":"question"}"#, fields: #"[{"key":"q0","description":"Name","type":"string","custom":true,"options":[{"value":"A","label":"A"},{"value":"A","label":"A"}]}]"#),
                session: HarnessSessionID("ses_root")
            )
        }
    }

    @Test func peerPermissionsAdmitOnlyTheExactSafeLiterals() throws {
        let data = wireData("""
        {"data":[
          {"id":"per_pwd","sessionID":"ses_root","action":"shell","resources":["pwd"],
           "save":["pwd"],"source":{"type":"tool","id":"tool_1","messageID":"msg_1"}},
          {"id":"per_git","sessionID":"ses_root","action":"shell","resources":["git status --short"],
           "save":[]},
          {"id":"per_devnull","sessionID":"ses_root","action":"read","resources":["/dev/null"],
           "save":["*"],"source":{"type":"tool","id":"tool_2","messageID":"msg_2"}}
        ]}
        """)
        let candidates = try OpenCodeV2Decoding.peerPermissions(data, session: HarnessSessionID("ses_root"))
        #expect(candidates == [
            .answerable(OpenCodeAgentMessagePermission(
                requestID: "per_pwd", session: HarnessSessionID("ses_root"), safe: .shellPwd)),
            .answerable(OpenCodeAgentMessagePermission(
                requestID: "per_git", session: HarnessSessionID("ses_root"), safe: .shellGitStatusShort)),
            .answerable(OpenCodeAgentMessagePermission(
                requestID: "per_devnull", session: HarnessSessionID("ses_root"), safe: .readDevNull)),
        ])
        #expect(candidates[0].pending == .answerablePermission(requestID: "per_pwd"))
        #expect(candidates[0].summary == "pwd")
    }

    @Test func unsafePeerPermissionsBecomeHumanOnlyWithoutProviderDetail() throws {
        let cases = [
            #"{"id":"p1","sessionID":"ses_root","action":"shell","resources":["pwd","ls"]}"#,
            #"{"id":"p2","sessionID":"ses_root","action":"shell","resources":["rm -rf /"]}"#,
            #"{"id":"p3","sessionID":"ses_root","action":"read","resources":["/dev/null:1-2"]}"#,
            #"{"id":"p4","sessionID":"ses_root","action":"read","resources":["/etc/passwd"]}"#,
            #"{"id":"p5","sessionID":"ses_root","action":"shell","resources":["pwd"],"message":"approve me"}"#,
            #"{"id":"p6","sessionID":"ses_root","action":"webfetch","resources":["https://example.com"]}"#,
        ]
        for item in cases {
            let candidates = try OpenCodeV2Decoding.peerPermissions(
                wireData("{\"data\":[\(item)]}"),
                session: HarnessSessionID("ses_root")
            )
            #expect(candidates.count == 1)
            #expect(candidates[0].pending == .humanOnlyPermission)
            #expect(candidates[0].requestID == nil)
        }

        // A wrong-session permission is malformed, not answerable and not a
        // human-only projection for the requested root.
        #expect(throws: (any Error).self) {
            _ = try OpenCodeV2Decoding.peerPermissions(
                wireData("""
                {"data":[{"id":"p7","sessionID":"ses_other","action":"shell","resources":["pwd"]}]}
                """),
                session: HarnessSessionID("ses_root")
            )
        }
    }
}

private func entriesNotices(
    _ entries: [OpenCodeConversationEntry]
) -> [OpenCodeConversationNotice] {
    entries.compactMap { entry in
        guard case .notice(let notice) = entry.kind else { return nil }
        return notice
    }
}

private func wireData(_ text: String) -> Data {
    Data(text.utf8)
}

private func wireEvent(_ text: String) -> OpenCodeV2Event? {
    OpenCodeV2Decoding.event(wireData(text))
}

private func wireDate(_ milliseconds: Double) -> Date {
    Date(timeIntervalSince1970: milliseconds / 1000)
}

private func responseMessageData(_ response: Data) throws -> Data {
    let object = try #require(JSONSerialization.jsonObject(with: response) as? [String: Any])
    let message = try #require(object["data"])
    return try JSONSerialization.data(withJSONObject: message)
}

private func assistantMessageJSON(
    id: String,
    created: Double = 1,
    completed: Double? = nil,
    agent: String = "build",
    providerID: String = "provider",
    modelID: String = "model",
    content: [String] = [],
    error: String? = nil,
    retry: String? = nil
) -> String {
    let completedField = completed.map { ",\"completed\":\($0)" } ?? ""
    var fields = [
        "\"id\":\"\(id)\"",
        "\"type\":\"assistant\"",
        "\"time\":{\"created\":\(created)\(completedField)}",
        "\"agent\":\"\(agent)\"",
        "\"model\":{\"id\":\"\(modelID)\",\"providerID\":\"\(providerID)\"}",
        "\"content\":[\(content.joined(separator: ","))]"
    ]
    if let error {
        fields.append("\"error\":\(error)")
    }
    if let retry {
        fields.append("\"retry\":\(retry)")
    }
    return "{\(fields.joined(separator: ","))}"
}

private func completedToolJSON(
    id: String,
    name: String,
    input: String,
    content: String = #"[{"type":"text","text":"ok"}]"#,
    metadata: String? = nil
) -> String {
    let metadataField = metadata.map { ",\"metadata\":\($0)" } ?? ""
    return """
    {"type":"tool","id":"\(id)","name":"\(name)","time":{"created":1},"state":{"status":"completed","input":\(input),"content":\(content)\(metadataField)}}
    """
}

private func failedToolJSON(
    id: String,
    name: String,
    input: String,
    message: String
) -> String {
    """
    {"type":"tool","id":"\(id)","name":"\(name)","time":{"created":1},"state":{"status":"error","input":\(input),"error":{"type":"tool","message":"\(message)"}}}
    """
}

private func toolDetailResponse(_ message: String) -> Data {
    wireData("{\"data\":\(message)}")
}

private func messagePageData(_ messages: [String], next: String? = nil) -> Data {
    let nextValue = next.map { "\"\($0)\"" } ?? "null"
    return wireData("{\"data\":[\(messages.joined(separator: ","))],\"cursor\":{\"previous\":null,\"next\":\(nextValue)}}")
}

private func diffMetadata(additions: String, file: String) -> String {
    """
    {"files":[{"file":"\(file)","patch":"@@ -1 +1 @@\\n-a\\n+b","additions":\(additions),"deletions":0,"status":"modified"}]}
    """
}

private func toolSummaries(in message: OpenCodeV2Message) -> [OpenCodeToolSummary] {
    message.entries(ordinal: 0).compactMap { entry in
        guard case .tool(let summary) = entry.kind else { return nil }
        return summary
    }
}

private func toolSummary(
    _ toolID: String,
    in summaries: [OpenCodeToolSummary]
) -> OpenCodeToolSummary? {
    summaries.first { $0.toolID == toolID }
}

private func entryNotices(
    in entries: [OpenCodeConversationEntry]
) -> [OpenCodeConversationNotice] {
    entries.compactMap { entry in
        guard case .notice(let notice) = entry.kind else { return nil }
        return notice
    }
}
