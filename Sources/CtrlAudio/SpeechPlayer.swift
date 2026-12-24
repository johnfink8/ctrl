import AVFoundation
import CtrlCore
import CtrlLink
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

/// How the client's own system voice should sound.
public struct DeviceVoice: Equatable, Sendable {
    /// An `AVSpeechSynthesisVoice` identifier, or nil for the best installed voice in `localeIdentifier`.
    public var identifier: String?
    public var localeIdentifier: String
    public var rate: Double

    public init(identifier: String? = nil, localeIdentifier: String = "en_US", rate: Double = 1) {
        self.identifier = identifier
        self.localeIdentifier = localeIdentifier
        self.rate = rate
    }
}

/// Plays the speech the core makes, one sentence after another, with instant barge-in and echo-tail gating.
///
/// It is told about sentences before their audio exists, so ctrl already counts as speaking while the first one is made.
@MainActor
public final class SpeechPlayer: NSObject {
    public private(set) var isSpeaking: Bool = false
    /// Monotonic uptime timestamp (`ProcessInfo.processInfo.systemUptime`) when speech last ended,
    /// used by Live VAD to ignore brief acoustic speaker tail after speech finishes.
    public private(set) var lastSpeechEndedUptime: Double = 0
    public var onSpeakingStateChanged: ((Bool) -> Void)?
    /// Called when a sentence could not be made or played, so callers can display the text instead of dropping it silently.
    public var onSpeechFailed: ((_ text: String, _ reason: String) -> Void)?
    /// Called once every sentence up to `through` has been played, or was cut off if `interrupted`.
    public var onEnded: ((_ through: Int, _ interrupted: Bool) -> Void)?
    public var deviceVoice: () -> DeviceVoice = { DeviceVoice() }

    /// Optional VPIO-coupled playback engine (e.g. `MicStreamer`) so TTS audio routes through the
    /// same `AVAudioEngine` as the microphone for hardware Acoustic Echo Cancellation during barge-in.
    public var playIntegratedWAV: ((Data, Float, @escaping @Sendable () -> Void) -> Bool)?
    public var stopIntegratedPlayback: (() -> Void)?
    public var integratedPlaybackRMS: (() -> Double)?

    /// True ONLY when the active audio is playing through the VPIO-integrated `AVAudioEngine`
    /// (false for Apple `AVSpeechSynthesizer` and standalone `AVAudioPlayer` fallback).
    public var isPlayingIntegratedVPIO: Bool { playingIntegrated }

    /// True while any sentence is awaited, queued, or actively playing.
    public var hasPendingSpeech: Bool {
        !awaited.isEmpty || !audioQueue.isEmpty || audioPlayer != nil || playingIntegrated || !utterances.isEmpty
    }

    /// Current playback RMS amplitude (`0...1`) used as an additional reference for barge-in detection.
    public var currentOutputRMS: Double {
        playingIntegrated ? integratedPlaybackRMS?() ?? 0 : 0
    }

    private let synthesizer = AVSpeechSynthesizer()
    private var audioPlayer: AVAudioPlayer?
    private var playingIntegrated: Bool = false
    /// Sentences whose audio has not arrived yet.
    private var awaited: [SpokenLine] = []
    private var audioQueue: [(wav: Data, rate: Float, text: String)] = []
    private var utterances: Set<ObjectIdentifier> = []
    private var lastID = 0
    private var endedThrough = 0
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

    // MARK: - Sentences

    /// Counts these sentences as being spoken from now on. Their audio follows through `receive`.
    public func expect(_ lines: [SpokenLine]) {
        guard let last = lines.last else { return }
        awaited += lines
        lastID = max(lastID, last.id)
        markSpeakingStarted()
    }

    public func receive(_ audio: SpeechAudio, for id: Int) {
        // Audio for a sentence that was cut off can still be on its way.
        guard id > endedThrough else { return }
        guard let index = awaited.firstIndex(where: { $0.id == id }) else {
            CtrlLogger.shared.error("tts", "Audio arrived for sentence \(id), which nobody announced")
            return
        }
        let text = awaited.remove(at: index).text
        switch audio {
        case .clip(let wav, let rate):
            audioQueue.append((wav, rate, text))
            if audioPlayer == nil && !playingIntegrated { playNextQueuedAudio() }
        case .deviceVoice:
            speakWithDeviceVoice(text)
        case .failed(let reason):
            onSpeechFailed?(text, reason)
            markSpeakingFinishedIfIdle()
        }
    }

