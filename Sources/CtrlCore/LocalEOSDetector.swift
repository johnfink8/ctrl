import Foundation

/// Pure, deterministic local End-of-Speech (EOS) detector for Hands-Free Live VAD mode.
///
/// Built explicitly so `ctrl` does NOT depend on Apple's `SpeechDetector` (whose macOS 26 docs
/// note its results currently only support error handling). Combines:
/// 1. Adaptive RMS noise-floor tracking during silence,
/// 2. Hysteresis speech onset (`onsetFrames` consecutive frames above noise floor + margin),
/// 3. Adaptive trailing silence timeout anchored on `silenceTimeoutSeconds` (`vadSilenceMs`):
///    short commands (<1.5 s) use `base` (800 ms at default), medium utterances (1.5–4 s) ramp smoothly
///    to `1.3× base`, and longer multi-clause dictation (4–10+ s) scales smoothly up to `2.25× base` (capped at 2.2 s).
///    `DictationTranscriber`'s `isFinal` acts only as a gentle 15% hint on short utterances (<3 s), never chopping long dictation.
///    Nothing is cut off in the middle, however long it gets. After `longUtteranceSeconds` the closing pause goes back
///    to `base`, so that a radio, which hardly ever pauses, still comes to an end.
/// 4. Minimum speech duration guard to reject brief desk bumps / coughs, and a limit on how long a sound may go on
///    without a single word in it.
public struct LocalEOSDetector: Sendable {
    public enum Phase: Equatable, Sendable {
        case idle
        case speaking(startedAt: Double, lastVoiceAt: Double)
    }

    public enum Event: Equatable, Sendable {
        case none
        case speechStarted
        /// Utterance finished cleanly after trailing silence.
        case speechEnded(durationSeconds: Double)
        /// A brief noise spike below `minSpeechDurationSeconds`, or a sound with no words in it; discard without dispatching.
        case falseTriggerDiscarded
    }

    public var sensitivity: Double
    public var silenceTimeoutSeconds: Double
    public var minSpeechDurationSeconds: Double
    public var longUtteranceSeconds: Double
    public var wordlessSeconds: Double
    /// Since when words are being recognized in this utterance, so that a sound without any can be told from speech.
    public var recognizingSince: Double?
    public var onsetFramesRequired: Int
    /// Set `true` when macOS Voice Processing IO (AEC) is active on the mic input.
    /// VPIO applies an internal ~6.5× voice-stage gain (~0.06–0.12 RMS for close speech vs
    /// ~0.01–0.02 on raw mic), so thresholds scale proportionally to keep distant TV / phone
    /// audio rejected while preserving normal close-speech sensitivity.
    public var vpioActive: Bool = false

    public private(set) var phase: Phase = .idle
    public private(set) var noiseFloorRMS: Double = 0.0012
    private var consecutiveAboveCount = 0
    private var lastTranscriptFinal = false
    private var heardWord = false
    /// Tracks steady/flat RMS during prolonged `.speaking` so constant fan/AC noise adapts the floor up instead of looping forever (H4).
    private var speakingMinRMS: Double = 1.0
    private var speakingMaxRMS: Double = 0.0
    private var speakingFlatSince: Double?
    /// Finding #13: Once real modulated speech has been observed in the current utterance, never let
    /// the steady-noise rule discard a long dictation whose ending trails off softly in a noisy room.
    private var sawModulatedSpeech: Bool = false

    public init(
        sensitivity: Double = 0.5,
        silenceTimeoutMs: Int = 800,
        minSpeechDurationMs: Int = 120,
        longUtteranceSeconds: Double = 45,
        wordlessSeconds: Double = 15,
        onsetFramesRequired: Int = 2
    ) {
        self.sensitivity = min(max(sensitivity, 0.1), 1.0)
        self.silenceTimeoutSeconds = Double(max(200, silenceTimeoutMs)) / 1000.0
        self.minSpeechDurationSeconds = Double(max(80, minSpeechDurationMs)) / 1000.0
        self.longUtteranceSeconds = longUtteranceSeconds
        self.wordlessSeconds = wordlessSeconds
        self.onsetFramesRequired = max(1, onsetFramesRequired)
    }

    public static let minAdaptiveSilenceSeconds: Double = 0.35
    public static let maxAdaptiveSilenceSeconds: Double = 2.20

