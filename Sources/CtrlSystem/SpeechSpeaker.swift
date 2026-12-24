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

/// Native macOS TTS engine supporting:
/// 1. Voices that run inside ctrl (`SpeechEngine`, such as Paradee),
/// 2. Built-in macOS `AVSpeechSynthesizer` (Premium / Enhanced voices),
/// 3. Optional OpenAI-compatible `/v1/audio/speech` server.
///
/// Uses a strict FIFO synthesis queue + pipelined `AVAudioPlayer` (with pitch-preserving `enableRate`)
/// so streamed sentences play in exact order with zero gaps, instant barge-in, and echo-tail gating.
@MainActor
public final class SpeechSpeaker: NSObject {
    public private(set) var isSpeaking: Bool = false
    /// Monotonic uptime timestamp (`ProcessInfo.processInfo.systemUptime`) when speech last ended,
    /// used by Live VAD to ignore brief acoustic speaker tail after speech finishes.
    public private(set) var lastSpeechEndedUptime: Double = 0
    public private(set) var backendStatus: String?
    public var onSpeakingStateChanged: ((Bool) -> Void)?
    public var onStatusChanged: ((String?) -> Void)?
    /// Called when TTS synthesis or playback fails for a non-cancelled utterance so callers can display the text instead of dropping it silently.
    public var onSpeechFailed: ((_ text: String, _ reason: String) -> Void)?

    /// Optional VPIO-coupled playback engine (e.g. `MicStreamer`) so TTS audio routes through the
    /// same `AVAudioEngine` as the microphone for hardware Acoustic Echo Cancellation during barge-in.
    public var playIntegratedWAV: ((Data, Float, @escaping @Sendable () -> Void) -> Bool)?
    public var stopIntegratedPlayback: (() -> Void)?
    public var integratedPlaybackRMS: (() -> Double)?

    /// True ONLY when the active audio is playing through the VPIO-integrated `AVAudioEngine`
    /// (false for Apple `AVSpeechSynthesizer` and standalone `AVAudioPlayer` fallback).
    public var isPlayingIntegratedVPIO: Bool { playingIntegrated }

    /// True while any utterance is queued, synthesizing, or actively playing.
    public var hasPendingSpeech: Bool {
        !pendingRequests.isEmpty || synthesizingInFlight || !audioQueue.isEmpty ||
            audioPlayer != nil || playingIntegrated || pendingAppleUtterances > 0 || synthesizer.isSpeaking
    }

    /// Current playback RMS amplitude (`0...1`) used as an additional reference for barge-in detection.
    public var currentOutputRMS: Double {
        if playingIntegrated {
            return integratedPlaybackRMS?() ?? 0
        }
        return 0
    }

    /// Optional resolver returning the Bearer API key for `.openAICompatible` `/v1/audio/speech` requests.
    public var resolveOpenAITTSAPIKey: ((CtrlConfig) -> String?)?

    private let synthesizer = AVSpeechSynthesizer()
    private var audioPlayer: AVAudioPlayer?
    private var playingIntegrated: Bool = false
    private var synthesizingInFlight: Bool = false
    private var audioQueue: [(data: Data, rate: Float, text: String)] = []
    private var pendingRequests: [(gen: UInt64, text: String, config: CtrlConfig)] = []
    private var workerTask: Task<Void, Never>?
    private var pendingAppleUtterances: Int = 0
    private var generation: UInt64 = 0

    private let engines: [TTSBackendChoice: any SpeechEngine]
    private var preparing: (backend: TTSBackendChoice, task: Task<Void, Never>)?

