#if os(macOS)
import AppKit
import Foundation
import MuxHavenCore
import MuxHavenHost
import Testing
@testable import MuxHavenMac

/// Window titles and subtitles (UI icon spec §6.1). Expectations are built from `Strings` parts so
/// they hold in any localization.
@MainActor struct WindowSubtitleTests {
    init() { _ = NSApplication.shared }

    @Test func homeSummaryOmitsZeroParts() {
        #expect(Strings.homeSummary(running: 2, needingYou: 1) == Strings.runningCount(2) + " · " + Strings.needingYouCount(1))
        #expect(Strings.homeSummary(running: 2, needingYou: 0) == Strings.runningCount(2))
        #expect(Strings.homeSummary(running: 0, needingYou: 1) == Strings.needingYouCount(1))
        #expect(Strings.homeSummary(running: 0, needingYou: 0) == "")
    }

    @Test func homeSubtitleCountsRunningSessions() throws {
        let f = try Fixture(); defer { f.close() }
        #expect(f.model.windowSubtitle(for: .home) == Strings.runningCount(4))
        #expect(f.model.windowTitle(for: .home) == Strings.home)
    }

    @Test func sessionSubtitleIsGroupAndBranch() throws {
        let f = try Fixture(); defer { f.close() }
        let id = f.records[1].id
        #expect(f.model.windowSubtitle(for: .session(id)) == "A")
        #expect(f.model.windowTitle(for: .session(id)) == "Session 1")
    }

    @Test func sessionSubtitleAppendsEndedProcessLabel() throws {
        let f = try Fixture(endFirst: true); defer { f.close() }
        let id = f.records[0].id
        #expect(f.model.windowSubtitle(for: .session(id)) == "A · " + Strings.processLabel(.exited(code: 0)))
    }

    @Test func nativeTabTitlesDoNotRenameTheTerminalOrWindow() throws {
        let f = try Fixture(); defer { f.close() }
        var session = f.records[1]
        session.openCodeNativeTabs = OpenCodeTabsPresentationTests.session().openCodeNativeTabs
        session.openCodeNativeTabs?.snapshot.tabs[0].title = "Native conversation title"
        f.model.apply([session])
        #expect(f.model.windowTitle(for: .session(session.id)) == "Session 1")
        #expect(f.model.windowSubtitle(for: .session(session.id)) == "A")
    }

    @Test func settingsHasNoSubtitle() throws {
        let f = try Fixture(); defer { f.close() }
        #expect(f.model.windowSubtitle(for: .settings) == "")
        #expect(f.model.windowTitle(for: .settings) == Strings.settings)
    }

    @MainActor private struct Fixture {
        let root: URL
        let model: AppModel
        let records: [TerminalSession]

        init(endFirst: Bool = false) throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("window-subtitle-" + UUID().uuidString)
            let wa = Workspace(name: "A"), wb = Workspace(name: "B")
            records = (0..<4).map { index in
                TerminalSession(title: "Session \(index)", workingDirectory: "/tmp", harness: .shell,
                                process: endFirst && index == 0 ? .exited(code: 0) : .running,
                                createdAt: Date(timeIntervalSince1970: Double(index)), recordID: SessionRecordID(),
                                metadata: SessionMetadata(group: index == 3 ? .workspace(wb.id) : .workspace(wa.id)))
            }
            model = AppModel(host: DemoTerminalHost(seedDirectory: URL(fileURLWithPath: "/tmp")), isDemo: true,
                             preferencesStore: PreferencesStore(directory: root))
            model.updatePreferences { $0.workspaces = [wa, wb] }
            model.apply(records)
        }

        func close() { try? FileManager.default.removeItem(at: root) }
    }
}
#endif
