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

/// What to show of something ctrl says, if the user does not hear it to its end.
public struct SpokenReply: Equatable, Sendable {
    public var id: UUID
    public var prompt: String
    public var text: String

    public init(id: UUID, prompt: String, text: String) {
        self.id = id
        self.prompt = prompt
        self.text = text
    }
}

/// Plays the speech the core makes, one sentence after another, with instant barge-in and echo-tail gating.
///
/// It is told about sentences before their audio exists, so ctrl already counts as speaking while the first one is made.
/// While the microphone is hearing something it is held: silent, but keeping everything there is to say.
@MainActor
public final class SpeechPlayer: NSObject {
    /// Whether speech is playing or about to. Never while held.
    public private(set) var isSpeaking: Bool = false
    public private(set) var isHeld = false
    /// Monotonic uptime timestamp (`ProcessInfo.processInfo.systemUptime`) when speech last ended,
    /// used by Live VAD to ignore brief acoustic speaker tail after speech finishes.
    public private(set) var lastSpeechEndedUptime: Double = 0
    public var onSpeakingStateChanged: ((Bool) -> Void)?
    /// Called when a sentence could not be made or played, so callers can display the text instead of dropping it silently.
    public var onSpeechFailed: ((_ text: String, _ reason: String) -> Void)?
    /// Called once nothing up to `through` is left to play, with what `ClientMessage.speechEnded` tells the core.
    public var onEnded: ((_ through: Int, _ heard: Double, _ userSpoke: Bool) -> Void)?
    public var deviceVoice: () -> DeviceVoice = { DeviceVoice() }

    /// Optional VPIO-coupled playback engine (e.g. `MicStreamer`) so TTS audio routes through the
    /// same `AVAudioEngine` as the microphone for hardware Acoustic Echo Cancellation during barge-in.
    public var playIntegratedWAV: ((Data, Float, @escaping @Sendable () -> Void) -> Bool)?
    public var stopIntegratedPlayback: (() -> Void)?
    public var integratedPlaybackRMS: (() -> Double)?
    /// How much of the sentence it is playing has been played, from 0 to 1.
    public var integratedPlaybackProgress: (() -> Double)?

    /// True ONLY when the active audio is playing through the VPIO-integrated `AVAudioEngine`
    /// (false for Apple `AVSpeechSynthesizer` and standalone `AVAudioPlayer` fallback).
    public var isPlayingIntegratedVPIO: Bool {
        if case .integrated = current?.output { true } else { false }
    }

    /// Whether a sentence can be heard right now.
    public var isPlaying: Bool { current != nil }

    /// True while any sentence is awaited, queued, or actively playing.
    public var hasPendingSpeech: Bool { !awaited.isEmpty || !ready.isEmpty || current != nil }

    /// Current playback RMS amplitude (`0...1`) used as an additional reference for barge-in detection.
    public var currentOutputRMS: Double {
        isPlayingIntegratedVPIO ? integratedPlaybackRMS?() ?? 0 : 0
    }

    private struct Sentence {
        enum Sound {
            case clip(wav: Data, rate: Float)
            case deviceVoice
        }

        let line: SpokenLine
        let sound: Sound
    }

    private enum Output {
        case integrated
        case player(AVAudioPlayer)
        case voice(AVSpeechUtterance)
    }

    private let synthesizer = AVSpeechSynthesizer()
    /// Sentences whose audio has not arrived yet.
    private var awaited: [SpokenLine] = []
    /// Sentences that can be played, in order.
    private var ready: [Sentence] = []
    private var current: (sentence: Sentence, output: Output)?
    /// Everything being said that is not over yet, with the number of its last sentence.
    private var replies: [(last: Int, reply: SpokenReply?)] = []
    private var lastID = 0
    private var endedThrough = 0
    /// The last sentence that played to its end, plus how much of the next one did.
    private var heard = 0.0
    /// How much of the sentence the system voice is saying has been said.
    private var voiceProgress = 0.0
    /// Counts sentences played through the mic engine, which can report the end of one that was cut off.
    private var playbacks: UInt64 = 0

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
    /// `reply` is what `stop` returns if they are not heard to their end.
    public func expect(_ lines: [SpokenLine], of reply: SpokenReply? = nil) {
        guard let last = lines.last else { return }
        awaited += lines
        replies.append((last.id, reply))
        lastID = max(lastID, last.id)
        startSpeaking()
    }