    /// Computes the adaptive trailing-silence closing pause from the active speech span (`lastVoiceAt - startedAt`),
    /// anchored to `silenceTimeoutSeconds` (`vadSilenceMs`):
    /// - `<= 1.5 s` (short command): `1.0 × base` (800 ms at default 800 ms — never shorter than configured baseline)
    /// - `1.5 s ... 4.0 s` (medium sentence): linear ramp `1.0 × base` → `1.30 × base` (800 → 1040 ms)
    /// - `4.0 s ... 10.0 s` (long multi-clause dictation): linear ramp `1.30 × base` → `2.25 × base` (1040 → 1800 ms, capped at 2.2 s)
    /// - `transcriptFinal` trims 15% ONLY on short utterances (`< 3.0 s`); ignored on longer dictation.
    public func adaptiveSilenceTimeout(forActiveSpeechSeconds activeSpeechSpan: Double, transcriptFinal: Bool = false) -> Double {
        let base = max(0.20, silenceTimeoutSeconds)
        let span = max(0.0, activeSpeechSpan)

        let shortLimit = min(Self.maxAdaptiveSilenceSeconds, max(Self.minAdaptiveSilenceSeconds, base))
        let mediumHighLimit = min(Self.maxAdaptiveSilenceSeconds, max(shortLimit, base * 1.30))
        let longLimit = min(Self.maxAdaptiveSilenceSeconds, max(mediumHighLimit, base * 2.25))

        var limit: Double
        if span <= 1.5 {
            limit = shortLimit
        } else if span <= 4.0 {
            let t = (span - 1.5) / 2.5
            limit = shortLimit + t * (mediumHighLimit - shortLimit)
        } else if span <= 10.0 {
            let t = (span - 4.0) / 6.0
            limit = mediumHighLimit + t * (longLimit - mediumHighLimit)
        } else {
            limit = longLimit
        }

        // Soft `isFinal` hint ONLY on short utterances (< 3.0 s) so long dictation clauses never get prematurely chopped.
        if transcriptFinal && span < 3.0 {
            limit = max(Self.minAdaptiveSilenceSeconds, limit * 0.85)
        }

        return min(Self.maxAdaptiveSilenceSeconds, max(Self.minAdaptiveSilenceSeconds, limit))
    }

    /// Speech threshold derived from adaptive noise floor + sensitivity.
    /// Calibrated against real macOS microphone RMS levels (raw ambient ~0.0005, raw speech ~0.008–0.03;
    /// with VPIO AEC enabled, voice output is ~6.5× hotter at ~0.05–0.12 RMS).
    /// Higher sensitivity (1.0) lowers the required margin above noise floor; lower (0.1) raises it.
    public var speechThresholdRMS: Double {
        let gainScale = vpioActive ? 6.5 : 1.0
        let marginMultiplier = 4.2 - (sensitivity * 2.0) // 0.5 -> 3.2x noise floor; 1.0 -> 2.2x; 0.1 -> 4.0x
        let absoluteMin = (0.0055 - (sensitivity * 0.0040)) * gainScale // raw: 0.0035 at 0.5; VPIO: 0.02275 at 0.5
        return max(noiseFloorRMS * marginMultiplier, absoluteMin)
    }

    /// Hysteresis release threshold (below onset threshold so soft trailing consonants don't chop).
    public var releaseThresholdRMS: Double {
        speechThresholdRMS * 0.65
    }

    public mutating func reset() {
        heardWord = false
        recognizingSince = nil
        phase = .idle
        consecutiveAboveCount = 0
        lastTranscriptFinal = false
        speakingMinRMS = 1.0
        speakingMaxRMS = 0.0
        speakingFlatSince = nil
        sawModulatedSpeech = false
    }

    /// Immediately enters `.speaking` (used when voice barge-in interrupts TTS so the user's
    /// interrupting utterance continues seamlessly into end-of-speech tracking with zero dropped syllables).
    /// `priorSpeechSeconds` accounts for the onset frames already observed by `BargeInDetector` so short
    /// interrupts like "stop" are never falsely discarded by `minSpeechDurationSeconds`.
    public mutating func forceStartSpeaking(at time: Double, priorSpeechSeconds: Double = 0.12) {
        heardWord = false
        recognizingSince = nil
        consecutiveAboveCount = 0
        lastTranscriptFinal = false
        speakingMinRMS = 1.0
        speakingMaxRMS = 0.0
        let onset = max(0, time - max(0, priorSpeechSeconds))
        speakingFlatSince = onset
        sawModulatedSpeech = true
        phase = .speaking(startedAt: onset, lastVoiceAt: time)
    }

