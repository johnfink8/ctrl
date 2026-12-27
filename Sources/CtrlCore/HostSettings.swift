import Foundation

/// The settings the core owns and stores. A client shows them and asks for changes.
public struct HostSettings: StoredSettings {
    public static let storageKey = "ctrl.core.settings.v1"

    public static let defaultExcludedBundleIDs: [String] = [
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.apple.keychainaccess",
        "com.apple.Passwords",
    ]

    /// Whether macOS starts the core when its user logs in.
    public var startsAtLogin = true
    public var apiProtocol = APIProtocol.openAICompatible
    public var serverBaseURL = Ctrl.defaultServerURL
    public var modelID = Ctrl.defaultModelID
    /// How long the conversation may get, in tokens. Nil: as long as the server says the model can read.
    public var contextLimit: Int?
    public var thinkingMode = ThinkingMode.on
    public var thinkingParameterStyle = ThinkingParameterStyle.auto
    public var coordinateSpace = CoordinateSpace.norm1000
    /// Bundle IDs of apps ctrl never reads or controls, such as password managers.
    public var excludedBundleIDs = HostSettings.defaultExcludedBundleIDs
    /// Model servers shrink big pictures themselves, so most get them at their real size. Where positions are pixels they would then be those
    /// of a picture ctrl doesn't have, so it sends one that is small enough to be left alone. Claude reads at most 2576 pixels, and refuses
    /// a conversation with more than 20 pictures if one of them is longer than 3000.
    public var longestPictureEdge: Int? {
        if coordinateSpace == .pixels { return 1280 }
        return apiProtocol == .anthropic ? 2576 : nil
    }
    public var jpegQuality = 0.78
    public var ttsEnabled = true
    public var ttsBackend = TTSBackendChoice.paradee
    /// A `BuiltInVoice` ID.
    public var ttsParadeeVoice = BuiltInVoice.heart.id
    /// Speed relative to normal, from 0.75 to 1.65.
    public var ttsRate = 1.20
    /// Where spoken replies are made, if not on the model's server.
    public var ttsServerURL: URL?
    public var ttsServerModel = "kokoro"
    public var ttsServerVoice = "af_heart"

    public init() {}

    public init(from decoder: Decoder) throws {
        self.init()
        let saved = try decoder.container(keyedBy: CodingKeys.self)
        try saved.read(.startsAtLogin, into: &startsAtLogin)
        try saved.read(.apiProtocol, into: &apiProtocol)
        try saved.read(.serverBaseURL, into: &serverBaseURL)
        try saved.read(.modelID, into: &modelID)
        try saved.read(.contextLimit, into: &contextLimit)
        try saved.read(.thinkingMode, into: &thinkingMode)
        try saved.read(.thinkingParameterStyle, into: &thinkingParameterStyle)
        try saved.read(.coordinateSpace, into: &coordinateSpace)
        try saved.read(.excludedBundleIDs, into: &excludedBundleIDs)
        try saved.read(.jpegQuality, into: &jpegQuality)
        try saved.read(.ttsEnabled, into: &ttsEnabled)
        try saved.read(.ttsBackend, into: &ttsBackend)
        try saved.read(.ttsParadeeVoice, into: &ttsParadeeVoice)
        try saved.read(.ttsRate, into: &ttsRate)
        try saved.read(.ttsServerURL, into: &ttsServerURL)
        try saved.read(.ttsServerModel, into: &ttsServerModel)
        try saved.read(.ttsServerVoice, into: &ttsServerVoice)
    }

    /// The model's server, if it can also be used for speech. Anthropic has no speech service.
    public var sharedSpeechURL: URL? { apiProtocol == .anthropic ? nil : serverBaseURL }
    /// Where spoken-reply requests go. `nil` when a server must be set.
    public var ttsBaseURL: URL? { ttsServerURL ?? sharedSpeechURL }
    public static let missingSpeechServer = "Anthropic has no speech service. Set a speech server URL in Settings."
}

/// The voices of the built-in speech engine.
public enum BuiltInVoice: String, CaseIterable, Identifiable, Sendable {
    case heart = "af_heart"
    case puck = "am_puck"

    public var id: String { rawValue }

    public var name: String {
        switch self {
        case .heart: "Heart"
        case .puck: "Puck"
        }
    }
}
