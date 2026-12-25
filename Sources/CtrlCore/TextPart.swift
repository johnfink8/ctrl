/// A piece of a text that is too long to hand over at once, and where the next piece starts.
public struct TextPart: Equatable, Sendable {
    /// About 5,000 tokens.
    public static let size = 20_000

    public let text: String
    public let offset: Int
    /// The offset of the next piece. Nil if this one reaches the end.
    public let next: Int?
    public let total: Int

    /// Ends with a whole line if it can.
    public init(of whole: String, from offset: Int = 0, size: Int = size) {
        let start = max(0, offset)
        self.offset = start
        total = whole.count
        let rest = whole.dropFirst(start)
        guard total - start > size else {
            text = String(rest)
            next = nil
            return
        }
        var part = rest.prefix(size)
        if let lineEnd = part.lastIndex(of: "\n"), part.distance(from: part.startIndex, to: lineEnd) >= size / 2 {
            part = part[...lineEnd]
        }
        text = String(part)
        next = start + part.count
    }

    /// How the model gets the rest.
    public var note: String? { note(call: "make the same call") }

    /// - Parameter call: What to do for the next piece, if that is another call than the one that gave this one.
    public func note(call: String) -> String? {
        next.map { "Characters \(offset) to \($0) of \(total). For the next part, \(call) with offset=\($0)." }
    }
}
