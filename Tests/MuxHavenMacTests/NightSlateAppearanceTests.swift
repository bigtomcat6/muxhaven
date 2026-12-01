#if os(macOS)
import AppKit
import MuxHavenCore
import MuxHavenHost
import Testing
@testable import MuxHavenMac

@MainActor @Suite(.serialized)
struct NightSlateAppearanceTests {
    private let base = TerminalProfile(font: .monospacedSystemFont(ofSize: 13, weight: .regular),
        foreground: .black, background: .white, backgroundOpacity: 0.8, cursor: nil,
        selection: nil, ansi: Array(repeating: .black, count: 16))

    @Test func nightSlateReplacesColorsButKeepsTheFont() {
        #expect(base.applying(.terminalApp) == base)
        let profile = base.applying(.nightSlate)
        #expect(profile.font == base.font)
        #expect(profile.backgroundOpacity == 1)
        #expect(profile.appearance.background == TerminalAppearance.RGB(red: 0x19, green: 0x1B, blue: 0x27))
        #expect(profile.appearance.foreground == TerminalAppearance.RGB(red: 0xD6, green: 0xD8, blue: 0xE0))
        #expect(profile.appearance.ansi.count == 16)
        #expect(Set(profile.appearance.ansi.map { [$0.red, $0.green, $0.blue] }).count == 16)
        #expect(profile.cursor != nil)
        #expect(profile.selection != nil)

        // OpenCode keeps its near-black surface on top of the theme.
        let openCode = TerminalSession(title: "OpenCode", workingDirectory: "/tmp", harness: .opencode, process: .running)
        let surface = profile.forSession(openCode).appearance
        #expect(surface.background == TerminalAppearance.openCodeBackground)
        #expect(surface.foreground == profile.appearance.foreground)
    }

    @Test func cardColorFollowsTheDisplayedSurface() async {
        let shell = TerminalSession(title: "Shell", workingDirectory: "/tmp", harness: .shell, process: .running)
        let openCode = TerminalSession(title: "OpenCode", workingDirectory: "/tmp", harness: .opencode, process: .running)
        let model = AppModel(host: DemoTerminalHost(seedDirectory: URL(fileURLWithPath: "/tmp")), isDemo: true)
        model.apply([shell, openCode])
        var appliedAppearances: [AppearanceTheme] = []
        model.applyAppearance = { appliedAppearances.append($0) }
        #expect(model.detailCardColor(for: .home) == nil)
        #expect(model.detailCardColor(for: .session(shell.id)) == nil)

        await model.setAppearanceTheme(.nightSlate)
        #expect(model.preferences.appearance == .nightSlate)
        #expect(model.terminalProfile.backgroundOpacity == 1)
        #expect(model.detailCardColor(for: .home) == NightSlate.page)
        #expect(model.detailCardColor(for: .settings) == NightSlate.page)
        #expect(model.detailCardColor(for: .session(shell.id)) == NightSlate.page)
        let openCodeCard = model.detailCardColor(for: .session(openCode.id))?.usingColorSpace(.sRGB)
        #expect(openCodeCard.map { Int(($0.redComponent * 255).rounded()) } == Int(TerminalAppearance.openCodeBackground.red))

        await model.setAppearanceTheme(.terminalApp)
        #expect(model.detailCardColor(for: .home) == nil)
        #expect(model.terminalProfile == TerminalProfile.current(.terminalApp))
        #expect(appliedAppearances == [.nightSlate, .terminalApp])
    }
}
#endif
