import Testing
@testable import MuxHavenCore

@Suite("Program-supplied text sanitizing")
struct AttentionTextTests {
    @Test("Control, bidi and zero-width characters are removed and length is capped")
    func attentionTextIsSanitized() {
        let raw = "a\u{1B}[31mb\u{202E}c\u{200B}" + String(repeating: "z", count: 500)
        let clean = AttentionText.sanitize(raw)
        #expect(clean.unicodeScalars.allSatisfy { ![.control, .format].contains($0.properties.generalCategory) })
        #expect(clean.count <= AttentionText.maximumLength)
        #expect(clean.hasPrefix("a[31mbc"))
    }

    @Test("Ordinary text, including CJK and emoji, is unchanged")
    func ordinaryTextIsKept() {
        #expect(AttentionText.sanitize("构建完成 ✅ build ok") == "构建完成 ✅ build ok")
    }
}
