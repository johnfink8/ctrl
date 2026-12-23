import AVFoundation
import CtrlCore
import Foundation

public struct TTSVoiceOption: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { identifier }
    public let identifier: String
    public let name: String
    public let language: String
    public let qualityRank: Int
    public let qualityLabel: String

    public var displayName: String {
        let lang = Locale.current.localizedString(forIdentifier: language) ?? language
        return qualityLabel.isEmpty ? "\(name) — \(lang)" : "\(name) (\(qualityLabel)) — \(lang)"
    }

    public init(identifier: String, name: String, language: String, qualityRank: Int, qualityLabel: String) {
        self.identifier = identifier
        self.name = name
        self.language = language
        self.qualityRank = qualityRank
        self.qualityLabel = qualityLabel
    }
}

/// Native macOS TTS engine supporting streaming sentence-by-sentence `AVSpeechSynthesizer`
/// (preferring installed Premium / Enhanced voices automatically) and optional OpenAI-compatible
/// `/v1/audio/speech` endpoints, with instant barge-in cancellation and echo-tail timestamps.
@MainActor
public final class SpeechSpeaker: NSObject {
    public private(set) var isSpeaking: Bool = false
    /// Monotonic uptime timestamp (`ProcessInfo.processInfo.systemUptime`) when speech last ended,
    /// used by Live VAD to ignore ~350 ms of acoustic speaker tail after speech finishes.
    public private(set) var lastSpeechEndedUptime: Double = 0
    public var onSpeakingStateChanged: ((Bool) -> Void)?

    private let synthesizer = AVSpeechSynthesizer()
    private var audioPlayer: AVAudioPlayer?
    private var activeServerTasks: [Task<Void, Never>] = []
    private var serverAudioQueue: [Data] = []
    private var pendingUtteranceCount: Int = 0
    private var generation: UInt64 = 0

    public override init() {
        super.init()
        synthesizer.delegate = self
    }

    /// Returns true while speaking OR within `cooldownSeconds` of finishing (prevents Live VAD echo triggers).
    public func isWithinEchoGuard(cooldownSeconds: Double = 0.35) -> Bool {
        if isSpeaking { return true }
        guard lastSpeechEndedUptime > 0 else { return false }
        return (ProcessInfo.processInfo.systemUptime - lastSpeechEndedUptime) < cooldownSeconds
    }

