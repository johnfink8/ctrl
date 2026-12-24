import Foundation

public enum Ctrl {
    /// Event tag placed in `kCGEventSourceUserData` on every synthetic CGEvent `ctrl` posts,
    /// so `UserInputTap` ignores our own input and never mistakes it for user takeover.
    public static let eventTag: Int64 = 0x05C7_D1C7
    public static let defaultServerURL = URL(string: "http://localhost:8080/v1")!
    public static let defaultModelID = ""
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

/// Wire protocol used for chat/vision inference and model discovery.
public enum APIProtocol: String, Codable, CaseIterable, Equatable, Sendable {
    case openAICompatible = "openai_compatible"
    case anthropic = "anthropic"

    public var displayName: String {
        switch self {
        case .openAICompatible: return "OpenAI-Compatible (/v1/chat/completions)"
        case .anthropic: return "Anthropic Messages (/v1/messages)"
        }
    }
}

/// Controls whether non-standard `chat_template_kwargs: { enable_thinking: Bool }` is sent
/// in Chat Completions requests.
public enum ThinkingParameterStyle: String, Codable, CaseIterable, Equatable, Sendable {
    /// Send `chat_template_kwargs` only for local/LAN servers; omit for remote/cloud endpoints.
    case auto = "auto"
    /// Strict OpenAI Chat Completions schema (never sends `chat_template_kwargs`).
    case standard = "standard"
    /// Always send `chat_template_kwargs: { enable_thinking: Bool }` (vLLM, SGLang, llama.cpp, sfnx).
    case chatTemplateKwargs = "chat_template_kwargs"

    public var displayName: String {
        switch self {
        case .auto: return "Auto (Local/LAN only)"
        case .standard: return "Standard OpenAI (Omit)"
        case .chatTemplateKwargs: return "chat_template_kwargs (vLLM / llama.cpp)"
        }
    }

    public func shouldSendChatTemplateKwargs(for baseURL: URL) -> Bool {
        switch self {
        case .auto: return APIEndpointAuth.isLocalOrLANHost(baseURL)
        case .standard: return false
        case .chatTemplateKwargs: return true
        }
    }
}

/// Quick-fill endpoint presets for Settings → Server. Selecting a preset populates the Base URL
/// and parameter style without locking the user out of custom URLs or models.
public struct APIProviderPreset: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let baseURL: URL
    public let apiProtocol: APIProtocol
    public let thinkingParameterStyle: ThinkingParameterStyle
    public let requiresAPIKey: Bool
    public let suggestedModelPlaceholder: String

    public init(
        id: String,
        name: String,
        baseURL: URL,
        apiProtocol: APIProtocol = .openAICompatible,
        thinkingParameterStyle: ThinkingParameterStyle,
        requiresAPIKey: Bool,
        suggestedModelPlaceholder: String
    ) {
        self.id = id
        self.name = name
        self.baseURL = baseURL
        self.apiProtocol = apiProtocol
        self.thinkingParameterStyle = thinkingParameterStyle
        self.requiresAPIKey = requiresAPIKey
        self.suggestedModelPlaceholder = suggestedModelPlaceholder
    }

    /// The provider served from the same place as `url`, if it is a known one.
    public static func matching(_ url: URL) -> APIProviderPreset? {
        all.first { APIEndpointAuth.sameOrigin($0.baseURL, url) }
    }

    public static let all: [APIProviderPreset] = [
        APIProviderPreset(
            id: "local",
            name: "Local OpenAI-Compatible (localhost:8080)",
            baseURL: URL(string: "http://localhost:8080/v1")!,
            apiProtocol: .openAICompatible,
            thinkingParameterStyle: .auto,
            requiresAPIKey: false,
            suggestedModelPlaceholder: "local model ID"
        ),
        APIProviderPreset(
            id: "ollama",
            name: "Ollama (localhost:11434)",
            baseURL: URL(string: "http://localhost:11434/v1")!,
            apiProtocol: .openAICompatible,
            thinkingParameterStyle: .standard,
            requiresAPIKey: false,
            suggestedModelPlaceholder: "qwen2.5vl:7b"
        ),
        APIProviderPreset(
            id: "lmstudio",
            name: "LM Studio (localhost:1234)",
            baseURL: URL(string: "http://localhost:1234/v1")!,
            apiProtocol: .openAICompatible,
            thinkingParameterStyle: .standard,
            requiresAPIKey: false,
            suggestedModelPlaceholder: "loaded model ID"
        ),
        APIProviderPreset(
            id: "openai",
            name: "OpenAI",
            baseURL: URL(string: "https://api.openai.com/v1")!,
            apiProtocol: .openAICompatible,
            thinkingParameterStyle: .standard,
            requiresAPIKey: true,
            suggestedModelPlaceholder: "gpt-6-luna"
        ),
        APIProviderPreset(
            id: "anthropic",
            name: "Anthropic (Claude)",
            baseURL: URL(string: "https://api.anthropic.com/v1")!,
            apiProtocol: .anthropic,
            thinkingParameterStyle: .standard,
            requiresAPIKey: true,
            suggestedModelPlaceholder: "claude-sonnet-4-6"
        ),
        APIProviderPreset(
            id: "openrouter",
            name: "OpenRouter",
            baseURL: URL(string: "https://openrouter.ai/api/v1")!,
            apiProtocol: .openAICompatible,
            thinkingParameterStyle: .standard,
            requiresAPIKey: true,
            suggestedModelPlaceholder: "anthropic/claude-sonnet-4"
        ),
        APIProviderPreset(
            id: "gemini",
            name: "Google Gemini (OpenAI-Compatible)",
            baseURL: URL(string: "https://generativelanguage.googleapis.com/v1beta/openai")!,
            apiProtocol: .openAICompatible,
            thinkingParameterStyle: .standard,
            requiresAPIKey: true,
            suggestedModelPlaceholder: "gemini-2.5-flash"
        ),
    ]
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
    case openAICompatible = "openai_compatible"

