import Foundation

public enum Ctrl {
    /// Event tag placed in `kCGEventSourceUserData` on every synthetic CGEvent `ctrl` posts,
    /// so our own input is never mistaken for the user's.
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