    public func receive(_ audio: SpeechAudio, for id: Int) {
        // Audio for a sentence that was cut off can still be on its way.
        guard id > endedThrough else { return }
        guard let index = awaited.firstIndex(where: { $0.id == id }) else {
            CtrlLogger.shared.error("tts", "Audio arrived for sentence \(id), which nobody announced")
            return
        }
        let line = awaited.remove(at: index)
        switch audio {
        case .clip(let wav, let rate):
            ready.append(Sentence(line: line, sound: .clip(wav: wav, rate: rate)))
        case .deviceVoice:
            ready.append(Sentence(line: line, sound: .deviceVoice))
        case .failed(let reason):
            onSpeechFailed?(line.text, reason)
        }
        playNext()
    }

    /// The core that announced these sentences is gone. Plays what has arrived and returns the text of the rest.
    ///
    /// The next core numbers its sentences from wherever it likes, so the old numbers no longer count.
    public func coreLeft() -> String {
        let unheard = awaited.map(\.text).joined(separator: " ")
        awaited.removeAll()
        replies.removeAll()
        lastID = 0
        endedThrough = 0
        heard = 0
        finishIfIdle()
        return unheard
    }

    /// Continues with the next sentence when an audio device change cut off the one playing through the mic engine.
    public func integratedPlaybackInterrupted() {
        guard isPlayingIntegratedVPIO else { return }
        CtrlLogger.shared.warn("tts", "Audio device changed while speaking; the rest of that sentence was not heard")
        current = nil
        playNext()
    }

    // MARK: - Making Way

    /// Goes silent while the microphone is hearing something, without forgetting anything.
    /// Pass `skipEchoCooldown: true` on active voice barge-in so Live VAD captures the interrupting utterance immediately.
    public func hold(skipEchoCooldown: Bool = false) {
        guard !isHeld else { return }
        isHeld = true
        if let sentence = silence() { ready.insert(sentence, at: 0) }
        stopSpeaking(skipEchoCooldown: skipEchoCooldown)
    }

    /// Says what was held, starting over with the sentence that was cut off.
    public func release() {
        guard isHeld else { return }
        isHeld = false
        startSpeaking()
        playNext()
    }

    /// Goes silent, and refuses sentences up to `id` even if this is the first it hears of them.
    public func stop(through id: Int) {
        lastID = max(lastID, id)
        stop()
    }

    /// Stops all active and queued speech for good. Returns what was not heard to its end, so that it can be read instead.
    ///
    /// `userSpoke` says that it is not wanted because the user has said something in the meantime.
    @discardableResult
    public func stop(userSpoke: Bool = false) -> [SpokenReply] {
        awaited.removeAll()
        ready.removeAll()
        silence()
        stopSpeaking(skipEchoCooldown: false)
        let unheard = replies.filter { Double($0.last) > heard }.compactMap(\.reply)
        reportEnded(through: lastID, userSpoke: userSpoke)
        return unheard
    }

    /// Cuts off the sentence being played, and returns it.
    @discardableResult
    private func silence() -> Sentence? {
        guard let (sentence, output) = current else { return nil }
        // After a noise it started over, and may not have come as far as before.
        heard = max(heard, Double(sentence.line.id - 1) + progress)
        current = nil
        switch output {
        case .integrated: stopIntegratedPlayback?()
        case .player(let player): player.stop()
        case .voice: synthesizer.stopSpeaking(at: .immediate)
        }
        return sentence
    }

    /// How much of the current sentence has been played, from 0 to 1.
    private var progress: Double {
        switch current?.output {
        case .integrated: integratedPlaybackProgress?() ?? 0
        case .player(let player) where player.duration > 0: min(max(player.currentTime / player.duration, 0), 1)
        case .voice: voiceProgress
        case .player, nil: 0
        }
    }

    // MARK: - Playback

    private func playNext() {
        guard !isHeld, current == nil else { return }
        while current == nil, !ready.isEmpty { play(ready.removeFirst()) }
        finishIfIdle()
    }

    private func play(_ sentence: Sentence) {
        switch sentence.sound {
        case .clip(let wav, let rate): playClip(wav, rate: rate, of: sentence)
        case .deviceVoice: speakWithDeviceVoice(sentence)
        }
    }

