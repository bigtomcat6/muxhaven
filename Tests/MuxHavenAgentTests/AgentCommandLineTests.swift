import Foundation
import MuxHavenCore
import Testing
@testable import MuxHavenAgent

struct AgentCommandLineTests {
    private let child = SessionRecordID(
        UUID(uuidString: "11111111-1111-4111-8111-111111111111")!)

    @Test func parsesSpawnTaskVerbatim() throws {
        let invocation = try AgentCommandLine.parse(
            ["spawn", "/tmp/a directory", "Fix the bug; keep spaces and symbols 雪"])
        #expect(invocation == .spawn(
            directory: "/tmp/a directory",
            task: "Fix the bug; keep spaces and symbols 雪"))
    }

    @Test func parsesSendAndNotifyUserVerbatim() throws {
        #expect(try AgentCommandLine.parse(
            ["send", child.rawValue.uuidString, "quoted \"text\"\nwith newline"])
            == .send(child: child, text: "quoted \"text\"\nwith newline"))
        #expect(try AgentCommandLine.parse(["notify-user", "done\nwith details"])
            == .notifyUser(message: "done\nwith details"))
    }

    @Test func parsesAnswerJSON() throws {
        let JSON = #"{"name":{"text":{"_0":"value"}},"enabled":{"bool":{"_0":true}},"tags":{"choices":{"_0":["a","b"]}}}"#
        let invocation = try AgentCommandLine.parse(
            ["answer", child.rawValue.uuidString, "req_123", JSON])
        #expect(invocation == .answer(
            child: child, requestID: "req_123",
            values: [
                "name": .text("value"),
                "enabled": .bool(true),
                "tags": .choices(["a", "b"]),
            ]))
    }

    @Test func parsesPermitAllowAndReject() throws {
        #expect(try AgentCommandLine.parse(
            ["permit", child.rawValue.uuidString, "request-1", "allow"])
            == .permit(child: child, requestID: "request-1", decision: .allow))
        #expect(try AgentCommandLine.parse(
            ["permit", child.rawValue.uuidString, "request-1", "reject"])
            == .permit(child: child, requestID: "request-1", decision: .reject))
    }

    @Test func parsesStopListStatusWait() throws {
        #expect(try AgentCommandLine.parse(["stop", child.rawValue.uuidString])
            == .stop(child: child))
        #expect(try AgentCommandLine.parse(["list"]) == .list(json: false))
        #expect(try AgentCommandLine.parse(["list", "--json"]) == .list(json: true))
        #expect(try AgentCommandLine.parse(["status", child.rawValue.uuidString])
            == .status(child: child, json: false))
        #expect(try AgentCommandLine.parse(["status", child.rawValue.uuidString, "--json"])
            == .status(child: child, json: true))
        #expect(try AgentCommandLine.parse(["wait"]) == .wait)
    }

    @Test func rejectsUnknownOrArbitraryTransportOptions() {
        #expect(throws: AgentCommandLineError.unknownCommand("rpc")) {
            try AgentCommandLine.parse(["rpc", "/tmp/socket", "list"])
        }
        #expect(throws: AgentCommandLineError.unknownCommand("--socket")) {
            try AgentCommandLine.parse(["--socket", "/tmp/socket", "list"])
        }
        #expect(throws: AgentCommandLineError.unknownCommand("spawn2")) {
            try AgentCommandLine.parse(["spawn2", "/tmp", "task"])
        }
    }

    @Test func rejectsWrongArity() {
        for arguments in [
            [], ["spawn"], ["spawn", "/tmp"], ["send", child.rawValue.uuidString],
            ["answer", child.rawValue.uuidString, "req"], ["permit", child.rawValue.uuidString],
            ["stop"], ["list", "--json", "extra"], ["status"],
            ["status", child.rawValue.uuidString, "--json", "extra"],
            ["wait", "1000"], ["notify-user"],
        ] {
            #expect(throws: AgentCommandLineError.self) {
                try AgentCommandLine.parse(arguments)
            }
        }
    }

    @Test func rejectsInvalidChildRequestAndDecision() {
        #expect(throws: AgentCommandLineError.invalidChildID) {
            try AgentCommandLine.parse(["stop", "not-a-uuid"])
        }
        #expect(throws: AgentCommandLineError.missingValue("request ID")) {
            try AgentCommandLine.parse(["permit", child.rawValue.uuidString, "", "allow"])
        }
        #expect(throws: AgentCommandLineError.invalidDecision) {
            try AgentCommandLine.parse(["permit", child.rawValue.uuidString, "req", "always"])
        }
    }

    @Test func rejectsMalformedAnswers() {
        for value in ["[]", "{\"name\":\"text\"}", "{\"name\":{\"unknown\":\"value\"}}", "not json"] {
            #expect(throws: AgentCommandLineError.invalidAnswersJSON) {
                try AgentCommandLine.parse(["answer", child.rawValue.uuidString, "req", value])
            }
        }
    }

    @Test func rejectsEmptyOrOversizedText() {
        #expect(throws: AgentCommandLineError.invalidMessage) {
            try AgentCommandLine.parse(["spawn", "/tmp", ""])
        }
        #expect(throws: AgentCommandLineError.invalidMessage) {
            try AgentCommandLine.parse(["notify-user", String(repeating: "x", count: AgentCommandLine.maximumTextBytes + 1)])
        }
    }
}