    private let lanSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [:]
        cfg.timeoutIntervalForRequest = 20
        return URLSession(configuration: cfg)
    }()

    private let remoteSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 20
        return URLSession(configuration: cfg)
    }()

    /// - Parameter engines: The in-process voice for each backend that has one.
    public init(engines: [TTSBackendChoice: any SpeechEngine] = [:]) {
        self.engines = engines
        super.init()
        synthesizer.delegate = self
    }

    /// Returns true while speaking OR within `cooldownSeconds` of finishing (prevents Live VAD echo triggers).
    public func isWithinEchoGuard(cooldownSeconds: Double = 0.35) -> Bool {
        if isSpeaking { return true }
        guard lastSpeechEndedUptime > 0 else { return false }
        return (ProcessInfo.processInfo.systemUptime - lastSpeechEndedUptime) < cooldownSeconds
    }

    // MARK: - In-Process Engine Lifecycle

    /// Loads the selected in-process voice in the background so the first reply speaks immediately, and unloads it
    /// when speech is off or another backend is selected.
    public func prepareBackend(for config: CtrlConfig) {
        let wanted = config.ttsEnabled ? config.ttsBackend : nil
        if let preparing, preparing.backend == wanted { return }
        if let preparing, let engine = engines[preparing.backend] {
            preparing.task.cancel()
            Task { await engine.unload() }
        }
        preparing = nil
        guard let wanted, let engine = engines[wanted] else {
            setStatus(nil)
            return
        }
        setStatus("Loading voice…")
        let task = Task { [weak self] in
            let failure: (any Error)?
            do {
                try await engine.prepare()
                failure = nil
            } catch {
                failure = error
            }
            guard let self, !Task.isCancelled else { return }
            if let failure {
                CtrlLogger.shared.error("tts", "Could not load \(wanted.displayName): \(failure.localizedDescription)")
                self.preparing = nil
                self.setStatus("Could not load voice: \(failure.localizedDescription)")
            } else {
                self.setStatus("Ready")
            }
        }
        preparing = (wanted, task)
    }

    // MARK: - Voice Discovery (macOS Built-in)

    /// Lists installed macOS speech voices sorted by quality (Premium → Enhanced → Default) and name.
    public static func availableAppleVoices(preferredLocaleIdentifier: String = "en_US") -> [TTSVoiceOption] {
        let preferredLang = preferredLocaleIdentifier
            .replacingOccurrences(of: "_", with: "-")
            .split(separator: "-")
            .first
            .map { String($0).lowercased() } ?? "en"

        let options: [TTSVoiceOption] = AVSpeechSynthesisVoice.speechVoices().compactMap { voice in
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

    /// Picks the highest-quality installed macOS voice for `localeIdentifier` when user selects "Auto".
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

    // MARK: - Enqueue & Barge-In Stop

    /// Enqueues one clean spoken sentence in strict FIFO order using the active `CtrlConfig`.
    public func speakSentence(_ sentence: String, config: CtrlConfig) {
        let trimmed = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        switch config.ttsBackend {
        case .appleSystem:
            speakApple(trimmed, config: config)
        case .paradee:
            // An emoji or bullet split off from its sentence has nothing to say.
            guard trimmed.contains(where: { $0.isLetter || $0.isNumber }) else { return }
            if preparing == nil { prepareBackend(for: config) }
            enqueue(trimmed, config: config)
        case .openAICompatible:
            enqueue(trimmed, config: config)
        }
    }

    private func enqueue(_ text: String, config: CtrlConfig) {
        pendingRequests.append((generation, text, config))
        markSpeakingStarted()
        startWorkerIfNeeded()
    }

    /// Continues with the next sentence when an audio device change cut off the one playing through the mic engine.
    public func integratedPlaybackInterrupted() {
        guard playingIntegrated else { return }
        CtrlLogger.shared.warn("tts", "Audio device changed while speaking; the rest of that sentence was not heard")
        playingIntegrated = false
        playNextQueuedAudio()
    }

    /// Stops all active and queued speech immediately (barge-in on user speech, PTT, Esc, or new turn).
    /// Pass `skipEchoCooldown: true` on active voice barge-in so Live VAD captures the interrupting utterance immediately.
    public func stop(skipEchoCooldown: Bool = false) {
        generation &+= 1
        workerTask?.cancel()
        workerTask = nil
        synthesizingInFlight = false
        pendingRequests.removeAll()
        audioQueue.removeAll()
        if playingIntegrated {
            playingIntegrated = false
            stopIntegratedPlayback?()
        }
        if let player = audioPlayer {
            player.stop()
            audioPlayer = nil
        }
        pendingAppleUtterances = 0
        if synthesizer.isSpeaking || synthesizer.isPaused {
            synthesizer.stopSpeaking(at: .immediate)
        }
        if isSpeaking {
            lastSpeechEndedUptime = skipEchoCooldown ? 0 : ProcessInfo.processInfo.systemUptime
            isSpeaking = false
            onSpeakingStateChanged?(false)
        } else if skipEchoCooldown {
            lastSpeechEndedUptime = 0
        }
    }

    // MARK: - Serial FIFO Synthesis Worker (In-Process Engines & OpenAI-Compatible)

    private enum SynthOutcome {
        case audio(Data)
        case failed(String)
    }

    private func startWorkerIfNeeded() {
        guard workerTask == nil else { return }
        workerTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, !self.pendingRequests.isEmpty else { break }
                let req = self.pendingRequests.removeFirst()
                guard req.gen == self.generation else { continue }

                self.synthesizingInFlight = true
                let synthResult: SynthOutcome
                let playbackRate: Float
                switch req.config.ttsBackend {
                case .paradee:
                    synthResult = await self.synthesizeInProcess(text: req.text, config: req.config)
                    playbackRate = Float(min(max(req.config.ttsRate, 0.75), 1.65))
                case .openAICompatible:
                    synthResult = await self.fetchOpenAITTS(text: req.text, config: req.config)
                    playbackRate = 1.0 // server handles `speed` natively
                case .appleSystem:
                    synthResult = .failed("unexpected apple backend in worker")
                    playbackRate = 1.0
                }
                // `stop()` cancelled this worker and may have started another, whose state must be left alone.
                guard !Task.isCancelled else { return }
                self.synthesizingInFlight = false
                guard req.gen == self.generation else { continue }
                switch synthResult {
                case .audio(let data):
                    self.audioQueue.append((data, playbackRate, req.text))
                    if self.audioPlayer == nil && !self.playingIntegrated {
                        self.playNextQueuedAudio()
                    }
                case .failed(let reason):
                    CtrlLogger.shared.error("tts", "Speech synthesis failed: \(reason)")
                    self.onSpeechFailed?(req.text, reason)
                    self.markSpeakingFinishedIfIdle()
                }
            }
            if let self, !Task.isCancelled {
                self.synthesizingInFlight = false
                self.workerTask = nil
                if !self.pendingRequests.isEmpty {
                    self.startWorkerIfNeeded()
                } else {
                    self.markSpeakingFinishedIfIdle()
                }
            }
        }
    }

    private func synthesizeInProcess(text: String, config: CtrlConfig) async -> SynthOutcome {
        guard let engine = engines[config.ttsBackend] else {
            return .failed("No voice engine for \(config.ttsBackend.displayName)")
        }
        do {
            return .audio(try await engine.synthesize(text, config: config))
        } catch is CancellationError {
            return .failed("cancelled")
        } catch {
            return .failed("\(config.ttsBackend.displayName): \(error.localizedDescription)")
        }
    }

    private func fetchOpenAITTS(text: String, config: CtrlConfig) async -> SynthOutcome {
        guard let baseURL = config.ttsBaseURL else { return .failed(CtrlConfig.missingSpeechServer) }
        let endpoint = baseURL.appendingPathComponent("audio/speech")
        var req = URLRequest(url: endpoint, timeoutInterval: 20)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let apiKey = APIEndpointAuth.normalizedAPIKey(resolveOpenAITTSAPIKey?(config)) {
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        let payload: [String: Any] = [
            "model": config.ttsServerModel,
            "voice": config.ttsServerVoice,
            "input": text,
            "speed": min(max(config.ttsRate, 0.5), 2.0),
            "response_format": "wav",
        ]
        let session = APIEndpointAuth.isLocalOrLANHost(baseURL) ? lanSession : remoteSession
        do {
            req.httpBody = try JSONSerialization.data(withJSONObject: payload)
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode), !data.isEmpty else {
                let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
                return .failed("Server TTS HTTP \(code) at \(endpoint.absoluteString)")
            }
            return .audio(data)
        } catch is CancellationError {
            return .failed("cancelled")
        } catch {
            return .failed("Server TTS request error: \(error.localizedDescription)")
        }
    }

    private func playNextQueuedAudio() {
        guard !audioQueue.isEmpty else {
            audioPlayer = nil
            playingIntegrated = false
            markSpeakingFinishedIfIdle()
            return
        }
        let next = audioQueue.removeFirst()

        // Prefer VPIO-integrated playback when the mic engine is active so macOS hardware AEC cancels speaker echo.
        if let playIntegrated = playIntegratedWAV {
            let expectedGen = generation
            let started = playIntegrated(next.data, next.rate) { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == expectedGen, self.playingIntegrated else { return }
                    self.playingIntegrated = false
                    self.playNextQueuedAudio()
                }
            }
            if started {
                playingIntegrated = true
                markSpeakingStarted()
                return
            }
        }

        do {
            let player = try AVAudioPlayer(data: next.data)
            player.delegate = self
            if abs(next.rate - 1.0) > 0.01 {
                player.enableRate = true
                player.rate = next.rate
            }
            audioPlayer = player
            markSpeakingStarted()
            player.play()
        } catch {
            CtrlLogger.shared.error("tts", "AVAudioPlayer failed to decode audio: \(error)")
            onSpeechFailed?(next.text, "Audio playback failed: \(error.localizedDescription)")
            playNextQueuedAudio()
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

        pendingAppleUtterances += 1
        markSpeakingStarted()
        synthesizer.speak(utterance)
    }

    // MARK: - Helpers

    private func markSpeakingStarted() {
        if !isSpeaking {
            isSpeaking = true
            onSpeakingStateChanged?(true)
        }
    }

    private func markSpeakingFinishedIfIdle() {
        if !hasPendingSpeech {
            pendingAppleUtterances = 0
            if isSpeaking {
                lastSpeechEndedUptime = ProcessInfo.processInfo.systemUptime
                isSpeaking = false
                onSpeakingStateChanged?(false)
            }
        }
    }

    private func setStatus(_ text: String?) {
        backendStatus = text
        onStatusChanged?(text)
    }
}

extension SpeechSpeaker: AVSpeechSynthesizerDelegate {
    nonisolated public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.pendingAppleUtterances = max(0, self.pendingAppleUtterances - 1)
            self.markSpeakingFinishedIfIdle()
        }
    }

    nonisolated public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.pendingAppleUtterances = max(0, self.pendingAppleUtterances - 1)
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
            self.playNextQueuedAudio()
        }
    }
}
