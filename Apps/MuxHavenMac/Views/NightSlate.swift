#if os(macOS)
import AppKit

/// Night Slate's fixed palette (Night Slate design §2): a neutral window frame around a cool,
/// dark card. The terminal scheme shares the page color so a terminal's padding blends in.
enum NightSlate {
    static let chrome = TerminalProfile.color(hex: 0x464646)
    /// Home and Settings, and the terminal background.
    static let page = TerminalProfile.color(hex: 0x191B27)
    static let raised = TerminalProfile.color(hex: 0x20202C)
    static let raisedBorder = TerminalProfile.color(hex: 0x242632)

    static let foreground = TerminalProfile.color(hex: 0xD6D8E0)
    static let cursor = TerminalProfile.color(hex: 0xC8CCD8)
    static let selection = TerminalProfile.color(hex: 0x343A52)
    static let ansi: [NSColor] = [
        0x262838, 0xE06C75, 0x98C379, 0xE5C07B, 0x61AFEF, 0xC678DD, 0x56B6C2, 0xC8CCD8,
        0x5C6178, 0xF07882, 0xA9D88B, 0xF0D08E, 0x82C0FF, 0xD79AEB, 0x73CCD8, 0xEEF0F6,
    ].map(TerminalProfile.color(hex:))
}
#endif