    /// Lists installed macOS speech voices sorted by quality (Premium → Enhanced → Default) and name.
    public static func availableAppleVoices(preferredLocaleIdentifier: String = "en_US") -> [TTSVoiceOption] {
        let preferredLang = preferredLocaleIdentifier
            .replacingOccurrences(of: "_", with: "-")
            .split(separator: "-")
            .first
            .map { String($0).lowercased() } ?? "en"

        let options: [TTSVoiceOption] = AVSpeechSynthesisVoice.speechVoices().compactMap { voice in
            // Skip novelty/sound-effect voices (`Albert`, `Bells`, `Boing`, etc.)
            if voice.voiceTraits.contains(.isNoveltyVoice) { return nil }
            let (rank, label): (Int, String)
            switch voice.quality {
            case .premium: (rank, label) = (3, "Premium")
            case .enhanced: (rank, label) = (2, "Enhanced")
            default: (rank, label) = (1, "")
            }
            return TTSVoiceOption(
                identifier: voice.identifier,
                name: voice.name,
                language: voice.language,
                qualityRank: rank,
                qualityLabel: label
            )
        }

        return options.sorted { a, b in
            let aMatches = a.language.lowercased().hasPrefix(preferredLang)
            let bMatches = b.language.lowercased().hasPrefix(preferredLang)
            if aMatches != bMatches { return aMatches }
            if a.qualityRank != b.qualityRank { return a.qualityRank > b.qualityRank }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    /// Picks the highest-quality installed voice for `localeIdentifier` when user selects "Auto".
    public static func bestInstalledAppleVoice(for localeIdentifier: String) -> AVSpeechSynthesisVoice? {
        let normalized = localeIdentifier.replacingOccurrences(of: "_", with: "-").lowercased()
        let langPrefix = normalized.split(separator: "-").first.map(String.init) ?? "en"
        let preferredNames = ["zoe", "ava", "evan", "nathan", "nicky", "siri", "stephanie", "daniel", "samantha"]

        let all = AVSpeechSynthesisVoice.speechVoices().filter { !$0.voiceTraits.contains(.isNoveltyVoice) }
        let matchingLang = all.filter { $0.language.lowercased().hasPrefix(langPrefix) }
        let pool = matchingLang.isEmpty ? all : matchingLang

        return pool.max { a, b in
            let qa = qualityScore(a.quality)
            let qb = qualityScore(b.quality)
            if qa != qb { return qa < qb }
            let exactA = a.language.lowercased() == normalized
            let exactB = b.language.lowercased() == normalized
            if exactA != exactB { return !exactA && exactB }
            let rankA = preferredNames.firstIndex(of: a.name.lowercased()) ?? Int.max
            let rankB = preferredNames.firstIndex(of: b.name.lowercased()) ?? Int.max
            if rankA != rankB { return rankA > rankB }
            return a.name > b.name
        } ?? AVSpeechSynthesisVoice(language: localeIdentifier.replacingOccurrences(of: "_", with: "-"))
    }

    private static func qualityScore(_ q: AVSpeechSynthesisVoiceQuality) -> Int {
        switch q {
        case .premium: return 3
        case .enhanced: return 2
        default: return 1
        }
    }

    /// Enqueues one clean spoken sentence using the active `CtrlConfig`.
    public func speakSentence(_ sentence: String, config: CtrlConfig) {
        let trimmed = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        switch config.ttsBackend {
        case .appleSystem:
            speakApple(trimmed, config: config)
        case .openAICompatible:
            speakViaServer(trimmed, config: config)
        }
    }

    /// Stops all active and queued speech immediately (barge-in on PTT, Esc, or new turn).
    public func stop() {
        generation &+= 1
        for task in activeServerTasks { task.cancel() }
        activeServerTasks.removeAll()
        serverAudioQueue.removeAll()
        if let player = audioPlayer {
            player.stop()
            audioPlayer = nil
        }
        pendingUtteranceCount = 0
        if synthesizer.isSpeaking || synthesizer.isPaused {
            synthesizer.stopSpeaking(at: .immediate)
        }
        if isSpeaking {
            lastSpeechEndedUptime = ProcessInfo.processInfo.systemUptime
            isSpeaking = false
            onSpeakingStateChanged?(false)
        }
    }

    // MARK: - Apple AVSpeechSynthesizer Backend

    private func speakApple(_ text: String, config: CtrlConfig) {
        let utterance = AVSpeechUtterance(string: text)
        if let explicitID = config.ttsVoiceIdentifier,
           let voice = AVSpeechSynthesisVoice(identifier: explicitID) {
            utterance.voice = voice
        } else {
            utterance.voice = Self.bestInstalledAppleVoice(for: config.sttLocaleIdentifier)
        }

        let multiplier = Float(min(max(config.ttsRate, 0.7), 1.5))
        let scaled = AVSpeechUtteranceDefaultSpeechRate * multiplier
        utterance.rate = min(max(scaled, AVSpeechUtteranceMinimumSpeechRate), AVSpeechUtteranceMaximumSpeechRate)
        utterance.postUtteranceDelay = 0.06

        pendingUtteranceCount += 1
        markSpeakingStarted()
        synthesizer.speak(utterance)
    }

    // MARK: - Optional OpenAI-Compatible `/v1/audio/speech` Backend

    private func speakViaServer(_ text: String, config: CtrlConfig) {
        let gen = generation
        let baseURL = config.ttsServerURL ?? config.serverBaseURL
        let endpoint = baseURL.appendingPathComponent("audio/speech")
        let model = config.ttsServerModel
        let voice = config.ttsServerVoice
        let speed = min(max(config.ttsRate, 0.5), 2.0)

        let task = Task { [weak self] in
            do {
                var req = URLRequest(url: endpoint, timeoutInterval: 20)
                req.httpMethod = "POST"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                let payload: [String: Any] = [
                    "model": model,
                    "voice": voice,
                    "input": text,
                    "speed": speed,
                    "response_format": "wav",
                ]
                req.httpBody = try JSONSerialization.data(withJSONObject: payload)
                let cfg = URLSessionConfiguration.ephemeral
                cfg.connectionProxyDictionary = [:]
                let session = URLSession(configuration: cfg)
                let (data, resp) = try await session.data(for: req)
                guard !Task.isCancelled else { return }
                guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode), !data.isEmpty else {
                    let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
                    CtrlLogger.shared.error("tts", "Server TTS failed with HTTP \(code) at \(endpoint.absoluteString)")
                    return
                }
                await MainActor.run { [weak self] in
                    guard let self, self.generation == gen else { return }
                    self.serverAudioQueue.append(data)
                    if self.audioPlayer == nil {
                        self.playNextServerAudio()
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                CtrlLogger.shared.error("tts", "Server TTS request error: \(error)")
            }
        }
        activeServerTasks.append(task)
    }

    private func playNextServerAudio() {
        guard !serverAudioQueue.isEmpty else {
            audioPlayer = nil
            markSpeakingFinishedIfIdle()
            return
        }
        let nextData = serverAudioQueue.removeFirst()
        do {
            let player = try AVAudioPlayer(data: nextData)
            player.delegate = self
            audioPlayer = player
            markSpeakingStarted()
            player.play()
        } catch {
            CtrlLogger.shared.error("tts", "AVAudioPlayer failed to decode server audio: \(error)")
            playNextServerAudio()
        }
    }

    private func markSpeakingStarted() {
        if !isSpeaking {
            isSpeaking = true
            onSpeakingStateChanged?(true)
        }
    }

    private func markSpeakingFinishedIfIdle() {
        if pendingUtteranceCount <= 0 && audioPlayer == nil && serverAudioQueue.isEmpty && !synthesizer.isSpeaking {
            pendingUtteranceCount = 0
            if isSpeaking {
                lastSpeechEndedUptime = ProcessInfo.processInfo.systemUptime
                isSpeaking = false
                onSpeakingStateChanged?(false)
            }
        }
    }
}

extension SpeechSpeaker: AVSpeechSynthesizerDelegate {
    nonisolated public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.pendingUtteranceCount = max(0, self.pendingUtteranceCount - 1)
            self.markSpeakingFinishedIfIdle()
        }
    }

    nonisolated public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.pendingUtteranceCount = max(0, self.pendingUtteranceCount - 1)
            self.markSpeakingFinishedIfIdle()
        }
    }
}

extension SpeechSpeaker: AVAudioPlayerDelegate {
    nonisolated public func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let finishedID = ObjectIdentifier(player)
        Task { @MainActor [weak self] in
            guard let self, let current = self.audioPlayer, ObjectIdentifier(current) == finishedID else { return }
            self.audioPlayer = nil
            self.playNextServerAudio()
        }
    }
}
