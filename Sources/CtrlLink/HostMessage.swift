import CtrlCore
import Foundation

/// Everything the core tells the client.
public enum HostMessage: Codable, Equatable, Sendable {
    case state(HostState)
    /// The core changed its own settings, for example by picking the only model a server has.
    case settings(HostSettings)
    /// Words dictation should expect.
    case vocabulary([String])
    case memory(MemoryUpdate)

    case turnStarted(status: String)
    case turnProgress(TurnProgress)
    case turnEnded(TurnOutcome)
    /// A request was added to the task already running.
    case contextAdded(String)
    case notice(Notice)
    /// A short message for the status pill.
    case flash(StatusFlash)

    /// Sentences to expect audio for, outside an answer or notice.
    case speak([SpokenLine])
    case speechAudio(id: Int, SpeechAudio)
    /// Go silent and ignore audio for sentences up to `through`. Answered by `speechEnded`, unless that was already sent.
    case stopSpeaking(through: Int)
    /// The agent used its `pause` tool.
    case sessionControl(SessionControlAction)

    case reply(id: UUID, HostReply)
}

extension HostMessage {
    /// The user would miss this if the connection dropped, so the core keeps it for when a client is back.
    /// Everything else is either sent again on connecting or only matters at that moment.
    public var isWorthKeeping: Bool {
        switch self {
        case .turnEnded(.answered), .turnEnded(.failed), .notice: true
        default: false
        }
    }

    /// The same message without speech, which cannot be played later.
    public var silent: HostMessage {
        switch self {
        case .turnEnded(.answered(var answer)):
            answer.speech = nil
            return .turnEnded(.answered(answer))
        case .notice(var notice):
            notice.speech = nil
            return .notice(notice)
        default:
            return self
        }
    }
}

/// What the client shows about the core. Sent whole whenever any of it changes.
public struct HostState: Codable, Equatable, Sendable {
    public var connection: ServerConnectionState = .connecting
    public var connectionText = "Connecting…"
    public var isCheckingServer = false
    public var modelIDs: [String] = []
    /// How much the model can read, in tokens, if its server says so.
    public var contextWindow: Int?
    /// How long the conversation is now, in tokens. Zero until the model has read it.
    public var conversationTokens = 0
    public var hasInferenceKey = false
    public var hasSpeechKey = false
    public var keyError: String?
    public var isTurnRunning = false
    /// Requests waiting behind the running task, as one line. Empty when there are none.
    public var queuedPreview = ""
    public var watches: [WatchInfo] = []
    public var voiceStatus: String?
    public var hasAccessibility = false
    public var hasScreenRecording = false
    /// Why macOS does not start the core at login, or still does, against the setting.
    public var loginItemProblem: String?

    public init() {}
}

public enum ServerConnectionState: String, Codable, Equatable, Sendable {
    case connecting
    case ready
    case warning
    case error
}

public enum TurnProgress: Codable, Equatable, Sendable {
    case thinking(String)
    case acting(String)
}

public enum TurnOutcome: Codable, Equatable, Sendable {
    case answered(Answer)
    /// Room noise that was not meant for ctrl.
    case ignored
    /// A simple command, such as "scroll down", done without the model.
    case instant(String)
    case cancelled(Cancellation)
    case failed(String)
}

public struct Answer: Codable, Equatable, Sendable {
    public var id: UUID
    public var prompt: String
    public var printText: String
    public var speakText: String
    public var fullText: String
    /// The sentences being spoken, or nil when this answer is not being spoken.
    public var speech: [SpokenLine]?

    public init(id: UUID, prompt: String, printText: String, speakText: String, fullText: String, speech: [SpokenLine]?) {
        self.id = id
        self.prompt = prompt
        self.printText = printText
        self.speakText = speakText
        self.fullText = fullText
        self.speech = speech
    }
}

public enum Cancellation: String, Codable, Equatable, Sendable {
    case stopped
    case listeningPaused
    case listeningStopped
}

/// Something the core has to say without being asked.
public struct Notice: Codable, Equatable, Sendable {
    public var id: UUID
    public var title: String
    public var text: String
    public var speech: [SpokenLine]?
    /// Show the panel even when the user has it turned off for spoken replies.
    public var alwaysShow: Bool

    public init(id: UUID = UUID(), title: String, text: String, speech: [SpokenLine]? = nil, alwaysShow: Bool = false) {
        self.id = id
        self.title = title
        self.text = text
        self.speech = speech
        self.alwaysShow = alwaysShow
    }
}

public struct StatusFlash: Codable, Equatable, Sendable {
    public var text: String
    public var isError: Bool
    /// How long to show it, or nil to leave it up.
    public var seconds: Double?

    public init(_ text: String, isError: Bool = false, seconds: Double?) {
        self.text = text
        self.isError = isError
        self.seconds = seconds
    }
}

/// One sentence of speech. IDs only ever go up, so "everything through 12" is clear to both sides however late it arrives.
public struct SpokenLine: Codable, Equatable, Sendable {
    public var id: Int
    public var text: String

    public init(id: Int, text: String) {
        self.id = id
        self.text = text
    }
}

public enum SpeechAudio: Codable, Equatable, Sendable {
    /// A finished WAV file, and how fast to play it.
    case clip(wav: Data, rate: Float)
    /// Say it with the client's own system voice.
    case deviceVoice
    case failed(String)
}

public enum MemoryUpdate: Codable, Equatable, Sendable {
    case profile(String)
    case skills(SkillsReport)
    case hotwords([HotwordRecord])
    case rules([AppRuleRecord])
    case traces([TraceRecord])
    /// The newest journal entries, or those that match the search.
    case journal([JournalEntry])
    /// The core machine's apps, projects and displays, as the agent sees them.
    case inventory(String)
}

public struct SkillsReport: Codable, Equatable, Sendable {
    public var active: [SkillMetadata]
    public var diagnostics: [String]

    public init(active: [SkillMetadata] = [], diagnostics: [String] = []) {
        self.active = active
        self.diagnostics = diagnostics
    }
}
