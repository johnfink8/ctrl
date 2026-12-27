import Foundation

/// Something the user said or typed, with what the model should know about the moment they did.
public struct UserWords: Equatable, Sendable {
    public var text: String
    public var source: TurnInputSource
    public var said: Date
    /// What was going on, such as "while you were still working on the request before".
    public var circumstance: String?
    /// What the user had not heard of ctrl's speech, such as "none of your last reply was played, because they were speaking".
    public var unheard: String?

    public init(_ text: String, source: TurnInputSource = .commandBar, said: Date = Date(), circumstance: String? = nil) {
        self.text = text
        self.source = source
        self.said = said
        self.circumstance = circumstance
    }

    /// Words younger than this are simply what the user is saying now.
    private static let recentSeconds = 10.0

    /// These words as a line of the conversation, which mentions only what is out of the ordinary.
    public func line(startingTurnFrom turnSource: TurnInputSource, now: Date) -> String {
        line([
            source == turnSource ? nil : source.rawValue,
            now.timeIntervalSince(said) < Self.recentSeconds ? nil : age(at: now),
            circumstance,
            unheard,
        ])
    }

    /// These words as a line among the steps of a running turn.
    public func lineDuringTurn(now: Date) -> String { line([source.rawValue, age(at: now), circumstance, unheard]) }

    private func line(_ notes: [String?]) -> String {
        let notes = notes.compactMap { $0 }
        return notes.isEmpty ? "User: \(text)" : "User (\(notes.joined(separator: ", "))): \(text)"
    }

    private func age(at now: Date) -> String {
        let seconds = Int(max(0, now.timeIntervalSince(said)).rounded())
        return seconds < 120 ? "\(seconds)s ago" : "\(seconds / 60) min ago"
    }

    /// The user's own words in a message made of `line`s, whatever came before them. Nil if it has none.
    public static func words(inMessage message: String) -> String? {
        let start = #/(?:^|\n\n)User(?: \([^\n]*?\))?: /#
        guard let last = message.matches(of: start).last else { return nil }
        return message[last.range.lowerBound...]
            .replacing(#/(?:^|\n)User(?: \([^\n]*?\))?: /#, with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension [UserWords] {
    public var text: String { map(\.text).joined(separator: " ") }

    /// Anything the user did on purpose outranks what the room's microphone picked up.
    public var source: TurnInputSource { last { $0.source != .liveVoice }?.source ?? .liveVoice }
}
