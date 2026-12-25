import CtrlCore
import Foundation

/// An element of a web page, as Accessibility shows it.
protocol PageElement {
    var facts: PageFacts { get }
    /// Asked for once, and only if the reader goes into the element.
    func children() -> [Self]
}

struct PageFacts: Equatable {
    var role: String
    var subrole = ""
    var value = ""
    var title = ""
    var label = ""
    var isSelected = false

    /// The name the page gives it, which its own text may lack.
    var name: String { [title, label].map(PageText.tidy).first { !$0.isEmpty } ?? "" }
}

/// The readable text of a web page: paragraphs in one piece, headings, lists and tables, without the page's machinery.
struct PageText: Equatable, Sendable {
    struct Block: Equatable, Sendable {
        enum Kind: Equatable, Sendable {
            case text
            case heading(level: Int)
            /// A button or tab, which is something to press and not something to read.
            case control(String)
        }

        var kind: Kind
        var text: String
        /// In a navigation bar, page header, footer or search box.
        var isAside = false

        var isControl: Bool { if case .control = kind { true } else { false } }

        var line: String {
            switch kind {
            case .text: text
            case .heading(let level): String(repeating: "#", count: min(max(level, 1), 6)) + " " + text
            case .control(let name): "[\(name)] \(text)"
            }
        }
    }

    private(set) var blocks: [Block] = []
    /// Why the end of the page is missing, if it is.
    private(set) var cutShort: String?

    init(blocks: [Block], cutShort: String? = nil) {
        self.blocks = blocks
        self.cutShort = cutShort
    }

    /// - Parameter stop: Asked before each element. A reason ends the reading there.
    init(of roots: [some PageElement], stop: @escaping () -> String? = { nil }) {
        let watch = Watch(stop: stop)
        var reader = Reader(watch: watch)
        for root in roots { reader.read(root) }
        reader.endParagraph()
        blocks = Self.withoutRepeats(Self.joined(reader.blocks, keepsSpaces: watch.sawSpaces))
        cutShort = watch.reason
    }

    // MARK: - Showing It

    /// What there is to read, or everything if the page is nothing but controls and menus.
    func text() -> String {
        let main = blocks.filter { !$0.isControl && !$0.isAside }
        return (main.isEmpty ? blocks : main).map(\.line).joined(separator: "\n")
    }

    /// The page from `offset` on, or what a search of the whole page finds, with a note if there is more to it.
    func part(
        filter: String?, offset: Int, size: Int = TextPart.size, nextCall: String = "make the same call"
    ) -> (text: String, next: Int?) {
        if let filter = filter.map(Self.tidy), !filter.isEmpty { return (found(filter), nil) }
        let whole = text()
        if whole.isEmpty { return ("(the page has no readable text)", nil) }
        let part = TextPart(of: whole, from: offset, size: size)
        if part.text.isEmpty { return ("(the page ends before offset \(offset); it has \(whole.count) characters)", nil) }
        return ([part.text, part.note(call: nextCall).map { "[\($0)]" }].compactMap { $0 }.joined(separator: "\n"), part.next)
    }

    /// The lines with all of the words, or else those with the most of them, each with its neighbours. Looks at buttons,
    /// menus and page headers too.
    private func found(_ filter: String) -> String {
        let all = Set(BrowserInspector.filterTokens(filter))
        let long = all.filter { $0.count >= 3 }
        let words = long.isEmpty ? all : long
        let lines = blocks.map(\.line)
        let scores = lines.map { line in
            let line = line.lowercased()
            return words.count { line.contains($0) }
        }
        let best = scores.max() ?? 0
        guard best > 0 else {
            return "(Nothing on the page has any of these words: \(filter). It may say it in other words; to be sure, read the page without a filter.)"
        }
        let hits = best == words.count
            ? lines.indices.filter { scores[$0] == best }
            : lines.indices.filter { scores[$0] > 0 }.sorted { (scores[$1], $0) < (scores[$0], $1) }
        var shown = Set<Int>()
        var room = TextPart.size
        var left = 0
        for hit in hits where !shown.contains(hit) {
            let more = [hit - 1, hit, hit + 1].filter { lines.indices.contains($0) && !shown.contains($0) }
            let size = more.reduce(0) { $0 + lines[$1].count + 1 }
            guard size <= room || shown.isEmpty else {
                left += 1
                continue
            }
            shown.formUnion(more)
            room -= size
        }
        var text = shown.sorted().map { lines[$0] }.joined(separator: "\n")
        if text.count > TextPart.size {
            text = String(text.prefix(TextPart.size))
            left += 1
        }
        if best < words.count { text = "[No line has all of these words. These have the most of them:]\n" + text }
        if left > 0 { text += "\n[\(left) more lines have some of the words. Read the page without a filter to see everything.]" }
        return text
    }

