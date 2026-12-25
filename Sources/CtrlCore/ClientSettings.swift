import Foundation

/// The settings of the machine the user talks to: keys, microphone, dictation, and how replies are shown.
public struct ClientSettings: StoredSettings {
    public static let storageKey = "ctrl.client.settings.v1"

    public var sttBackend = STTBackendChoice.appleDictation
    /// Where dictation is transcribed, if not on the model's server.
    public var sttServerURL: URL?
    public var sttModelID = "whisper-1"
    /// Apple locale identifier for dictation, such as "en_US".
    public var sttLocaleIdentifier = "en_US"
    public var sttTimeoutSeconds: TimeInterval = 15
    public var pushToTalkTrigger = PushToTalkTrigger.controlKey
    /// How long a modifier must be held alone before ctrl starts to listen.
    public var modifierHoldThresholdMs = 180
    public var commandBarShortcut = "option+space"
    /// From before microphones were remembered by `microphoneDeviceUID`, which survives a restart.
    public var microphoneDeviceID: UInt32?
    /// `nil` for the system's default microphone.
    public var microphoneDeviceUID: String?
    public var liveVADEnabled = false
    /// From 0.1 to 1. Higher notices quieter speech.
    public var vadSensitivity = 0.5
    /// How long a pause ends a request in Live mode.
    public var vadSilenceMs = 800
    /// The `AVSpeechSynthesisVoice` for the macOS voices, or `nil` for the best one installed.
    public var ttsVoiceIdentifier: String?
    /// Whether spoken replies are also shown.
    public var showAnswerPanelWithTTS = true

    public init() {}

    public init(from decoder: Decoder) throws {
        self.init()
        let saved = try decoder.container(keyedBy: CodingKeys.self)
        try saved.read(.sttBackend, into: &sttBackend)
        try saved.read(.sttServerURL, into: &sttServerURL)
        try saved.read(.sttModelID, into: &sttModelID)
        try saved.read(.sttLocaleIdentifier, into: &sttLocaleIdentifier)
        try saved.read(.sttTimeoutSeconds, into: &sttTimeoutSeconds)
        try saved.read(.pushToTalkTrigger, into: &pushToTalkTrigger)
        try saved.read(.modifierHoldThresholdMs, into: &modifierHoldThresholdMs)
        try saved.read(.commandBarShortcut, into: &commandBarShortcut)
        try saved.read(.microphoneDeviceID, into: &microphoneDeviceID)
        try saved.read(.microphoneDeviceUID, into: &microphoneDeviceUID)
        try saved.read(.liveVADEnabled, into: &liveVADEnabled)
        try saved.read(.vadSensitivity, into: &vadSensitivity)
        try saved.read(.vadSilenceMs, into: &vadSilenceMs)
        try saved.read(.ttsVoiceIdentifier, into: &ttsVoiceIdentifier)
        try saved.read(.showAnswerPanelWithTTS, into: &showAnswerPanelWithTTS)
    }
}
