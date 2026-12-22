import Foundation

/// Tier 0 deterministic local instant command (0 ms, zero LLM roundtrip).
/// Exact-match only so compound utterances ("scroll down and click Submit") always route to Tier 1 LLM.
public enum Tier0Action: Equatable, Sendable {
    case cancel
    case scroll(dyPx: Int)
    case keyChord(String)
}

public enum Tier0Matcher {
    public static func match(_ rawInput: String) -> Tier0Action? {
        let normalized = rawInput
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")

        switch normalized {
        case "stop", "cancel", "abort", "never mind", "nevermind":
            return .cancel
        case "scroll down":
            return .scroll(dyPx: 280)
        case "scroll up":
            return .scroll(dyPx: -280)
        case "page down":
            return .keyChord("pagedown")
        case "page up":
            return .keyChord("pageup")
        case "next tab":
            return .keyChord("control+tab")
        case "previous tab", "prev tab", "last tab":
            return .keyChord("control+shift+tab")
        case "go back", "back":
            return .keyChord("cmd+[")
        case "go forward", "forward":
            return .keyChord("cmd+]")
        case "mute", "unmute", "toggle mute":
            return .keyChord("mute")
        case "volume up":
            return .keyChord("volumeup")
        case "volume down":
            return .keyChord("volumedown")
        default:
            return nil
        }
    }
}
