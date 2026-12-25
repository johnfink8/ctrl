import Foundation

/// A voice that runs inside ctrl and turns one sentence into audio.
public protocol SpeechEngine: Sendable {
    /// Loads everything needed to speak. Safe to call again once loaded.
    func prepare() async throws

    /// Frees what `prepare()` loaded. The next `prepare()` or `synthesize` loads it again.
    func unload() async

    /// Returns one sentence as a complete WAV file at normal speed, using this engine's own settings from `config`.
    func synthesize(_ text: String, config: HostSettings) async throws -> Data
}
