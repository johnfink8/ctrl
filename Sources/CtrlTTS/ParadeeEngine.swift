import CtrlCore
import FluidAudio
import Foundation

public struct ParadeeEngineError: LocalizedError {
    let reason: String
    public var errorDescription: String? { reason }
}

/// Speaks with Paradee-8M, a small voice model that runs on the CPU inside ctrl.
public actor ParadeeEngine: SpeechEngine {
    private struct Loaded: Sendable {
        let paradee: ParadeeManager
        let pronouncer: EnglishPronouncer
    }

    private let locateFiles: @Sendable () throws -> SpeechFiles
    private var loading: Task<Loaded, Error>?

    public init(locateFiles: @escaping @Sendable () throws -> SpeechFiles = { try SpeechFiles.bundled() }) {
        self.locateFiles = locateFiles
    }

    public func prepare() async throws {
        _ = try await loaded()
    }

    public func unload() async {
        loading?.cancel()
        loading = nil
    }

    public func synthesize(_ text: String, config: HostSettings) async throws -> Data {
        guard let voice = BuiltInVoice(rawValue: config.ttsParadeeVoice) else {
            throw ParadeeEngineError(reason: "Unknown Paradee voice \"\(config.ttsParadeeVoice)\"")
        }
        let engine = try await loaded()
        let spoken = try await engine.pronouncer.pronounce(text)
        let silent = spoken.words.filter(\.isSilent)
        if !silent.isEmpty {
            let list = silent.map(\.text).joined(separator: " ")
            // Text mostly in another language is shown instead of being read with most of it missing.
            guard silent.count * 2 <= spoken.words.count(where: \.hasLettersOrDigits) else {
                throw ParadeeEngineError(reason: "No pronunciation for: \(list)")
            }
            CtrlLogger.shared.warn("tts", "No pronunciation for: \(list)")
        }
        let samples = try await engine.paradee.synthesize(phonemes: spoken.phonemes, voice: voice.paradee)
        return WAV.encode(samples, gain: voice.gain)
    }

    private func loaded() async throws -> Loaded {
        if let loading { return try await loading.value }
        let task = Task { [locateFiles] in
            let files = try locateFiles()
            let paradee = ParadeeManager(directory: files.directory)
            // No voices are listed because an English one makes FluidAudio load its own English dictionaries,
            // and download them if absent. ctrl supplies phonemes itself.
            try await paradee.initialize(voices: [])
            let loaded = Loaded(paradee: paradee, pronouncer: try EnglishPronouncer(files: files))
            // The first sentence after loading takes about twice as long as later ones.
            _ = try await paradee.synthesize(phonemes: try await loaded.pronouncer.pronounce("Ready.").phonemes)
            return loaded
        }
        loading = task
        do {
            return try await task.value
        } catch {
            if loading == task { loading = nil }
            throw error
        }
    }
}

private extension BuiltInVoice {
    /// Only American voices: the British ones need British dictionaries, which ctrl does not ship.
    var paradee: ParadeeVoice {
        switch self {
        case .heart: .afHeart
        case .puck: .amPuck
        }
    }

    /// Brings the voice, which Paradee speaks quietly, up to the level of ctrl's other backends without clipping.
    var gain: Float {
        switch self {
        case .heart: 2.1
        case .puck: 1.4
        }
    }
}
