import Foundation

public enum Ctrl {
    /// Event tag placed in `kCGEventSourceUserData` on every synthetic CGEvent `ctrl` posts,
    /// so `UserInputTap` ignores our own input and never mistakes it for user takeover.
    public static let eventTag: Int64 = 0x05C7_D1C7
    public static let defaultServerURL = URL(string: "http://192.168.1.31:8080/v1")!
    public static let defaultModelID = "qwen4-35b-a3b"
}

public enum MouseButton: String, Codable, Equatable, Sendable {
    case left
    case right
    case middle
}

public enum CoordinateSpace: String, Codable, Equatable, Sendable {
    /// Normalized 0..1000 coordinates over the attached image (verified optimal for qwen4-35b-a3b).
    case norm1000
    /// Raw screenshot pixels.
    case pixels
}

public enum ThinkingMode: String, Codable, Equatable, Sendable {
    case off
    case escalate
    case on
}

/// Configurable Push-to-Talk trigger. Defaults to bare `Control` (`⌃`, our namesake),
/// with chord-safe modifier detection so normal shortcuts like `Ctrl+C` never misfire.
public enum PushToTalkTrigger: Codable, Equatable, Sendable {
    /// Hold either Control key alone (`⌃`).
    case controlKey
    /// Hold Left Control alone.
    case leftControl
    /// Hold Right Control alone.
    case rightControl
    /// Hold Right Option alone.
    case rightOption
    /// Hold Function/Globe key alone.
    case fnKey
    /// Custom modifier + key combo (e.g. `"option+space"`).
    case customCombo(String)
}

public enum STTBackendChoice: String, Codable, CaseIterable, Equatable, Sendable {
    case appleDictation = "apple_dictation"
    case sfnx = "sfnx"

    public var displayName: String {
        switch self {
        case .appleDictation: return "Apple On-Device (ANE)"
        case .sfnx: return "Inference Server (/v1/audio/transcriptions)"
        }
    }
}

public enum TTSBackendChoice: String, Codable, CaseIterable, Equatable, Sendable {
    case pocketTTS = "pocket_tts"
    case appleSystem = "apple_system"
    case openAICompatible = "openai_compatible"

    public var displayName: String {
        switch self {
        case .pocketTTS: return "Pocket TTS (Local Neural)"
        case .appleSystem: return "macOS Built-in Voices"
        case .openAICompatible: return "Local / LAN Server (/v1/audio/speech)"
        }
    }
}

