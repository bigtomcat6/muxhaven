import Foundation
import MuxHavenCore
@testable import MuxHavenHost
import Testing

struct ClaudeManagedEventStopTests {
    private let session = HarnessSessionID("00000000-0000-4000-8000-000000000001")

    private func payload(_ fields: String) -> Data {
        Data("""
        {"session_id":"\(session.rawValue)","transcript_path":"/tmp/\(session.rawValue).jsonl","cwd":"/tmp","hook_event_name":"Stop",\(fields)}
        """.utf8)
    }

    @Test func parsedStopCarriesItsExplicitInactiveState() throws {
        let event = try #require(ClaudeManagedEventParser.parse(payload(
            #""stop_hook_active":false,"background_tasks":[],"session_crons":[]"#)))
        #expect(event.stopHookActive == false)
        #expect(event.payload == .stop(promptID: nil, hasBackgroundWork: false))
    }

    @Test func activeMissingOrMalformedStopFlagsStaySilent() {
        #expect(ClaudeManagedEventParser.parse(payload(
            #""stop_hook_active":true,"background_tasks":[],"session_crons":[]"#)) == nil,
                "A stop-hook replay must never become delivery evidence")
        #expect(ClaudeManagedEventParser.parse(payload(
            #""background_tasks":[],"session_crons":[]"#)) == nil)
        #expect(ClaudeManagedEventParser.parse(payload(
            #""stop_hook_active":"false","background_tasks":[],"session_crons":[]"#)) == nil)
        #expect(ClaudeManagedEventParser.parse(payload(
            #""stop_hook_active":0,"background_tasks":[],"session_crons":[]"#)) == nil)
    }

    @Test func nonStopEventsHaveNoStopState() throws {
        let start = Data("""
        {"session_id":"\(session.rawValue)","transcript_path":"/tmp/\(session.rawValue).jsonl","cwd":"/tmp","hook_event_name":"SessionStart","source":"startup"}
        """.utf8)
        let event = try #require(ClaudeManagedEventParser.parse(start))
        #expect(event.stopHookActive == nil)
        #expect(event.payload == .sessionStart(source: "startup", sessionTitle: nil))
    }
}