    /// Backward-compatible alias for older code referencing `.sfnx`.
    public static let sfnx: STTBackendChoice = .openAICompatible

    public var displayName: String {
        switch self {
        case .appleDictation: return "Apple On-Device (ANE)"
        case .openAICompatible: return "OpenAI-Compatible Server (/v1/audio/transcriptions)"
        }
    }

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        switch raw {
        case "apple_dictation":
            self = .appleDictation
        case "openai_compatible", "sfnx":
            self = .openAICompatible
        default:
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Unknown STTBackendChoice value '\(raw)'"
                )
            )
        }
    }
}

public enum TTSBackendChoice: String, Codable, CaseIterable, Equatable, Sendable {
    case paradee
    case appleSystem = "apple_system"
    case openAICompatible = "openai_compatible"

    public var displayName: String {
        switch self {
        case .paradee: return "Paradee (Built In)"
        case .appleSystem: return "macOS Built-in Voices"
        case .openAICompatible: return "OpenAI-Compatible Server (/v1/audio/speech)"
        }
    }

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        // Settings saved with "pocket_tts", a voice ctrl no longer has, move to the built-in voice.
        guard let choice = raw == "pocket_tts" ? .paradee : TTSBackendChoice(rawValue: raw) else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Unknown TTSBackendChoice value '\(raw)'"
                )
            )
        }
        self = choice
    }
}

