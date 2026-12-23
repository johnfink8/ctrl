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

    public private(set) var phase: Phase = .idle
    public private(set) var noiseFloorRMS: Double = 0.008
    private var consecutiveAboveCount = 0
    private var lastTranscriptFinal = false

    public init(
        sensitivity: Double = 0.5,
        silenceTimeoutMs: Int = 650,
        minSpeechDurationMs: Int = 220,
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
    /// Higher sensitivity (1.0) lowers the required margin above noise floor; lower (0.1) raises it.
    public var speechThresholdRMS: Double {
        let marginMultiplier = 3.8 - (sensitivity * 2.2) // 0.5 -> 2.7x noise floor; 1.0 -> 1.6x; 0.1 -> 3.58x
        let absoluteMin = 0.032 - (sensitivity * 0.022)  // 0.5 -> 0.021; 1.0 -> 0.010; 0.1 -> 0.030
        return max(noiseFloorRMS * marginMultiplier, absoluteMin)
    }

    /// Hysteresis release threshold (slightly below onset threshold so soft trailing consonants don't chop).
    public var releaseThresholdRMS: Double {
        speechThresholdRMS * 0.72
    }

    public mutating func reset() {
        phase = .idle
        consecutiveAboveCount = 0
        lastTranscriptFinal = false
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
                    phase = .speaking(startedAt: time, lastVoiceAt: time)
                    return .speechStarted
                }
            } else {
                consecutiveAboveCount = 0
                // Slowly adapt ambient noise floor while idle (EMA clamped so loud bursts never blow it up).
                noiseFloorRMS = min(0.08, max(0.002, noiseFloorRMS * 0.96 + clampedRMS * 0.04))
            }
            return .none

        case .speaking(let startedAt, var lastVoiceAt):
            if clampedRMS >= releaseThresholdRMS {
                lastVoiceAt = time
                phase = .speaking(startedAt: startedAt, lastVoiceAt: lastVoiceAt)
            }

            let utteranceDuration = time - startedAt
            let silenceDuration = time - lastVoiceAt
            // If DictationTranscriber already finalized a clause, trim trailing wait by 25% for snappier EOS.
            let effectiveSilenceLimit = lastTranscriptFinal ? (silenceTimeoutSeconds * 0.75) : silenceTimeoutSeconds

            if utteranceDuration >= maxUtteranceSeconds || silenceDuration >= effectiveSilenceLimit {
                phase = .idle
                lastTranscriptFinal = false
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