public struct CtrlConfig: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 2

    public var schemaVersion: Int
    public var serverBaseURL: URL
    public var modelID: String
    public var thinkingMode: ThinkingMode
    public var coordinateSpace: CoordinateSpace
    public var sttBackend: STTBackendChoice
    public var sttModelID: String
    /// BCP-47 / Apple locale identifier for `DictationTranscriber` (e.g. `"en_US"`, `"es_ES"`, `"ja_JP"`).
    public var sttLocaleIdentifier: String
    public var pushToTalkTrigger: PushToTalkTrigger
    /// Hold duration (ms) before bare modifier PTT engages, preventing misfires on `Ctrl+C` etc.
    public var modifierHoldThresholdMs: Int
    public var commandBarShortcut: String
    /// Legacy volatile CoreAudio input device ID (kept for migration); prefer `microphoneDeviceUID`.
    public var microphoneDeviceID: UInt32?
    /// Persistent CoreAudio microphone device UID (`nil` means system default microphone).
    public var microphoneDeviceUID: String?
    public var liveVADEnabled: Bool
    /// Speech detection sensitivity in `0.1...1.0` (higher = triggers on quieter speech).
    public var vadSensitivity: Double
    /// Trailing silence duration (ms) after speech before hands-free Live mode dispatches.
    public var vadSilenceMs: Int
    public var pointerTolerance: PointerTolerance
    /// Bundle IDs where `ctrl` never captures AX/screen or posts input (e.g. password managers).
    public var excludedBundleIDs: [String]
    public var actionTimeoutSeconds: TimeInterval
    public var visionTimeoutSeconds: TimeInterval
    public var sttTimeoutSeconds: TimeInterval
    public var maxScreenshotEdge: Int
    public var jpegQuality: Double
    public var ttsEnabled: Bool
    public var ttsBackend: TTSBackendChoice
    /// Pocket TTS model variant (`english_18m_2026-10`, `english_7m_2026-10`, `english`, etc.).
    public var ttsPocketLanguage: String
    /// Pocket TTS built-in voice name (`mary`, `alba`, `jane`, `marius`, etc.).
    public var ttsPocketVoice: String
    /// Selected macOS `AVSpeechSynthesisVoice` identifier, or `nil` for auto best installed voice.
    public var ttsVoiceIdentifier: String?
    /// Relative speech rate multiplier (`0.75...1.65`, default `1.20`).
    public var ttsRate: Double
    /// Optional OpenAI-compatible `/v1/audio/speech` base URL (defaults to `serverBaseURL` when nil).
    public var ttsServerURL: URL?
    public var ttsServerModel: String
    public var ttsServerVoice: String
    /// When `ttsEnabled` is true, whether to also display the floating text panel alongside speech.
    public var showAnswerPanelWithTTS: Bool

    public static let defaultExcludedBundleIDs: [String] = [
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.apple.keychainaccess",
        "com.apple.Passwords",
    ]

    public init(
        schemaVersion: Int = CtrlConfig.currentSchemaVersion,
        serverBaseURL: URL = Ctrl.defaultServerURL,
        modelID: String = Ctrl.defaultModelID,
        thinkingMode: ThinkingMode = .on,
        coordinateSpace: CoordinateSpace = .norm1000,
        sttBackend: STTBackendChoice = .appleDictation,
        sttModelID: String = "whisper-1",
        sttLocaleIdentifier: String = "en_US",
        pushToTalkTrigger: PushToTalkTrigger = .controlKey,
        modifierHoldThresholdMs: Int = 180,
        commandBarShortcut: String = "option+space",
        microphoneDeviceID: UInt32? = nil,
        microphoneDeviceUID: String? = nil,
        liveVADEnabled: Bool = false,
        vadSensitivity: Double = 0.5,
        vadSilenceMs: Int = 800,
        pointerTolerance: PointerTolerance = .standard,
        excludedBundleIDs: [String] = CtrlConfig.defaultExcludedBundleIDs,
        actionTimeoutSeconds: TimeInterval = 15,
        visionTimeoutSeconds: TimeInterval = 60,
        sttTimeoutSeconds: TimeInterval = 15,
        maxScreenshotEdge: Int = 1280,
        jpegQuality: Double = 0.78,
        ttsEnabled: Bool = true,
        ttsBackend: TTSBackendChoice = .pocketTTS,
        ttsPocketLanguage: String = "english_18m_2026-10",
        ttsPocketVoice: String = "mary",
        ttsVoiceIdentifier: String? = nil,
        ttsRate: Double = 1.20,
        ttsServerURL: URL? = nil,
        ttsServerModel: String = "kokoro",
        ttsServerVoice: String = "af_heart",
        showAnswerPanelWithTTS: Bool = true
    ) {
        self.schemaVersion = schemaVersion
        self.serverBaseURL = serverBaseURL
        self.modelID = modelID
        self.thinkingMode = thinkingMode
        self.coordinateSpace = coordinateSpace
        self.sttBackend = sttBackend
        self.sttModelID = sttModelID
        self.sttLocaleIdentifier = sttLocaleIdentifier
        self.pushToTalkTrigger = pushToTalkTrigger
        self.modifierHoldThresholdMs = modifierHoldThresholdMs
        self.commandBarShortcut = commandBarShortcut
        self.microphoneDeviceID = microphoneDeviceID
        self.microphoneDeviceUID = microphoneDeviceUID
        self.liveVADEnabled = liveVADEnabled
        self.vadSensitivity = vadSensitivity
        self.vadSilenceMs = vadSilenceMs
        self.pointerTolerance = pointerTolerance
        self.excludedBundleIDs = excludedBundleIDs
        self.actionTimeoutSeconds = actionTimeoutSeconds
        self.visionTimeoutSeconds = visionTimeoutSeconds
        self.sttTimeoutSeconds = sttTimeoutSeconds
        self.maxScreenshotEdge = maxScreenshotEdge
        self.jpegQuality = jpegQuality
        self.ttsEnabled = ttsEnabled
        self.ttsBackend = ttsBackend
        self.ttsPocketLanguage = ttsPocketLanguage
        self.ttsPocketVoice = ttsPocketVoice
        self.ttsVoiceIdentifier = ttsVoiceIdentifier
        self.ttsRate = ttsRate
        self.ttsServerURL = ttsServerURL
        self.ttsServerModel = ttsServerModel
        self.ttsServerVoice = ttsServerVoice
        self.showAnswerPanelWithTTS = showAnswerPanelWithTTS
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion, serverBaseURL, modelID, thinkingMode, coordinateSpace
        case sttBackend, sttModelID, sttLocaleIdentifier
        case pushToTalkTrigger, modifierHoldThresholdMs, commandBarShortcut, microphoneDeviceID, microphoneDeviceUID
        case liveVADEnabled, vadSensitivity, vadSilenceMs
        case pointerTolerance, excludedBundleIDs
        case actionTimeoutSeconds, visionTimeoutSeconds, sttTimeoutSeconds
        case maxScreenshotEdge, jpegQuality
        case ttsEnabled, ttsBackend, ttsPocketLanguage, ttsPocketVoice, ttsVoiceIdentifier, ttsRate
        case ttsServerURL, ttsServerModel, ttsServerVoice, showAnswerPanelWithTTS
    }

    /// Forward/backward-compatible decoding: adding new fields preserves all previously saved settings.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = CtrlConfig()
        self.schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? d.schemaVersion
        self.serverBaseURL = try c.decodeIfPresent(URL.self, forKey: .serverBaseURL) ?? d.serverBaseURL
        self.modelID = try c.decodeIfPresent(String.self, forKey: .modelID) ?? d.modelID
        self.thinkingMode = try c.decodeIfPresent(ThinkingMode.self, forKey: .thinkingMode) ?? d.thinkingMode
        self.coordinateSpace = try c.decodeIfPresent(CoordinateSpace.self, forKey: .coordinateSpace) ?? d.coordinateSpace
        self.sttBackend = try c.decodeIfPresent(STTBackendChoice.self, forKey: .sttBackend) ?? d.sttBackend
        self.sttModelID = try c.decodeIfPresent(String.self, forKey: .sttModelID) ?? d.sttModelID
        self.sttLocaleIdentifier = try c.decodeIfPresent(String.self, forKey: .sttLocaleIdentifier) ?? d.sttLocaleIdentifier
        self.pushToTalkTrigger = try c.decodeIfPresent(PushToTalkTrigger.self, forKey: .pushToTalkTrigger) ?? d.pushToTalkTrigger
        self.modifierHoldThresholdMs = try c.decodeIfPresent(Int.self, forKey: .modifierHoldThresholdMs) ?? d.modifierHoldThresholdMs
        self.commandBarShortcut = try c.decodeIfPresent(String.self, forKey: .commandBarShortcut) ?? d.commandBarShortcut
        self.microphoneDeviceID = try c.decodeIfPresent(UInt32.self, forKey: .microphoneDeviceID)
        self.microphoneDeviceUID = try c.decodeIfPresent(String.self, forKey: .microphoneDeviceUID)
        self.liveVADEnabled = try c.decodeIfPresent(Bool.self, forKey: .liveVADEnabled) ?? d.liveVADEnabled
        self.vadSensitivity = try c.decodeIfPresent(Double.self, forKey: .vadSensitivity) ?? d.vadSensitivity
        self.vadSilenceMs = try c.decodeIfPresent(Int.self, forKey: .vadSilenceMs) ?? d.vadSilenceMs
        self.pointerTolerance = try c.decodeIfPresent(PointerTolerance.self, forKey: .pointerTolerance) ?? d.pointerTolerance
        self.excludedBundleIDs = try c.decodeIfPresent([String].self, forKey: .excludedBundleIDs) ?? d.excludedBundleIDs
        self.actionTimeoutSeconds = try c.decodeIfPresent(TimeInterval.self, forKey: .actionTimeoutSeconds) ?? d.actionTimeoutSeconds
        self.visionTimeoutSeconds = try c.decodeIfPresent(TimeInterval.self, forKey: .visionTimeoutSeconds) ?? d.visionTimeoutSeconds
        self.sttTimeoutSeconds = try c.decodeIfPresent(TimeInterval.self, forKey: .sttTimeoutSeconds) ?? d.sttTimeoutSeconds
        self.maxScreenshotEdge = try c.decodeIfPresent(Int.self, forKey: .maxScreenshotEdge) ?? d.maxScreenshotEdge
        self.jpegQuality = try c.decodeIfPresent(Double.self, forKey: .jpegQuality) ?? d.jpegQuality
        self.ttsEnabled = try c.decodeIfPresent(Bool.self, forKey: .ttsEnabled) ?? d.ttsEnabled
        self.ttsBackend = try c.decodeIfPresent(TTSBackendChoice.self, forKey: .ttsBackend) ?? d.ttsBackend
        self.ttsPocketLanguage = try c.decodeIfPresent(String.self, forKey: .ttsPocketLanguage) ?? d.ttsPocketLanguage
        self.ttsPocketVoice = try c.decodeIfPresent(String.self, forKey: .ttsPocketVoice) ?? d.ttsPocketVoice
        self.ttsVoiceIdentifier = try c.decodeIfPresent(String.self, forKey: .ttsVoiceIdentifier)
        self.ttsRate = try c.decodeIfPresent(Double.self, forKey: .ttsRate) ?? d.ttsRate
        self.ttsServerURL = try c.decodeIfPresent(URL.self, forKey: .ttsServerURL)
        self.ttsServerModel = try c.decodeIfPresent(String.self, forKey: .ttsServerModel) ?? d.ttsServerModel
        self.ttsServerVoice = try c.decodeIfPresent(String.self, forKey: .ttsServerVoice) ?? d.ttsServerVoice
        self.showAnswerPanelWithTTS = try c.decodeIfPresent(Bool.self, forKey: .showAnswerPanelWithTTS) ?? d.showAnswerPanelWithTTS
    }
}

