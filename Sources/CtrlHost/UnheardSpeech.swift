import Foundation

/// Something ctrl said that the user did not hear to its end.
struct UnheardSpeech: Equatable {
    var text: String
    /// Said by ctrl itself, such as a watch reporting something. The model has not seen it.
    var isAnnouncement: Bool
    var lastSentence: Int
    /// How much of it was played, from 0 up to 1.
    var heard: Double
    /// The user was talking, rather than telling ctrl to stop.
    var userSpoke: Bool

    /// Tells the model, in the brackets before the user's words.
    func note(isLastReply: Bool) -> String {
        let name = if isLastReply { "your last reply" } else { "\(isAnnouncement ? "the announcement" : "your reply") \"\(quote)\"" }
        guard heard > 0 else {
            return userSpoke
                ? "none of \(name) was played, because they were speaking" : "they stopped \(name) before any of it was played"
        }
        let percent = "about \(min(max(Int((heard * 100).rounded()), 1), 99))%"
        return userSpoke
            ? "they heard only \(percent) of \(name), because they started speaking"
            : "they stopped \(name) after hearing \(percent) of it"
    }

    /// The model can look up its own replies, but not an announcement.
    private var quote: String {
        let words = text.split(whereSeparator: \.isWhitespace)
        let quoted = isAnnouncement || words.count <= 10 ? words.joined(separator: " ") : words.prefix(8).joined(separator: " ") + "…"
        // `UserWords.words(inMessage:)` takes the first "): " for the end of the brackets.
        return quoted.replacing("): ", with: ") ")
    }
}
