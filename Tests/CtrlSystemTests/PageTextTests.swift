import CtrlCore
import Foundation
import Testing

@testable import CtrlSystem

@Suite("Reading web pages")
struct PageTextTests {
    /// The part of a page's Accessibility tree that matters here.
    private struct Element: PageElement {
        var facts: PageFacts
        var inside: [Element] = []

        func children() -> [Element] { inside }
    }

    private func element(_ role: String, _ inside: Element..., subrole: String = "", value: String = "", label: String = "") -> Element {
        Element(facts: PageFacts(role: role, subrole: subrole, value: value, label: label), inside: inside)
    }
    private func text(_ value: String) -> Element { element("AXStaticText", value: value) }
    private func link(_ inside: Element...) -> Element { Element(facts: PageFacts(role: "AXLink"), inside: inside) }
    private func paragraph(_ inside: Element...) -> Element { Element(facts: PageFacts(role: "AXGroup"), inside: inside) }

    private func read(_ elements: Element...) -> String { PageText(of: elements).text() }

    @Test("A sentence split by links and bold words is one line again")
    func sentences() {
        let bold = element("AXGroup", text("two"), subrole: "AXStrongStyleGroup")
        #expect(read(
            paragraph(text("Use "), link(text("SpeechAnalyzer")), text(" and its "), bold, text(" modules.")),
            paragraph(text("Next paragraph."))
        ) == "Use [SpeechAnalyzer] and its two modules.\nNext paragraph.")
    }

    @Test("Words are kept apart in a browser that trims every piece")
    func trimmedPieces() {
        #expect(read(paragraph(text("Use"), link(text("SpeechAnalyzer")), text("to enable"))) == "Use [SpeechAnalyzer] to enable")
    }

    @Test("Headings, tables and lists keep their shape")
    func structure() {
        let heading = element("AXHeading", link(text("Results")), value: "2")
        let row = element("AXRow", element("AXCell", text("Speed")), element("AXCell", text("180 tokens")))
        let column = element("AXColumn", element("AXCell", text("Speed")))
        let item = element("AXGroup", element("AXListMarker", value: "•"), element("AXGroup", text("First")))
        #expect(read(heading, element("AXTable", row, column), element("AXList", item, subrole: "AXContentList"))
            == "## [Results]\nSpeed | 180 tokens\nFirst")
    }

    @Test("Code keeps its lines")
    func code() {
        #expect(read(element("AXGroup", text("let a = 1\n    let b = 2\n"), subrole: "AXPreformattedStyleGroup")) == "let a = 1\n    let b = 2")
    }

    private var page: [Element] {
        [
            element("AXGroup", link(text("Pricing")), link(text("Docs")), subrole: "AXLandmarkNavigation"),
            element("AXGroup", element("AXHeading", text("Guide"), value: "1"), paragraph(text("The body.")), element("AXButton", label: "Copy link")),
            element("AXGroup", text("© 2026"), subrole: "AXLandmarkContentInfo"),
        ]
    }

    @Test("Menus, footers and buttons are left out, but a filter finds them")
    func asides() {
        let page = PageText(of: page)
        #expect(page.text() == "# Guide\nThe body.")
        #expect(page.part(filter: "copy link", offset: 0).text == "The body.\n[Button] Copy link\n© 2026")
        #expect(page.part(filter: "pricing", offset: 0).text.hasPrefix("[Pricing]"))
        #expect(page.part(filter: "nothing like this", offset: 0).text.hasPrefix("(Nothing on the page has any of these words"))
    }

    @Test("A search covers the whole page wherever the reader has got to, and shows the lines that match best")
    func search() {
        let filler = (1...400).map { PageText.Block(kind: .text, text: "Rule \($0) says the deposit stays with the office. " + String(repeating: "x", count: 80)) }
        let answer = [
            PageText.Block(kind: .heading(level: 2), text: "Moving out"),
            PageText.Block(kind: .text, text: "If you leave before the lease ends, the deposit comes back in 14 days."),
        ]
        let page = PageText(blocks: filler + answer)
        let best = page.part(filter: "deposit early leave break", offset: 19_840)
        #expect(best.text.hasPrefix("[No line has all of these words. These have the most of them:]\n"))
        #expect(best.text.contains("## Moving out\nIf you leave before the lease ends, the deposit comes back in 14 days."))
        #expect(best.text.hasSuffix("Read the page without a filter to see everything.]"))
        #expect(best.text.count < TextPart.size + 300 && best.next == nil)
        #expect(page.part(filter: "leave deposit", offset: 0).text.hasPrefix("## Moving out\n"))

        let huge = PageText(blocks: [PageText.Block(kind: .text, text: String(repeating: "word ", count: 50_000))])
        #expect(huge.part(filter: "word", offset: 0).text.count < TextPart.size + 300)
        #expect(page.part(filter: " ", offset: 0).next != nil)
    }

    @Test("A page that is nothing but navigation is still shown")
    func onlyNavigation() {
        #expect(read(element("AXGroup", link(text("Pricing")), subrole: "AXLandmarkNavigation")) == "[Pricing]")
    }

    @Test("A link around a heading and the same text again is shown once")
    func repeats() {
        #expect(read(link(element("AXHeading", text("Big news"), value: "3")), paragraph(text("Big news"))) == "### [Big news]")
    }

    @Test("Passwords are never read")
    func passwords() {
        #expect(read(element("AXTextField", text("hunter2"), subrole: "AXSecureTextField"), paragraph(text("Sign in"))) == "Sign in")
    }

    @Test("Reading that runs out of time keeps what it has and says so")
    func outOfTime() {
        var asked = 0
        let cut = PageText(of: (1...10).map { paragraph(text("Line \($0)")) }) {
            asked += 1
            return asked > 4 ? "too slow" : nil
        }
        #expect(cut.text() == "Line 1\nLine 2")
        #expect(cut.cutShort == "too slow")
    }
}
