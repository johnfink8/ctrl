/// How a turn's user input arrived, so the Addressing Rubric distinguishes always-open live room mic
/// audio (which can contain background TV/chatter to ignore) from explicit Push-to-Talk or typed input.
public enum TurnInputSource: String, Codable, Equatable, Sendable {
    case liveVoice = "live-mic"
    case pushToTalk = "push-to-talk"
    case commandBar = "typed"
    /// Background `watch(wakeup="agent")` wakeup turn (never eligible for pending skill approval).
    case watch = "background-watch"
}