public struct CtrlConfig: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 2

    public var schemaVersion: Int
    public var apiProtocol: APIProtocol
    public var serverBaseURL: URL
    public var modelID: String
    public var thinkingMode: ThinkingMode
    public var thinkingParameterStyle: ThinkingParameterStyle
    public var coordinateSpace: CoordinateSpace
    public var sttBackend: STTBackendChoice
    /// Optional OpenAI-compatible `/v1/audio/transcriptions` base URL (defaults to `serverBaseURL` when nil).
    public var sttServerURL: URL?
    public var sttModelID: String
    /// BCP-47 / Apple locale identifier for `DictationTranscriber` (e.g. `"en_US"`, `"es_ES"`, `"ja_JP"`).
    public var sttLocaleIdentifier: String
    public var pushToTalkTrigger: PushToTalkTrigger
    /// Hold duration (ms) before bare modifier PTT engages, preventing misfires on `Ctrl+C` etc.
    public var modifierHoldThresholdMs: Int
    public var commandBarShortcut: String
    /// Use the paired core on another machine instead of running one in the app.
    public var usesRemoteCore: Bool
    /// Legacy volatile CoreAudio input device ID (kept for migration); prefer `microphoneDeviceUID`.
    public var microphoneDeviceID: UInt32?
    /// Persistent CoreAudio microphone device UID (`nil` means system default microphone).
    public var microphoneDeviceUID: String?
    public var liveVADEnabled: Bool
    /// Speech detection sensitivity in `0.1...1.0` (higher = triggers on quieter speech).
    public var vadSensitivity: Double
    /// Trailing silence duration (ms) after speech before hands-free Live mode dispatches.
    public var vadSilenceMs: Int
    /// Bundle IDs where `ctrl` never captures AX/screen or posts input (e.g. password managers).
    public var excludedBundleIDs: [String]
    public var actionTimeoutSeconds: TimeInterval
    public var visionTimeoutSeconds: TimeInterval
    public var sttTimeoutSeconds: TimeInterval
    public var maxScreenshotEdge: Int
    public var jpegQuality: Double
    public var ttsEnabled: Bool
    public var ttsBackend: TTSBackendChoice
    /// Paradee voice ID (`af_heart` or `am_puck`).
    public var ttsParadeeVoice: String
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

    /// Where dictation requests go. `nil` when a server must be set, because Anthropic has no speech service to share.
    public var sttBaseURL: URL? { sttServerURL ?? (apiProtocol == .anthropic ? nil : serverBaseURL) }
    /// Where spoken-reply requests go, under the same rule as `sttBaseURL`.
    public var ttsBaseURL: URL? { ttsServerURL ?? (apiProtocol == .anthropic ? nil : serverBaseURL) }
    public static let missingSpeechServer = "Anthropic has no speech service. Set a speech server URL in Settings."

    public static let defaultExcludedBundleIDs: [String] = [
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.apple.keychainaccess",
        "com.apple.Passwords",
    ]

    public init(
        schemaVersion: Int = CtrlConfig.currentSchemaVersion,
        apiProtocol: APIProtocol = .openAICompatible,
        serverBaseURL: URL = Ctrl.defaultServerURL,
        modelID: String = Ctrl.defaultModelID,
        thinkingMode: ThinkingMode = .on,
        thinkingParameterStyle: ThinkingParameterStyle = .auto,
        coordinateSpace: CoordinateSpace = .norm1000,
        sttBackend: STTBackendChoice = .appleDictation,
        sttServerURL: URL? = nil,
        sttModelID: String = "whisper-1",
        sttLocaleIdentifier: String = "en_US",
        pushToTalkTrigger: PushToTalkTrigger = .controlKey,
        modifierHoldThresholdMs: Int = 180,
        commandBarShortcut: String = "option+space",
        usesRemoteCore: Bool = false,
        microphoneDeviceID: UInt32? = nil,
        microphoneDeviceUID: String? = nil,
        liveVADEnabled: Bool = false,
        vadSensitivity: Double = 0.5,
        vadSilenceMs: Int = 800,
        excludedBundleIDs: [String] = CtrlConfig.defaultExcludedBundleIDs,
        actionTimeoutSeconds: TimeInterval = 15,
        visionTimeoutSeconds: TimeInterval = 60,
        sttTimeoutSeconds: TimeInterval = 15,
        maxScreenshotEdge: Int = 1280,
        jpegQuality: Double = 0.78,
        ttsEnabled: Bool = true,
        ttsBackend: TTSBackendChoice = .paradee,
        ttsParadeeVoice: String = "af_heart",
        ttsVoiceIdentifier: String? = nil,
        ttsRate: Double = 1.20,
        ttsServerURL: URL? = nil,
        ttsServerModel: String = "kokoro",
        ttsServerVoice: String = "af_heart",
        showAnswerPanelWithTTS: Bool = true
    ) {
        self.schemaVersion = schemaVersion
        self.apiProtocol = apiProtocol
        self.serverBaseURL = serverBaseURL
        self.modelID = modelID
        self.thinkingMode = thinkingMode
        self.thinkingParameterStyle = thinkingParameterStyle
        self.coordinateSpace = coordinateSpace
        self.sttBackend = sttBackend
        self.sttServerURL = sttServerURL
        self.sttModelID = sttModelID
        self.sttLocaleIdentifier = sttLocaleIdentifier
        self.pushToTalkTrigger = pushToTalkTrigger
        self.modifierHoldThresholdMs = modifierHoldThresholdMs
        self.commandBarShortcut = commandBarShortcut
        self.usesRemoteCore = usesRemoteCore
        self.microphoneDeviceID = microphoneDeviceID
        self.microphoneDeviceUID = microphoneDeviceUID
        self.liveVADEnabled = liveVADEnabled
        self.vadSensitivity = vadSensitivity
        self.vadSilenceMs = vadSilenceMs
        self.excludedBundleIDs = excludedBundleIDs
        self.actionTimeoutSeconds = actionTimeoutSeconds
        self.visionTimeoutSeconds = visionTimeoutSeconds
        self.sttTimeoutSeconds = sttTimeoutSeconds
        self.maxScreenshotEdge = maxScreenshotEdge
        self.jpegQuality = jpegQuality
        self.ttsEnabled = ttsEnabled
        self.ttsBackend = ttsBackend
        self.ttsParadeeVoice = ttsParadeeVoice
        self.ttsVoiceIdentifier = ttsVoiceIdentifier
        self.ttsRate = ttsRate
        self.ttsServerURL = ttsServerURL
        self.ttsServerModel = ttsServerModel
        self.ttsServerVoice = ttsServerVoice
        self.showAnswerPanelWithTTS = showAnswerPanelWithTTS
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion, apiProtocol, serverBaseURL, modelID, thinkingMode, thinkingParameterStyle, coordinateSpace
        case sttBackend, sttServerURL, sttModelID, sttLocaleIdentifier
        case pushToTalkTrigger, modifierHoldThresholdMs, commandBarShortcut, microphoneDeviceID, microphoneDeviceUID
        case usesRemoteCore
        case liveVADEnabled, vadSensitivity, vadSilenceMs
        case excludedBundleIDs
        case actionTimeoutSeconds, visionTimeoutSeconds, sttTimeoutSeconds
        case maxScreenshotEdge, jpegQuality
        case ttsEnabled, ttsBackend, ttsParadeeVoice, ttsVoiceIdentifier, ttsRate
        case ttsServerURL, ttsServerModel, ttsServerVoice, showAnswerPanelWithTTS
    }

    /// Forward/backward-compatible decoding: adding new fields preserves all previously saved settings.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = CtrlConfig()
        self.schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? d.schemaVersion
        self.apiProtocol = try c.decodeIfPresent(APIProtocol.self, forKey: .apiProtocol) ?? d.apiProtocol
        self.serverBaseURL = try c.decodeIfPresent(URL.self, forKey: .serverBaseURL) ?? d.serverBaseURL
        self.modelID = try c.decodeIfPresent(String.self, forKey: .modelID) ?? d.modelID
        self.thinkingMode = try c.decodeIfPresent(ThinkingMode.self, forKey: .thinkingMode) ?? d.thinkingMode
        self.thinkingParameterStyle = try c.decodeIfPresent(ThinkingParameterStyle.self, forKey: .thinkingParameterStyle) ?? d.thinkingParameterStyle
        self.coordinateSpace = try c.decodeIfPresent(CoordinateSpace.self, forKey: .coordinateSpace) ?? d.coordinateSpace
        self.sttBackend = try c.decodeIfPresent(STTBackendChoice.self, forKey: .sttBackend) ?? d.sttBackend
        self.sttServerURL = try c.decodeIfPresent(URL.self, forKey: .sttServerURL)
        self.sttModelID = try c.decodeIfPresent(String.self, forKey: .sttModelID) ?? d.sttModelID
        self.sttLocaleIdentifier = try c.decodeIfPresent(String.self, forKey: .sttLocaleIdentifier) ?? d.sttLocaleIdentifier
        self.pushToTalkTrigger = try c.decodeIfPresent(PushToTalkTrigger.self, forKey: .pushToTalkTrigger) ?? d.pushToTalkTrigger
        self.modifierHoldThresholdMs = try c.decodeIfPresent(Int.self, forKey: .modifierHoldThresholdMs) ?? d.modifierHoldThresholdMs
        self.commandBarShortcut = try c.decodeIfPresent(String.self, forKey: .commandBarShortcut) ?? d.commandBarShortcut
        self.usesRemoteCore = try c.decodeIfPresent(Bool.self, forKey: .usesRemoteCore) ?? d.usesRemoteCore
        self.microphoneDeviceID = try c.decodeIfPresent(UInt32.self, forKey: .microphoneDeviceID)
        self.microphoneDeviceUID = try c.decodeIfPresent(String.self, forKey: .microphoneDeviceUID)
        self.liveVADEnabled = try c.decodeIfPresent(Bool.self, forKey: .liveVADEnabled) ?? d.liveVADEnabled
        self.vadSensitivity = try c.decodeIfPresent(Double.self, forKey: .vadSensitivity) ?? d.vadSensitivity
        self.vadSilenceMs = try c.decodeIfPresent(Int.self, forKey: .vadSilenceMs) ?? d.vadSilenceMs
        self.excludedBundleIDs = try c.decodeIfPresent([String].self, forKey: .excludedBundleIDs) ?? d.excludedBundleIDs
        self.actionTimeoutSeconds = try c.decodeIfPresent(TimeInterval.self, forKey: .actionTimeoutSeconds) ?? d.actionTimeoutSeconds
        self.visionTimeoutSeconds = try c.decodeIfPresent(TimeInterval.self, forKey: .visionTimeoutSeconds) ?? d.visionTimeoutSeconds
        self.sttTimeoutSeconds = try c.decodeIfPresent(TimeInterval.self, forKey: .sttTimeoutSeconds) ?? d.sttTimeoutSeconds
        self.maxScreenshotEdge = try c.decodeIfPresent(Int.self, forKey: .maxScreenshotEdge) ?? d.maxScreenshotEdge
        self.jpegQuality = try c.decodeIfPresent(Double.self, forKey: .jpegQuality) ?? d.jpegQuality
        self.ttsEnabled = try c.decodeIfPresent(Bool.self, forKey: .ttsEnabled) ?? d.ttsEnabled
        self.ttsBackend = try c.decodeIfPresent(TTSBackendChoice.self, forKey: .ttsBackend) ?? d.ttsBackend
        self.ttsParadeeVoice = try c.decodeIfPresent(String.self, forKey: .ttsParadeeVoice) ?? d.ttsParadeeVoice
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