    static func tidy(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    // MARK: - Reading It

    private final class Watch {
        private let stop: () -> String?
        private(set) var reason: String?
        /// Browsers keep the space between two pieces of a sentence in one of them. If none does, they have been trimmed.
        var sawSpaces = false

        init(stop: @escaping () -> String?) { self.stop = stop }

        var isOver: Bool {
            if reason == nil { reason = stop() }
            return reason != nil
        }
    }

    /// A block whose text is still in the pieces the page keeps it in. A link or a bold word splits a sentence.
    private struct Draft {
        var kind: Block.Kind
        var pieces: [String]
        var isAside: Bool

        var isControl: Bool { if case .control = kind { true } else { false } }
    }

    private struct Reader {
        let watch: Watch
        var blocks: [Draft] = []
        private var paragraph: [String] = []
        private var isAside = false

        init(watch: Watch, isAside: Bool = false) {
            self.watch = watch
            self.isAside = isAside
        }

        mutating func endParagraph() {
            guard !paragraph.isEmpty else { return }
            blocks.append(Draft(kind: .text, pieces: paragraph, isAside: isAside))
            paragraph.removeAll()
        }

        /// What an element holds, as blocks of its own.
        private func inside(_ element: some PageElement) -> [Draft] {
            var reader = Reader(watch: watch, isAside: isAside)
            for child in element.children() { reader.read(child) }
            reader.endParagraph()
            return reader.blocks
        }

        mutating func read(_ element: some PageElement) {
            guard !watch.isOver else { return }
            let facts = element.facts
            guard !ElementContext.isSecure(role: facts.role, subrole: facts.subrole) else { return }

            switch facts.role {
            case "AXStaticText":
                let text = facts.value.isEmpty ? facts.name : facts.value
                if text.contains(where: \.isNewline), PageText.tidy(text).isEmpty { return endParagraph() }
                guard !text.isEmpty else { return }
                if text.first?.isWhitespace == true || text.last?.isWhitespace == true { watch.sawSpaces = true }
                paragraph.append(text)

            case "AXLink":
                let content = inside(element)
                let readable = content.filter { !$0.isControl }
                if readable.isEmpty {
                    if !facts.name.isEmpty { paragraph.append("[\(facts.name)]") }
                } else if readable.count == 1, readable[0].kind == .text {
                    paragraph += PageText.bracketed(readable[0].pieces)
                } else {
                    endParagraph()
                    blocks += readable.enumerated().map { index, draft in
                        var draft = draft
                        if index == 0 { draft.pieces = PageText.bracketed(draft.pieces) }
                        return draft
                    }
                }

            case "AXHeading":
                endParagraph()
                let pieces = PageText.pieces(inside(element))
                let text = pieces.isEmpty ? [facts.name] : pieces
                blocks.append(Draft(kind: .heading(level: Int(facts.value) ?? 2), pieces: text, isAside: isAside))

            case "AXButton", "AXPopUpButton", "AXMenuButton", "AXCheckBox", "AXRadioButton", "AXTab":
                let name = facts.name.isEmpty ? PageText.pieces(inside(element)) : [facts.name]
                let isTab = facts.role == "AXTab" || facts.subrole == "AXTabButton"
                let kind = if isTab {
                    facts.isSelected || facts.value == "1" ? "Tab, selected" : "Tab"
                } else if facts.role == "AXCheckBox" {
                    "Checkbox"
                } else {
                    facts.role == "AXRadioButton" ? "Option" : "Button"
                }
                blocks.append(Draft(kind: .control(kind), pieces: name, isAside: isAside))

            case "AXRow":
                endParagraph()
                let cells = element.children().map { PageText.pieces(inside($0)) }
                blocks.append(Draft(kind: .text, pieces: Array(cells.filter { !$0.isEmpty }.joined(separator: [" | "])), isAside: isAside))

            // Rows hold the same cells again.
            case "AXColumn":
                break

            default:
                // Bold, code and the like are part of the sentence they are in.
                let isInline = facts.subrole.hasSuffix("StyleGroup") && facts.subrole != "AXPreformattedStyleGroup"
                if !isInline { endParagraph() }
                let wasAside = isAside
                isAside = isAside || PageText.asides.contains(facts.subrole)
                for child in element.children() { read(child) }
                if !isInline { endParagraph() }
                isAside = wasAside
            }
        }
    }

    private static let asides: Set<String> = [
        "AXLandmarkNavigation", "AXLandmarkBanner", "AXLandmarkContentInfo", "AXLandmarkSearch",
    ]

    /// The text of several blocks in a row, as one.
    private static func pieces(_ drafts: [Draft]) -> [String] {
        Array(drafts.filter { !$0.isControl }.map(\.pieces).joined(separator: [" "]))
    }

    /// Marks a link's text, leaving the spaces around it where they were.
    private static func bracketed(_ pieces: [String]) -> [String] {
        var pieces = pieces
        guard let first = pieces.firstIndex(where: { !tidy($0).isEmpty }),
              let last = pieces.lastIndex(where: { !tidy($0).isEmpty }) else { return pieces }
        let start = pieces[first].firstIndex { !$0.isWhitespace }!
        pieces[first].insert("[", at: start)
        let end = pieces[last].lastIndex { !$0.isWhitespace }!
        pieces[last].insert("]", at: pieces[last].index(after: end))
        return pieces
    }

    private static func joined(_ drafts: [Draft], keepsSpaces: Bool) -> [Block] {
        return drafts.compactMap { draft in
            let whole = draft.pieces.joined(separator: keepsSpaces ? "" : " ")
            // Pages only have line breaks in a text where they are shown, as in code.
            let text = whole.contains(where: \.isNewline)
                ? whole.trimmingCharacters(in: .newlines)
                : tidy(whole)
            guard text.unicodeScalars.contains(where: { $0.properties.isAlphabetic || $0.properties.numericType != nil || $0.properties.isEmojiPresentation })
            else { return nil }
            return Block(kind: draft.kind, text: text, isAside: draft.isAside)
        }
    }

    private static func withoutRepeats(_ blocks: [Block]) -> [Block] {
        var last = ""
        return blocks.filter { block in
            let text = block.text.lowercased().filter { $0 != "[" && $0 != "]" }
            defer { last = text }
            return text != last
        }
    }
}
