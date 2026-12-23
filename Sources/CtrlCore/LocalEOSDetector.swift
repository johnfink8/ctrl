import Foundation

/// Pure, deterministic local End-of-Speech (EOS) detector for Hands-Free Live VAD mode.
///
/// Built explicitly so `ctrl` does NOT depend on Apple's `SpeechDetector` (whose macOS 26 docs
/// note its results currently only support error handling). Combines:
/// 1. Adaptive RMS noise-floor tracking during silence,
/// 2. Hysteresis speech onset (`onsetFrames` consecutive frames above noise floor + margin),
/// 3. Trailing silence timeout (`silenceTimeoutSeconds`, shortened slightly when the streaming
///    transcriber has already produced a finalized clause),
/// 4. Minimum speech duration guard to reject brief desk bumps / coughs.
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
        /// Brief noise spike below `minSpeechDurationSeconds`; discard without dispatching.
        case falseTriggerDiscarded
    }

    public var sensitivity: Double
    public var silenceTimeoutSeconds: Double
    public var minSpeechDurationSeconds: Double
    public var maxUtteranceSeconds: Double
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
    /// Tracks steady/flat RMS during prolonged `.speaking` so constant fan/AC noise adapts the floor up instead of looping forever (H4).
    private var speakingMinRMS: Double = 1.0
    private var speakingMaxRMS: Double = 0.0
    private var speakingFlatSince: Double?

    public init(
        sensitivity: Double = 0.5,
        silenceTimeoutMs: Int = 800,
        minSpeechDurationMs: Int = 120,
        maxUtteranceSeconds: Double = 25.0,
        onsetFramesRequired: Int = 2
    ) {
        self.sensitivity = min(max(sensitivity, 0.1), 1.0)
        self.silenceTimeoutSeconds = Double(max(200, silenceTimeoutMs)) / 1000.0
        self.minSpeechDurationSeconds = Double(max(80, minSpeechDurationMs)) / 1000.0
        self.maxUtteranceSeconds = max(3.0, maxUtteranceSeconds)
        self.onsetFramesRequired = max(1, onsetFramesRequired)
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
        phase = .idle
        consecutiveAboveCount = 0
        lastTranscriptFinal = false
        speakingMinRMS = 1.0
        speakingMaxRMS = 0.0
        speakingFlatSince = nil
    }

    /// Immediately enters `.speaking` (used when voice barge-in interrupts TTS so the user's
    /// interrupting utterance continues seamlessly into end-of-speech tracking with zero dropped syllables).
    /// `priorSpeechSeconds` accounts for the onset frames already observed by `BargeInDetector` so short
    /// interrupts like "stop" are never falsely discarded by `minSpeechDurationSeconds`.
    public mutating func forceStartSpeaking(at time: Double, priorSpeechSeconds: Double = 0.12) {
        consecutiveAboveCount = 0
        lastTranscriptFinal = false
        speakingMinRMS = 1.0
        speakingMaxRMS = 0.0
        let onset = max(0, time - max(0, priorSpeechSeconds))
        speakingFlatSince = onset
        phase = .speaking(startedAt: onset, lastVoiceAt: time)
    }

    /// Optional hint from `DictationTranscriber` when it marks the latest segment `isFinal`.
    public mutating func noteTranscriptUpdate(isFinal: Bool) {
        lastTranscriptFinal = isFinal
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
                    speakingMinRMS = clampedRMS
                    speakingMaxRMS = clampedRMS
                    speakingFlatSince = time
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
                lastVoiceAt = time
                phase = .speaking(startedAt: startedAt, lastVoiceAt: lastVoiceAt)
            }

            // H4: Detect steady, unmodulated background noise (e.g. fan/HVAC hum above threshold).
            // Real speech has strong amplitude modulation (syllable peaks & dips); steady noise stays flat.
            speakingMinRMS = min(speakingMinRMS, clampedRMS)
            speakingMaxRMS = max(speakingMaxRMS, clampedRMS)
            let ratio = speakingMaxRMS / max(0.0001, speakingMinRMS)
            if ratio > 1.75 {
                // Modulated speech detected — reset flat-noise tracker window
                speakingMinRMS = clampedRMS
                speakingMaxRMS = clampedRMS
                speakingFlatSince = time
            } else if let flatStart = speakingFlatSince, (time - flatStart) >= 2.2 {
                // Continuous flat energy for >= 2.2s: raise ambient noise floor above this steady hum and discard!
                noiseFloorRMS = min(0.05, max(noiseFloorRMS, clampedRMS * 1.15))
                phase = .idle
                lastTranscriptFinal = false
                speakingFlatSince = nil
                return .falseTriggerDiscarded
            }

            let utteranceDuration = time - startedAt
            let silenceDuration = time - lastVoiceAt
            // If DictationTranscriber already finalized a clause, trim trailing wait by 25% for snappier EOS.
            let effectiveSilenceLimit = lastTranscriptFinal ? (silenceTimeoutSeconds * 0.75) : silenceTimeoutSeconds

            if utteranceDuration >= maxUtteranceSeconds || silenceDuration >= effectiveSilenceLimit {
                phase = .idle
                lastTranscriptFinal = false
                speakingFlatSince = nil
                let activeSpeechSpan = max(0, lastVoiceAt - startedAt)
                if activeSpeechSpan < minSpeechDurationSeconds {
                    return .falseTriggerDiscarded
                }
                return .speechEnded(durationSeconds: utteranceDuration)
            }
            return .none
        }
    }
}
