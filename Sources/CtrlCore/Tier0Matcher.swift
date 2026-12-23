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

/// Deterministic session-control actions invocable both from the voice/wake layer and the `pause` tool.
public enum SessionControlAction: String, Codable, Equatable, Sendable {
    case pauseListening = "pause_listening"
    case interrupt = "interrupt"
    case stopListening = "stop_listening"
}

/// Local voice-control commands handled inside `CtrlApp` without touching the LLM or logging.
/// Supports both `"ctrl"` and its spoken pronunciation `"control"` (as well as `"c t r l"` and
/// common Apple Dictation phonetic near-misses like `"paw control"`, `"paw patrol"`, `"pour control"`).
public enum LiveVoiceCommand: Equatable, Sendable {
    case pause
    case resume
    case stopLive
    case dismissHUD

    private static let edgeWrappers: Set<String> = [
        "hey", "ok", "okay", "yo", "um", "uh", "uhh", "please", "now", "ctrl",
    ]
    private static let leadingOnlyWrappers: Set<String> = [
        "hey", "ok", "okay", "yo", "um", "uh", "uhh", "please",
    ]
    private static let trailingOnlyWrappers: Set<String> = [
        "please", "now",
    ]

    private static let exactControlTargets: Set<String> = [
        "control", "ctrl", "controller",
    ]
    private static let fuzzyControlTargets: Set<String> = [
        "control", "ctrl", "controller", "patrol", "petrol", "console",
    ]
    private static let exactPauseVerbs: Set<String> = [
        "pause", "paused", "pausing",
    ]
    private static let fuzzyPauseVerbs: Set<String> = [
        "pause", "paused", "pausing", "paw", "paws", "pour", "pours", "pore",
        "paul", "pauls", "pauze", "paus", "pos", "poz",
    ]
    private static let resumeVerbs: Set<String> = [
        "resume", "resumed", "resuming", "unpause", "unpaused", "presume", "rezume",
    ]
    private static let muteVerbs: Set<String> = [
        "mute", "muted", "muting", "silence",
    ]
    private static let dismissVerbs: Set<String> = [
        "dismiss", "hide", "clear", "close",
    ]

    /// High-confidence partial match safe to fire BEFORE end-of-speech (e.g. while a turn is running).
    /// Excludes `"paw patrol"` so a background TV sentence starting with `"Paw Patrol..."` waits for EOS.
    public static func matchImmediatePartial(_ rawInput: String) -> LiveVoiceCommand? {
        let words = normalizedWords(rawInput)
        guard !words.isEmpty, words.count <= 4 else { return nil }
        let normalized = words.joined(separator: " ")

        switch normalized {
        case "pause control", "pause ctrl", "pause listening", "pause live listening", "pause live mode",
             "paw control", "paws control", "pour control", "control pause", "ctrl pause":
            return .pause
        case "resume control", "resume ctrl", "resume listening", "resume live listening", "resume live mode",
             "unpause control", "unpause ctrl", "unpause listening", "control resume", "ctrl resume":
            return .resume
        case "mute control", "mute ctrl", "stop listening", "stop live listening", "stop live mode",
             "turn off live listening", "turn off live mode", "disable live mode":
            return .stopLive
        default:
            return nil
        }
    }

    public static func match(_ rawInput: String) -> LiveVoiceCommand? {
        let words = normalizedWords(rawInput)
        guard !words.isEmpty, words.count <= 5 else { return nil }
        let normalized = words.joined(separator: " ")

        switch normalized {
        case "pause control", "pause ctrl",
             "pause listening", "pause live listening", "pause live mode",
             "pause yourself", "pause mic", "pause the mic", "pause microphone":
            return .pause
        case "resume control", "resume ctrl",
             "resume listening", "resume live listening", "resume live mode",
             "unpause control", "unpause ctrl", "unpause listening", "unpause":
            return .resume
        case "mute control", "mute ctrl",
             "stop listening", "stop live listening", "stop live mode",
             "turn off live listening", "turn off live mode", "disable live mode",
             "go quiet":
            return .stopLive
        case "dismiss control", "dismiss ctrl",
             "hide control", "hide ctrl",
             "clear control", "clear ctrl",
             "close control", "close ctrl":
            return .dismissHUD
        default:
            break
        }

        // Two-word fuzzy voice command matching in either `(verb, target)` or `(target, verb)` order.
        // Strictly requires 2 core words (after stripping leading/trailing wrappers like "hey"/"please")
        // so longer sentences ("paw patrol is on a roll", "pause the video") never false-trigger.
        guard words.count == 2 else { return nil }
        let a = words[0]
        let b = words[1]

        if (isPauseVerb(a) && isControlTarget(b)) || (isControlTarget(a) && isPauseVerb(b)) {
            return .pause
        }
        if (isResumeVerb(a) && isControlTarget(b)) || (isControlTarget(a) && isResumeVerb(b)) {
            return .resume
        }
        if (isMuteVerb(a) && isControlTarget(b)) || (isControlTarget(a) && isMuteVerb(b)) {
            return .stopLive
        }
        if (isDismissVerb(a) && isControlTarget(b)) || (isControlTarget(a) && isDismissVerb(b)) {
            return .dismissHUD
        }
        return nil
    }

    private static func normalizedWords(_ rawInput: String) -> [String] {
        var words = rawInput
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        guard !words.isEmpty else { return [] }

        // Collapse spelled-out "c t r l" into "ctrl".
        var collapsed: [String] = []
        var i = 0
        while i < words.count {
            if i + 3 < words.count && words[i] == "c" && words[i + 1] == "t" && words[i + 2] == "r" && words[i + 3] == "l" {
                collapsed.append("ctrl")
                i += 4
            } else {
                collapsed.append(words[i])
                i += 1
            }
        }
        words = collapsed

        while words.count > 1, let first = words.first, leadingOnlyWrappers.contains(first) {
            words.removeFirst()
        }
        while words.count > 1, let last = words.last, trailingOnlyWrappers.contains(last) {
            words.removeLast()
        }
        return words
    }

    private static func isControlTarget(_ w: String) -> Bool {
        if fuzzyControlTargets.contains(w) { return true }
        return w.count >= 6 && levenshtein(w, "control") <= 1
    }

    private static func isPauseVerb(_ w: String) -> Bool {
        if fuzzyPauseVerbs.contains(w) { return true }
        return w.hasPrefix("p") && w.count >= 4 && levenshtein(w, "pause") <= 1
    }

    private static func isResumeVerb(_ w: String) -> Bool {
        if resumeVerbs.contains(w) { return true }
        return w.count >= 5 && levenshtein(w, "resume") <= 1
    }

    private static func isMuteVerb(_ w: String) -> Bool {
        muteVerbs.contains(w)
    }

    private static func isDismissVerb(_ w: String) -> Bool {
        dismissVerbs.contains(w)
    }

    private static func levenshtein(_ lhs: String, _ rhs: String) -> Int {
        let a = Array(lhs), b = Array(rhs)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        var curr = Array(repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            curr[0] = i
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                curr[j] = min(prev[j] + 1, min(curr[j - 1] + 1, prev[j - 1] + cost))
            }
            prev = curr
        }
        return prev[b.count]
    }
}
