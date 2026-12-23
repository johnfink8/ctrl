import Foundation

/// Pure, deterministic voice barge-in detector used while `ctrl` is actively speaking aloud.
///
/// Designed to work alongside macOS Voice Processing IO (hardware AEC) as a two-layer defense:
/// 1. Waits a brief convergence window (`aecConvergenceSeconds`, default 160 ms) when playback starts
///    so Apple's adaptive echo canceller locks onto the speaker signal and measures residual bleed.
/// 2. Tracks an adaptive residual echo floor on quiet/echo-only frames (capped so close human speech
///    can never poison the echo floor).
/// 3. Triggers barge-in immediately once `requiredFrames` consecutive frames exceed both the minimum
///    barge-in floor and `marginMultiplier * max(ambientNoiseFloor, residualEchoRMS)`.
public struct BargeInDetector: Sendable {
    /// Grace window after playback starts for VPIO's adaptive filter to converge.
    public var aecConvergenceSeconds: Double
    /// Consecutive 40 ms frames above threshold required when hardware AEC is active (3 ≈ 120 ms).
    public var requiredFramesAEC: Int
    /// Consecutive 40 ms frames required when falling back without hardware AEC (4 ≈ 160 ms).
    public var requiredFramesNoAEC: Int
    /// Absolute RMS floor when VPIO AEC is active (above typical 0.001–0.005 residual echo).
    public var minimumBargeInRMSAEC: Double
    /// Higher absolute RMS floor when hardware AEC is unavailable.
    public var minimumBargeInRMSNoAEC: Double
    /// Required margin above ambient/residual echo floor.
    public var marginMultiplier: Double
    /// Whether hardware Voice Processing AEC is currently active on the audio route.
    public var aecEnabled: Bool

    public private(set) var playbackStartedAt: Double?
    public private(set) var residualEchoRMS: Double = 0
    private var consecutiveAboveCount: Int = 0

    public init(
        aecEnabled: Bool = true,
        aecConvergenceSeconds: Double = 0.16,
        requiredFramesAEC: Int = 3,
        requiredFramesNoAEC: Int = 4,
        minimumBargeInRMSAEC: Double = 0.032,
        minimumBargeInRMSNoAEC: Double = 0.045,
        marginMultiplier: Double = 2.5
    ) {
        self.aecEnabled = aecEnabled
        self.aecConvergenceSeconds = max(0, aecConvergenceSeconds)
        self.requiredFramesAEC = max(1, requiredFramesAEC)
        self.requiredFramesNoAEC = max(1, requiredFramesNoAEC)
        self.minimumBargeInRMSAEC = max(0.002, minimumBargeInRMSAEC)
        self.minimumBargeInRMSNoAEC = max(0.005, minimumBargeInRMSNoAEC)
        self.marginMultiplier = max(1.2, marginMultiplier)
    }

    public mutating func reset() {
        playbackStartedAt = nil
        residualEchoRMS = 0
        consecutiveAboveCount = 0
    }

    /// Current RMS threshold that user speech must exceed to interrupt playback.
    public func currentThreshold(ambientNoiseFloor: Double, playbackRMS: Double = 0) -> Double {
        if aecEnabled {
            let floor = max(ambientNoiseFloor, residualEchoRMS)
            return max(minimumBargeInRMSAEC, floor * marginMultiplier)
        } else {
            let floor = max(ambientNoiseFloor, max(residualEchoRMS, playbackRMS * 0.55))
            return max(minimumBargeInRMSNoAEC, floor * marginMultiplier)
        }
    }

    /// Feeds one 40 ms microphone RMS frame while evaluating barge-in.
    /// Returns `true` the exact frame sustained user speech is detected and TTS should stop immediately.
    public mutating func feed(
        rms: Double,
        ambientNoiseFloor: Double,
        playbackRMS: Double = 0,
        isSpeaking: Bool,
        at time: Double
    ) -> Bool {
        guard isSpeaking else {
            reset()
            return false
        }

        let clampedRMS = max(0.0, min(1.0, rms))
        if playbackStartedAt == nil {
            playbackStartedAt = time
            residualEchoRMS = 0
            consecutiveAboveCount = 0
        }

        let echoCap = aecEnabled ? 0.025 : 0.06
        let elapsed = time - (playbackStartedAt ?? time)
        if elapsed < aecConvergenceSeconds {
            // Measure initial residual speaker bleed while VPIO converges, capped so immediate user speech
            // cannot raise the echo floor out of reach.
            residualEchoRMS = min(echoCap, max(residualEchoRMS, clampedRMS))
            return false
        }

        let threshold = currentThreshold(ambientNoiseFloor: ambientNoiseFloor, playbackRMS: playbackRMS)
        if clampedRMS >= threshold {
            consecutiveAboveCount += 1
            let needed = aecEnabled ? requiredFramesAEC : requiredFramesNoAEC
            if consecutiveAboveCount >= needed {
                reset()
                return true
            }
            return false
        } else {
            consecutiveAboveCount = 0
            residualEchoRMS = min(echoCap, residualEchoRMS * 0.88 + clampedRMS * 0.12)
            return false
        }
    }
}
