/// How a turn's user input arrived, so the Addressing Rubric distinguishes always-open live room mic
/// audio (which can contain background TV/chatter to ignore) from explicit Push-to-Talk or typed input.
public enum TurnInputSource: String, Codable, Equatable, Sendable {
    case liveVoice = "live-mic"
    case pushToTalk = "push-to-talk"
    case commandBar = "typed"
    /// Background `watch(wakeup="agent")` wakeup turn (never eligible for pending skill approval).
    case watch = "background-watch"
    /// Results of work that was still running when the turn that started it ended.
    case background = "background"

    /// Whether the turn's text is something the user said or typed, which can count as their consent.
    public var isUser: Bool {
        switch self {
        case .liveVoice, .pushToTalk, .commandBar: true
        case .watch, .background: false
        }
    }
}
