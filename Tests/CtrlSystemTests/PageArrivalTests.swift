import Foundation
import Testing

@testable import CtrlSystem

@Suite("Waiting for a page to load")
struct PageArrivalTests {
    /// When a page can be read that is looked at ten times a second, if it can within ten seconds.
    private func readyAfter(_ page: (_ seconds: Double) -> (progress: Double?, text: String)) -> Double? {
        var arrival = PageArrival()
        for tenth in 0...100 {
            let now = Double(tenth) / 10
            let (progress, text) = page(now)
            let blocks = text.isEmpty ? [] : [PageText.Block(kind: .text, text: text)]
            if arrival.isReady(progress: progress, text: PageText(blocks: blocks), at: 500 + now) { return now }
        }
        return nil
    }

    @Test("A page is read as soon as it has loaded and stands still")
    func ordinary() {
        #expect(readyAfter { $0 < 1 ? (0.4, "") : (1, "Results") } == 1.2)
    }

    @Test("Text that only comes after the page says it has loaded is waited for")
    func lateText() {
        #expect(readyAfter { $0 < 0.5 ? (0.4, "") : $0 < 1.5 ? (1, "") : (1, "Results") } == 1.7)
    }

    @Test("Adverts that go on loading do not hold up the text")
    func slowAdverts() throws {
        let ready = try #require(readyAfter { $0 < 1 ? (0.2, "") : (0.7, "The article") })
        #expect(ready > 1.7 && ready < 2)
    }

    @Test("A page that says nothing about loading is read once it stands still")
    func noProgress() throws {
        let ready = try #require(readyAfter { (nil, $0 < 1 ? "Loading \($0)" : "The article") })
        #expect(ready > 1.7 && ready < 2)
    }

    @Test("A loaded page with no text, or one that keeps changing, is not waited for much longer")
    func neverSettles() {
        #expect(readyAfter { _ in (1, "") } == 2)
        #expect(readyAfter { (1, "It is \($0)") } == 2)
    }

    @Test("A page that is still blank and loading is not there yet")
    func blank() {
        #expect(readyAfter { _ in (0.1, "") } == nil)
    }

    @Test("The start of a page says which call gives the rest")
    func start() {
        let page = PageText(blocks: (1...100).map { PageText.Block(kind: .text, text: "Line \($0) of the page.") })
        let part = page.part(filter: nil, offset: 0, size: 200, nextCall: "call `browser`")
        #expect(part.text.hasPrefix("Line 1 of the page.\n"))
        #expect(part.text.hasSuffix("For the next part, call `browser` with offset=\(part.next ?? -1).]"))
        #expect(page.part(filter: nil, offset: part.next ?? 0).text.hasPrefix("Line "))
    }
}