    private func playClip(_ wav: Data, rate: Float, of sentence: Sentence) {
        // Prefer VPIO-integrated playback when the mic engine is active so macOS hardware AEC cancels speaker echo.
        playbacks &+= 1
        let playback = playbacks
        let started = playIntegratedWAV?(wav, rate) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.playbacks == playback, self.isPlayingIntegratedVPIO else { return }
                self.currentEnded()
            }
        }
        if started == true {
            current = (sentence, .integrated)
            return
        }

        do {
            let player = try AVAudioPlayer(data: wav)
            player.delegate = self
            if abs(rate - 1.0) > 0.01 {
                player.enableRate = true
                player.rate = rate
            }
            current = (sentence, .player(player))
            player.play()
        } catch {
            CtrlLogger.shared.error("tts", "AVAudioPlayer failed to decode audio: \(error)")
            onSpeechFailed?(sentence.line.text, "Audio playback failed: \(error.localizedDescription)")
        }
    }

    private func speakWithDeviceVoice(_ sentence: Sentence) {
        let wanted = deviceVoice()
        let utterance = AVSpeechUtterance(string: sentence.line.text)
        utterance.voice = wanted.identifier.flatMap(AVSpeechSynthesisVoice.init(identifier:))
            ?? Self.bestInstalledAppleVoice(for: wanted.localeIdentifier)

        let multiplier = Float(min(max(wanted.rate, 0.7), 1.5))
        let scaled = AVSpeechUtteranceDefaultSpeechRate * multiplier
        utterance.rate = min(max(scaled, AVSpeechUtteranceMinimumSpeechRate), AVSpeechUtteranceMaximumSpeechRate)
        utterance.postUtteranceDelay = 0.06

        voiceProgress = 0
        current = (sentence, .voice(utterance))
        synthesizer.speak(utterance)
    }

    /// The current sentence played to its end.
    private func currentEnded() {
        if let current { heard = Double(current.sentence.line.id) }
        current = nil
        playNext()
    }

    fileprivate func deviceVoiceReached(_ progress: Double, of id: ObjectIdentifier) {
        guard case .voice(let utterance) = current?.output, ObjectIdentifier(utterance) == id else { return }
        voiceProgress = progress
    }

    fileprivate func deviceVoiceEnded(_ id: ObjectIdentifier) {
        guard case .voice(let utterance) = current?.output, ObjectIdentifier(utterance) == id else { return }
        currentEnded()
    }

    fileprivate func playerEnded(_ id: ObjectIdentifier) {
        guard case .player(let player) = current?.output, ObjectIdentifier(player) == id else { return }
        currentEnded()
    }

    // MARK: - Helpers

    private func startSpeaking() {
        guard !isHeld, !isSpeaking, hasPendingSpeech else { return }
        isSpeaking = true
        onSpeakingStateChanged?(true)
    }

    private func stopSpeaking(skipEchoCooldown: Bool) {
        if isSpeaking {
            lastSpeechEndedUptime = skipEchoCooldown ? 0 : ProcessInfo.processInfo.systemUptime
            isSpeaking = false
            onSpeakingStateChanged?(false)
        } else if skipEchoCooldown {
            lastSpeechEndedUptime = 0
        }
    }

    private func finishIfIdle() {
        guard !hasPendingSpeech else { return }
        stopSpeaking(skipEchoCooldown: false)
        // What could not be played was shown instead.
        if endedThrough < lastID { heard = Double(lastID) }
        reportEnded(through: lastID)
    }

    private func reportEnded(through id: Int, userSpoke: Bool = false) {
        guard endedThrough < id else { return }
        endedThrough = id
        replies.removeAll { $0.last <= id }
        onEnded?(id, heard, userSpoke)
    }
}

extension SpeechPlayer: AVSpeechSynthesizerDelegate {
    nonisolated public func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer, willSpeakRangeOfSpeechString range: NSRange, utterance: AVSpeechUtterance
    ) {
        let id = ObjectIdentifier(utterance)
        let progress = Double(range.location) / Double(max(utterance.speechString.utf16.count, 1))
        Task { @MainActor [weak self] in self?.deviceVoiceReached(progress, of: id) }
    }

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
        let id = ObjectIdentifier(player)
        Task { @MainActor [weak self] in self?.playerEnded(id) }
    }
}
