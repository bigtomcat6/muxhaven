#if os(macOS)
import AppKit
import MuxHavenCore
import MuxHavenHost

/// How terminals look: the default profile of the system Terminal app, recolored by the
/// appearance theme.
///
/// Read at launch and whenever MuxHaven becomes active. Font, background opacity and selection
/// color stay in the client; the colors also go to the Host, so programs that ask for them see
/// what is shown.
struct TerminalProfile: Equatable {
    var font: NSFont
    var foreground: NSColor
    /// Opaque; the opacity is kept separately because terminals store colors without alpha.
    var background: NSColor
    var backgroundOpacity: CGFloat
    var cursor: NSColor?
    var selection: NSColor?
    var ansi: [NSColor]
    var usesOpenCodeBackground = false

    /// Resolve from the base profile each time so a shell handoff restores the user's opacity.
    func forSession(_ session: TerminalSession) -> Self {
        guard session.usesOpenCodeBackground else { return self }
        var profile = self
        let rgb = TerminalAppearance.openCodeBackground
        profile.background = NSColor(srgbRed: CGFloat(rgb.red) / 255, green: CGFloat(rgb.green) / 255,
            blue: CGFloat(rgb.blue) / 255, alpha: 1)
        profile.backgroundOpacity = 1
        profile.usesOpenCodeBackground = true
        return profile
    }

    var appearance: TerminalAppearance {
        TerminalAppearance(
            foreground: Self.rgb(foreground),
            background: Self.rgb(background),
            cursor: cursor.map(Self.rgb),
            ansi: ansi.map(Self.rgb)
        )
    }

    static func current(_ theme: AppearanceTheme = .terminalApp) -> TerminalProfile {
        (systemTerminalDefault() ?? fallback).applying(theme)
    }

    /// Night Slate keeps the Terminal profile's font and replaces its colors with an opaque
    /// scheme (Night Slate design §2).
    func applying(_ theme: AppearanceTheme) -> Self {
        guard theme == .nightSlate else { return self }
        var profile = self
        profile.foreground = NightSlate.foreground
        profile.background = NightSlate.page
        profile.backgroundOpacity = 1
        profile.cursor = NightSlate.cursor
        profile.selection = NightSlate.selection
        profile.ansi = NightSlate.ansi
        return profile
    }

    // MARK: Reading

    private static let ansiKeys = [
        "ANSIBlackColor", "ANSIRedColor", "ANSIGreenColor", "ANSIYellowColor",
        "ANSIBlueColor", "ANSIMagentaColor", "ANSICyanColor", "ANSIWhiteColor",
        "ANSIBrightBlackColor", "ANSIBrightRedColor", "ANSIBrightGreenColor", "ANSIBrightYellowColor",
        "ANSIBrightBlueColor", "ANSIBrightMagentaColor", "ANSIBrightCyanColor", "ANSIBrightWhiteColor",
    ]

    /// Terminal's own colors for a profile that leaves one unset (its Basic profile).
    private static let terminalANSI: [UInt32] = [
        0x000000, 0x990000, 0x00A600, 0x999900, 0x0000B2, 0xB200B2, 0x00A6B2, 0xBFBFBF,
        0x666666, 0xE50000, 0x00D900, 0xE5E500, 0x0000FF, 0xE500E5, 0x00E5E5, 0xE5E5E5,
    ]

    private static var fallback: TerminalProfile {
        TerminalProfile(
            font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
            foreground: .black,
            background: .white,
            backgroundOpacity: 1,
            cursor: nil,
            selection: nil,
            ansi: terminalANSI.map(color(hex:))
        )
    }

    /// Reads Terminal's preferences without changing them. Nil when there is no readable profile.
    private static func systemTerminalDefault() -> TerminalProfile? {
        guard let preferences = UserDefaults(suiteName: "com.apple.Terminal"),
              let name = preferences.string(forKey: "Default Window Settings"),
              let profile = preferences.dictionary(forKey: "Window Settings")?[name] as? [String: Any]
        else { return nil }

        func archived<T: NSObject & NSSecureCoding>(_ type: T.Type, _ key: String) -> T? {
            guard let data = profile[key] as? Data else { return nil }
            return try? NSKeyedUnarchiver.unarchivedObject(ofClass: type, from: data)
        }
        func color(_ key: String) -> NSColor? {
            archived(NSColor.self, key)?.usingColorSpace(.sRGB)
        }

        let background = color("BackgroundColor") ?? .white
        return TerminalProfile(
            font: archived(NSFont.self, "Font") ?? fallback.font,
            foreground: color("TextColor") ?? .black,
            background: background.withAlphaComponent(1),
            backgroundOpacity: background.alphaComponent,
            cursor: color("CursorColor"),
            selection: color("SelectionColor"),
            ansi: ansiKeys.enumerated().map { index, key in color(key) ?? Self.color(hex: terminalANSI[index]) }
        )
    }

    // MARK: Conversion

    static func color(hex: UInt32) -> NSColor {
        NSColor(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: 1
        )
    }

    private static func rgb(_ color: NSColor) -> TerminalAppearance.RGB {
        let srgb = color.usingColorSpace(.sRGB) ?? color
        func channel(_ value: CGFloat) -> UInt8 { UInt8((min(max(value, 0), 1) * 255).rounded()) }
        return TerminalAppearance.RGB(
            red: channel(srgb.redComponent), green: channel(srgb.greenComponent), blue: channel(srgb.blueComponent)
        )
    }
}
#endif
