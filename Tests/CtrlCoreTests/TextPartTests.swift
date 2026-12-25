import CtrlCore
import Testing

@Suite("Long texts in parts")
struct TextPartTests {
    @Test("The parts of a text add up to the text, and end with whole lines")
    func parts() throws {
        let whole = (1...50).map { "Line number \($0)" }.joined(separator: "\n")
        var read = "", offset: Int? = 0
        while let start = offset {
            let part = TextPart(of: whole, from: start, size: 100)
            #expect(part.next == nil || part.text.hasSuffix("\n"))
            #expect((part.note == nil) == (part.next == nil))
            read += part.text
            offset = part.next
        }
        #expect(read == whole)
    }

    @Test("One long line is cut where it has to be, and an offset past the end gives nothing")
    func edges() {
        let part = TextPart(of: String(repeating: "x", count: 250), from: 100, size: 100)
        #expect(part.text.count == 100 && part.next == 200)
        #expect(TextPart(of: "short", from: 99).text.isEmpty)
        #expect(TextPart(of: "short", from: -5).text == "short")
    }
}
