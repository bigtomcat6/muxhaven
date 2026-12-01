import Foundation
import Testing
@testable import MuxHavenCore

struct OpenCodeNativeTabsTests {
    @Test func legacyCatalogueHasNoLiveProjection() throws {
        let session = TerminalSession(title: "fixture", workingDirectory: "/tmp", harness: .opencode)
        let decoded = try JSONDecoder().decode(TerminalSession.self, from: JSONEncoder().encode(session))
        #expect(decoded.openCodeNativeTabs == nil)
        #expect(decoded.openCodeAttention == nil)
    }
    @Test func homeHasNoInventedSession() throws {
        let snapshot = OpenCodeNativeTabsSnapshot(layoutGeneration: 1, enabled: true, route: .home,
            tabs: [], canCreate: true, canReopen: false, complete: true)
        #expect(try JSONDecoder().decode(OpenCodeNativeTabsSnapshot.self,
            from: JSONEncoder().encode(snapshot)) == snapshot)
        #expect(snapshot.tabs.isEmpty)
    }
    @Test func sanitizesControlsWithoutBreakingGraphemes() {
        #expect(OpenCodeTabTitle.sanitize("\u{1B}标题\u{202E}a\u{2066}\u{85}") == "标题a")
        let family = "👨‍👩‍👧‍👦"
        let title = OpenCodeTabTitle.sanitize(String(repeating: family, count: 30))
        #expect(title == String(repeating: family, count: 10))
        #expect(title.utf8.count == 250)
        #expect(OpenCodeTabTitle.sanitize("e\u{301}") == "e\u{301}")
    }
    @Test func legacyBridgeDoesNotRequireNewBlocks() throws {
        let original = OpenCodeBridgeSnapshot(bridgeID: UUID(), sequence: 1, selectionGeneration: 1,
            selectedSessionID: nil, rootSessionID: nil, activity: .idle, complete: true, sessions: [])
        let decoded = try JSONDecoder().decode(OpenCodeBridgeSnapshot.self, from: JSONEncoder().encode(original))
        #expect(decoded.nativeTabs == nil)
        #expect(decoded.tabAttention == nil)
    }
}
