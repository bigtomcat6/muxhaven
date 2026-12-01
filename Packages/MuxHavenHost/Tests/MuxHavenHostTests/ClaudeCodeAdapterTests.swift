import Foundation
import MuxHavenCore
import MuxHavenHost
import Testing

@Suite("Claude Code fixture adapter")
struct ClaudeCodeAdapterTests {
    private let session = HarnessSessionID("ses-fixture-1")
    private static let observed = [ClaudeCodeFixtures.sessionBound, ClaudeCodeFixtures.userSubmittedWork,
                                   ClaudeCodeFixtures.turnSucceeded, ClaudeCodeFixtures.sessionEnded]

    private func context(runtime: URL? = nil, hook: String = "/tmp/My Apps/muxhaven-hook") -> HarnessLaunchContext {
        HarnessLaunchContext(
            runtimeDirectory: runtime ?? FileManager.default.temporaryDirectory.appendingPathComponent("adapter-" + UUID().uuidString),
            statusSocket: URL(fileURLWithPath: "/tmp/synthetic-status.sock"),
            hookExecutable: URL(fileURLWithPath: hook), harnessExecutable: "synthetic-claude"
        )
    }

    @Test func sessionBound() {
        #expect(ClaudeCodeAdapter.parse(ClaudeCodeFixtures.sessionBound) == [ParsedSignal(.bindSession(session), session: session)])
    }

    @Test func userSubmittedWork() {
        #expect(ClaudeCodeAdapter.parse(ClaudeCodeFixtures.userSubmittedWork) == [ParsedSignal(.status(.executionStarted), session: session)])
    }

    @Test func turnSucceeded() {
        #expect(ClaudeCodeAdapter.parse(ClaudeCodeFixtures.turnSucceeded) == [ParsedSignal(.status(.executionSucceeded), session: session, outcome: "prompt:synthetic")])
    }

    @Test func turnFailedByAPIErrorIsATerminalOutcome() {
        #expect(ClaudeCodeAdapter.parse(ClaudeCodeFixtures.turnFailed) == [ParsedSignal(.status(.executionFailed), session: session)])
    }

