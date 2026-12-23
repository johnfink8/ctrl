import Foundation

/// Tier 0 deterministic local instant command (0 ms, zero LLM roundtrip).
/// Exact-match only so compound utterances ("scroll down and click Submit") always route to Tier 1 LLM.
public enum Tier0Action: Equatable, Sendable {
    case cancel
    /// Responsive viewport-relative page scroll (`direction`: `+1` down, `-1` up; `fraction`: e.g. `0.85`; `pages`: repeat count).
    case scrollPage(direction: Int, fraction: Double = 0.85, pages: Int = 1)
    case keyChord(String)
}

public enum Tier0Matcher {
    private static let stopCoreWords: Set<String> = ["stop", "cancel", "abort", "quiet", "hush"]
    private static let stopFillerWords: Set<String> = [
        "ok", "okay", "hey", "ctrl", "control", "stop", "cancel", "abort",
        "quiet", "hush", "be", "shut", "up", "talking", "speaking",
        "there", "it", "now", "please", "wait", "hold", "on", "never", "mind", "nevermind",
    ]

    public static func match(_ rawInput: String) -> Tier0Action? {
        // Strip ALL punctuation (including internal commas from Apple dictation like "OK, stop.")
        // and collapse whitespace so spoken interrupts match reliably.
        let words = rawInput
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        guard !words.isEmpty else { return nil }
        let normalized = words.joined(separator: " ")

        switch normalized {
        case "stop", "cancel", "abort", "never mind", "nevermind",
             "quiet", "be quiet", "shut up", "stop talking", "stop speaking", "hush",
             "stop it", "stop there", "ok stop", "okay stop", "ok stop there", "okay stop there":
            return .cancel
        case "scroll down", "page down":
            return .scrollPage(direction: 1, fraction: 0.85, pages: 1)
        case "scroll up", "page up":
            return .scrollPage(direction: -1, fraction: 0.85, pages: 1)
        case "scroll all the way down", "scroll to bottom", "scroll to the bottom", "go to bottom":
            return .scrollPage(direction: 1, fraction: 1.0, pages: 12)
        case "scroll all the way up", "scroll to top", "scroll to the top", "go to top":
            return .scrollPage(direction: -1, fraction: 1.0, pages: 12)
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
            // Catch repeated / conversational spoken interrupts ("stop, stop", "ok, stop stop there", "please stop it")
            // without matching real commands that contain action words ("stop scrolling", "open stop").
            if words.count <= 6,
               words.contains(where: { stopCoreWords.contains($0) }),
               words.allSatisfy({ stopFillerWords.contains($0) }) {
                return .cancel
            }
            return nil
        }
    }
}

/// Local voice-control commands handled inside `CtrlApp` without touching the LLM or logging.
/// Supports both `"ctrl"` and its spoken pronunciation `"control"` (as well as `"c t r l"`).
public enum LiveVoiceCommand: Equatable, Sendable {
    case pause
    case resume
    case stopLive
    case dismissHUD

    public static func match(_ rawInput: String) -> LiveVoiceCommand? {
        let normalized = rawInput
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")

        switch normalized {
        case "pause control", "pause ctrl", "pause c t r l",
             "pause listening", "pause live listening", "pause live mode":
            return .pause
        case "resume control", "resume ctrl", "resume c t r l",
             "resume listening", "resume live listening", "resume live mode",
             "unpause control", "unpause ctrl", "unpause listening", "unpause":
            return .resume
        case "mute control", "mute ctrl", "mute c t r l",
             "stop listening", "stop live listening", "stop live mode",
             "turn off live listening", "turn off live mode", "disable live mode",
             "go quiet":
            return .stopLive
        case "dismiss control", "dismiss ctrl", "dismiss c t r l",
             "hide control", "hide ctrl", "hide c t r l",
             "clear control", "clear ctrl", "clear c t r l",
             "close control", "close ctrl", "close c t r l":
            return .dismissHUD
        default:
            return nil
        }
    }
}
