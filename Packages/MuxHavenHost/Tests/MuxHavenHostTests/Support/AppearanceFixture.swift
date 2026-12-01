import MuxHavenHost

enum AppearanceFixture {
    static let first = TerminalAppearance(
        foreground: .init(red: 0x12, green: 0x34, blue: 0x56),
        background: .init(red: 0x23, green: 0x45, blue: 0x67),
        cursor: .init(red: 0x34, green: 0x56, blue: 0x78),
        ansi: (0..<16).map { .init(red: UInt8($0), green: 0x80, blue: 0xff) }
    )
    static let second = TerminalAppearance(
        foreground: .init(red: 0xab, green: 0xcd, blue: 0xef),
        background: .init(red: 0x98, green: 0x76, blue: 0x54),
        cursor: .init(red: 0x87, green: 0x65, blue: 0x43),
        ansi: (0..<16).map { .init(red: 0xff, green: 0x40, blue: UInt8($0)) }
    )
}