    /// The core that announced these sentences is gone. Plays what has arrived and returns the text of the rest.
    ///
    /// The next core numbers its sentences from wherever it likes, so the old numbers no longer count.
    public func coreLeft() -> String {
        let unheard = awaited.map(\.text).joined(separator: " ")
        awaited.removeAll()
        lastID = 0
        endedThrough = 0
        markSpeakingFinishedIfIdle()
        return unheard
    }

    /// Continues with the next sentence when an audio device change cut off the one playing through the mic engine.
    public func integratedPlaybackInterrupted() {
        guard playingIntegrated else { return }
        CtrlLogger.shared.warn("tts", "Audio device changed while speaking; the rest of that sentence was not heard")
        playingIntegrated = false
        playNextQueuedAudio()
    }

    /// Goes silent, and refuses sentences up to `id` even if this is the first it hears of them.
    public func stop(through id: Int) {
        lastID = max(lastID, id)
        stop()
    }

    /// Stops all active and queued speech immediately (barge-in on user speech, PTT, Esc, or new turn).
    /// Pass `skipEchoCooldown: true` on active voice barge-in so Live VAD captures the interrupting utterance immediately.
    public func stop(skipEchoCooldown: Bool = false) {
        generation &+= 1
        awaited.removeAll()
        audioQueue.removeAll()
        if playingIntegrated {
            playingIntegrated = false
            stopIntegratedPlayback?()
        }
        if let player = audioPlayer {
            player.stop()
            audioPlayer = nil
        }
        utterances.removeAll()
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
        reportEnded(interrupted: true)
    }

    private func reportEnded(interrupted: Bool) {
        guard endedThrough < lastID else { return }
        endedThrough = lastID
        onEnded?(lastID, interrupted)
    }

    // MARK: - Playback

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
            let started = playIntegrated(next.wav, next.rate) { [weak self] in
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
            let player = try AVAudioPlayer(data: next.wav)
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

    private func speakWithDeviceVoice(_ text: String) {
        let wanted = deviceVoice()
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = wanted.identifier.flatMap(AVSpeechSynthesisVoice.init(identifier:))
            ?? Self.bestInstalledAppleVoice(for: wanted.localeIdentifier)

        let multiplier = Float(min(max(wanted.rate, 0.7), 1.5))
        let scaled = AVSpeechUtteranceDefaultSpeechRate * multiplier
        utterance.rate = min(max(scaled, AVSpeechUtteranceMinimumSpeechRate), AVSpeechUtteranceMaximumSpeechRate)
        utterance.postUtteranceDelay = 0.06

        utterances.insert(ObjectIdentifier(utterance))
        markSpeakingStarted()
        synthesizer.speak(utterance)
    }

    private func deviceVoiceEnded(_ id: ObjectIdentifier) {
        guard utterances.remove(id) != nil else { return }
        markSpeakingFinishedIfIdle()
    }

    // MARK: - Helpers

    private func markSpeakingStarted() {
        guard !isSpeaking else { return }
        isSpeaking = true
        onSpeakingStateChanged?(true)
    }

    private func markSpeakingFinishedIfIdle() {
        guard !hasPendingSpeech, isSpeaking else { return }
        lastSpeechEndedUptime = ProcessInfo.processInfo.systemUptime
        isSpeaking = false
        onSpeakingStateChanged?(false)
        reportEnded(interrupted: false)
    }
}

extension SpeechPlayer: AVSpeechSynthesizerDelegate {
    nonisolated public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in self?.deviceVoiceEnded(id) }
    }

    nonisolated public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in self?.deviceVoiceEnded(id) }
    }
}

extension SpeechPlayer: AVAudioPlayerDelegate {
    nonisolated public func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let finishedID = ObjectIdentifier(player)
        Task { @MainActor [weak self] in
            guard let self, let current = self.audioPlayer, ObjectIdentifier(current) == finishedID else { return }
            self.audioPlayer = nil
            self.playNextQueuedAudio()
        }
    }
}