/// One element listed in an AX table snapshot. Pure value type decoupled from macOS AXUIElement.
public struct AXElementInfo: Codable, Equatable, Sendable {
    public var role: String
    public var title: String?
    public var label: String?
    public var placeholder: String?
    public var id: String?
    public var value: String?
    public var x: Int
    public var y: Int
    public var w: Int
    public var h: Int
    /// 1-based element handle `#N` in the numbered table.
    public var n: Int?
    /// `false` when disabled; omitted (`nil`) when enabled to save prompt tokens.
    public var enabled: Bool?
    /// AX help text (tooltip).
    public var help: String?
    /// Nearest named non-window ancestor when this element has no name of its own.
    public var ancestor: String?
    /// Title and static text of the sheet/dialog/alert containing this element.
    public var dialog: String?
    /// Open transient container (`menu`, `popover`, `sheet`, `dialog`), listed first.
    public var layer: String?

    public init(
        role: String,
        title: String? = nil,
        label: String? = nil,
        placeholder: String? = nil,
        id: String? = nil,
        value: String? = nil,
        x: Int,
        y: Int,
        w: Int,
        h: Int,
        n: Int? = nil,
        enabled: Bool? = nil,
        help: String? = nil,
        ancestor: String? = nil,
        dialog: String? = nil,
        layer: String? = nil
    ) {
        self.role = role
        self.title = title
        self.label = label
        self.placeholder = placeholder
        self.id = id
        self.value = value
        self.x = x
        self.y = y
        self.w = w
        self.h = h
        self.n = n
        self.enabled = enabled
        self.help = help
        self.ancestor = ancestor
        self.dialog = dialog
        self.layer = layer
    }

    /// Best human-readable display name for this element.
    public var displayName: String {
        [title, label, placeholder, help, value, ancestor, id]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? ""
    }
}