    /// What `DictationTranscriber` made of the speech so far.
    public mutating func noteTranscriptUpdate(isFinal: Bool, hasWords: Bool = true) {
        lastTranscriptFinal = isFinal
        if hasWords { heardWord = true }
    }

    /// Feed one audio frame's RMS amplitude (`0.0...1.0`) at monotonic timestamp `time` (seconds).
    public mutating func feed(rms: Double, at time: Double) -> Event {
        let clampedRMS = max(0.0, min(1.0, rms))

        switch phase {
        case .idle:
            if clampedRMS >= speechThresholdRMS {
                consecutiveAboveCount += 1
                if consecutiveAboveCount >= onsetFramesRequired {
                    consecutiveAboveCount = 0
                    lastTranscriptFinal = false
                    heardWord = false
                    recognizingSince = nil
                    speakingMinRMS = clampedRMS
                    speakingMaxRMS = clampedRMS
                    speakingFlatSince = time
                    sawModulatedSpeech = false
                    phase = .speaking(startedAt: time, lastVoiceAt: time)
                    return .speechStarted
                }
            } else {
                consecutiveAboveCount = 0
                // Slowly adapt ambient noise floor while idle (EMA clamped so quiet mics track down to ~0.0003).
                noiseFloorRMS = min(0.05, max(0.0003, noiseFloorRMS * 0.92 + clampedRMS * 0.08))
            }
            return .none

        case .speaking(let startedAt, var lastVoiceAt):
            if clampedRMS >= releaseThresholdRMS {
                if (time - lastVoiceAt) >= 0.25 {
                    // User resumed speaking after a pause — clear stale `isFinal` from the previous clause.
                    lastTranscriptFinal = false
                }
                lastVoiceAt = time
                phase = .speaking(startedAt: startedAt, lastVoiceAt: lastVoiceAt)
            }

            // H4 + Finding #13: Detect steady, unmodulated background noise (e.g. fan/HVAC hum above threshold),
            // but ONLY before real modulated speech has been confirmed in this utterance — never discard a long
            // dictation whose ending trails off softly in a noisy room!
            if !sawModulatedSpeech {
                speakingMinRMS = min(speakingMinRMS, clampedRMS)
                speakingMaxRMS = max(speakingMaxRMS, clampedRMS)
                let ratio = speakingMaxRMS / max(0.0001, speakingMinRMS)
                if ratio > 1.75 {
                    sawModulatedSpeech = true
                    speakingFlatSince = nil
                } else if clampedRMS >= releaseThresholdRMS, let flatStart = speakingFlatSince, (time - flatStart) >= 2.2 {
                    // Continuous unmodulated noise above threshold for >= 2.2s with no speech modulation: raise floor and discard!
                    noiseFloorRMS = min(0.05, max(noiseFloorRMS, clampedRMS * 1.15))
                    phase = .idle
                    lastTranscriptFinal = false
                    speakingFlatSince = nil
                    sawModulatedSpeech = false
                    return .falseTriggerDiscarded
                }
            }

            let utteranceDuration = time - startedAt
            let activeSpeechSpan = max(0, lastVoiceAt - startedAt)
            let silenceDuration = time - lastVoiceAt
            let silenceLimit = utteranceDuration >= longUtteranceSeconds
                ? adaptiveSilenceTimeout(forActiveSpeechSeconds: 0)
                : adaptiveSilenceTimeout(forActiveSpeechSeconds: activeSpeechSpan, transcriptFinal: lastTranscriptFinal)
            let wordless = !heardWord && recognizingSince.map { time - max($0, startedAt) >= wordlessSeconds } ?? false

            if wordless || silenceDuration >= silenceLimit {
                phase = .idle
                lastTranscriptFinal = false
                speakingFlatSince = nil
                if wordless || activeSpeechSpan < minSpeechDurationSeconds {
                    return .falseTriggerDiscarded
                }
                return .speechEnded(durationSeconds: utteranceDuration)
            }
            return .none
        }
    }
}