    @Test func turnFailedCarriesOnlyTheDocumentedOptionalCommonFields() throws {
        var changed = try #require(JSONSerialization.jsonObject(with: ClaudeCodeFixtures.turnFailed) as? [String: Any])
        changed["prompt_id"] = "prompt-fixture-2"
        changed["permission_mode"] = "default"
        changed["scratchpad_dir"] = "synthetic"
        #expect(ClaudeCodeAdapter.parse(try JSONSerialization.data(withJSONObject: changed)) ==
                [ParsedSignal(.status(.executionFailed), session: session, outcome: "prompt:prompt-fixture-2")])
    }

    @Test func turnFailedShapeFailsClosed() throws {
        let original = try #require(JSONSerialization.jsonObject(with: ClaudeCodeFixtures.turnFailed) as? [String: Any])
        for key in ["error", "session_id", "transcript_path", "cwd", "hook_event_name"] {
            var changed = original
            changed.removeValue(forKey: key)
            #expect(ClaudeCodeAdapter.parse(try JSONSerialization.data(withJSONObject: changed)).isEmpty, "Missing \(key)")
        }
        for (key, value) in [("error", 42 as Any), ("error", "" as Any),
                             ("error_details", 42 as Any), ("last_assistant_message", ["synthetic"] as Any),
                             ("schema_version", 2 as Any)] {
            var changed = original
            changed[key] = value
            #expect(ClaudeCodeAdapter.parse(try JSONSerialization.data(withJSONObject: changed)).isEmpty,
                    "Wrong shape for \(key)")
        }
    }

    @Test func sessionEnded() {
        #expect(ClaudeCodeAdapter.parse(ClaudeCodeFixtures.sessionEnded) == [ParsedSignal(.monitoring(.unavailable), session: session)])
    }

    @Test func unknownPayloadYieldsNoSignal() {
        for payload in [ClaudeCodeFixtures.unknownEvent, ClaudeCodeFixtures.malformed,
                        Data("[]".utf8), Data("null".utf8), Data("1".utf8), Data()] {
            #expect(ClaudeCodeAdapter.parse(payload).isEmpty)
        }
    }

    @Test(arguments: observed)
    func requiredFieldsRejectMissingAndWrongTypes(_ fixture: Data) throws {
        let original = try #require(JSONSerialization.jsonObject(with: fixture) as? [String: Any])
        for key in original.keys {
            var missing = original
            missing.removeValue(forKey: key)
            // SessionEnd also had a captured variant without prompt_id.
            if !(key == "prompt_id" && original["hook_event_name"] as? String == "SessionEnd") {
                #expect(ClaudeCodeAdapter.parse(try JSONSerialization.data(withJSONObject: missing)).isEmpty, "Missing \(key)")
            }
            for wrong in [NSNull(), 42, true, ["newer": "shape"], ["synthetic"]] as [Any] {
                var changed = original
                changed[key] = wrong
                #expect(ClaudeCodeAdapter.parse(try JSONSerialization.data(withJSONObject: changed)).isEmpty, "Wrong type for \(key): \(wrong)")
            }
        }
    }

    @Test(arguments: observed)
    func invalidSessionIDsAndUnknownEventsAreRejected(_ fixture: Data) throws {
        let original = try #require(JSONSerialization.jsonObject(with: fixture) as? [String: Any])
        for invalidID in ["", " \n\t", "synthetic\u{0}id", "synthetic\nid"] {
            var changed = original
            changed["session_id"] = invalidID
            #expect(ClaudeCodeAdapter.parse(try JSONSerialization.data(withJSONObject: changed)).isEmpty)
        }
        for event in ["Notification", "PermissionRequest", "FutureSyntheticEvent", "stop", ""] {
            var changed = original
            changed["hook_event_name"] = event
            #expect(ClaudeCodeAdapter.parse(try JSONSerialization.data(withJSONObject: changed)).isEmpty)
        }
    }

    @Test(arguments: observed)
    func newerShapeYieldsNoSignal(_ fixture: Data) throws {
        var changed = try #require(JSONSerialization.jsonObject(with: fixture) as? [String: Any])
        changed["schema_version"] = 2
        #expect(ClaudeCodeAdapter.parse(try JSONSerialization.data(withJSONObject: changed)).isEmpty)
    }

    @Test func incompatibleObservedValuesYieldNoSignal() throws {
        let cases: [(Data, String, Any)] = [
            (ClaudeCodeFixtures.sessionBound, "source", "resume"),
            (ClaudeCodeFixtures.sessionEnded, "reason", "future-reason"),
            (ClaudeCodeFixtures.turnSucceeded, "stop_hook_active", true),
            (ClaudeCodeFixtures.turnSucceeded, "stop_hook_active", 0),
            (ClaudeCodeFixtures.turnSucceeded, "effort", [:]),
            (ClaudeCodeFixtures.turnSucceeded, "effort", ["level": 1]),
            (ClaudeCodeFixtures.turnSucceeded, "effort", ["level": "synthetic", "newer": "shape"]),
            (ClaudeCodeFixtures.turnSucceeded, "background_tasks", [["status": "failed"]]),
            (ClaudeCodeFixtures.turnSucceeded, "session_crons", ["synthetic"])
        ]
        for (fixture, key, value) in cases {
            var changed = try #require(JSONSerialization.jsonObject(with: fixture) as? [String: Any])
            changed[key] = value
            #expect(ClaudeCodeAdapter.parse(try JSONSerialization.data(withJSONObject: changed)).isEmpty, "Incompatible \(key)")
        }
    }

    @Test func sessionEndWithoutOptionalPromptID() throws {
        var changed = try #require(JSONSerialization.jsonObject(with: ClaudeCodeFixtures.sessionEnded) as? [String: Any])
        changed.removeValue(forKey: "prompt_id")
        #expect(ClaudeCodeAdapter.parse(try JSONSerialization.data(withJSONObject: changed)) == [ParsedSignal(.monitoring(.unavailable), session: session)])
    }

    @Test func bindingUsesPayloadIdentityNotHostIdentity() throws {
        var changed = try #require(JSONSerialization.jsonObject(with: ClaudeCodeFixtures.sessionBound) as? [String: Any])
        changed["session_id"] = "another-synthetic-session"
        let id = HarnessSessionID("another-synthetic-session")
        #expect(ClaudeCodeAdapter.parse(try JSONSerialization.data(withJSONObject: changed)) == [ParsedSignal(.bindSession(id), session: id)])
    }

    @Test func bashPermissionCarriesOnlyTheValidatedToolCategory() throws {
        let at = Date(timeIntervalSince1970: 100)
        let signals = ClaudeCodeAdapter.parse(ClaudeCodeFixtures.inputRequested, at: at)
        let evidence = StatusEvidence(
            source: .claudeHook, event: "permission.request", observedAt: at,
            selectedSession: session, rootSession: session, permissionTool: "Bash"
        )
        #expect(signals == [
            ParsedSignal(.status(.inputRequested), session: session),
            ParsedSignal(.evidence(evidence), session: session)
        ])
        let encoded = try #require(String(data: JSONEncoder().encode(evidence), encoding: .utf8))
        #expect(!encoded.contains("synthetic"))
    }

    @Test func capabilitiesMatchSupportedScenarios() {
        #expect(ClaudeCodeAdapter.kind == .claudeCode)
        #expect(ClaudeCodeAdapter.capabilities == [.started, .inputRequested, .succeeded, .failed, .sessionBinding])
        for absent in [.inputProvided, .cancelled, .retry, .liveMonitoring] as [AdapterCapabilities] {
            #expect(!ClaudeCodeAdapter.capabilities.contains(absent))
        }
        let all: AdapterCapabilities = [.started, .inputRequested, .inputProvided, .succeeded, .failed,
                                        .cancelled, .retry, .sessionBinding, .liveMonitoring]
        #expect(all.rawValue == 0x1ff)
        #expect(ClaudeCodeAdapter.capabilities.rawValue == 0x9b)
    }

    @Test func launchesKeepEnvironmentAndDescriptorsSeparate() throws {
        let first = context(), second = context(), a = TerminalSessionID(), b = TerminalSessionID()
        let one = try ClaudeCodeAdapter.launch(terminalID: a, context: first)
        let two = try ClaudeCodeAdapter.launch(terminalID: b, context: second)
        #expect(one.executable == "synthetic-claude")
        #expect(one.environment == [MuxHavenEnvironment.terminalID: a.rawValue.uuidString,
                                    MuxHavenEnvironment.statusSocket: "/tmp/synthetic-status.sock"])
        #expect(one.environment[MuxHavenEnvironment.terminalID] == a.rawValue.uuidString)
        #expect(two.environment[MuxHavenEnvironment.terminalID] == b.rawValue.uuidString)
        #expect(one.generatedFiles.first?.url != two.generatedFiles.first?.url)
        let repeated = try ClaudeCodeAdapter.launch(terminalID: a, context: first)
        #expect(repeated.environment == one.environment)
        #expect(repeated.generatedFiles == one.generatedFiles)
        #expect(Array(repeated.arguments.dropLast()) == Array(one.arguments.dropLast()))
        #expect(one.arguments.dropLast().last == "--session-id")
        #expect(one.arguments.last.flatMap(UUID.init(uuidString:)) != nil)
        #expect(repeated.arguments.last != one.arguments.last)
    }
}
