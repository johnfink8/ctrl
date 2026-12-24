import Foundation

/// Pure, clock-injected gate that holds Push-to-Talk audio back until the ready chime has finished playing.
///
/// 1. `arm()` when the microphone starts. The first chunk proves capture is live and returns `.playChime`.
/// 2. Chunks are dropped while the chime plays, so nothing captured before the cue reaches dictation.
/// 3. `chimeEnded(press:)` opens the gate. The next chunk may span the end of the chime and is kept whole,
///    because a sliver of chime is harmless while a clipped first word is not.
/// 4. If the end is never signalled, the first chunk past `chimeTimeoutSeconds` opens the gate anyway and
///    returns `.keepAfterStall` so the caller can report it.
public struct ListeningGate: Equatable, Sendable {
    public enum Decision: Equatable, Sendable {
        case drop
        case playChime
        case keep
        case keepAfterStall
    }

    private enum State: Equatable, Sendable {
        case closed
        case awaitingAudio
        case chiming(deadline: Double)
        case open
    }

    public let chimeTimeoutSeconds: Double
    private var state: State = .closed
    private var press: UInt64 = 0

    public init(chimeTimeoutSeconds: Double) {
        self.chimeTimeoutSeconds = chimeTimeoutSeconds
    }

    public var isOpen: Bool { state == .open }
    /// True from `arm()` until the microphone delivers its first audio.
    public var isAwaitingAudio: Bool { state == .awaitingAudio }

    /// Starts a new press and returns its token, which `chimeEnded(press:)` must present.
    public mutating func arm() -> UInt64 {
        press &+= 1
        state = .awaitingAudio
        return press
    }

    public mutating func close() {
        state = .closed
    }

    public mutating func audioArrived(at now: Double) -> Decision {
        switch state {
        case .closed:
            return .drop
        case .awaitingAudio:
            state = .chiming(deadline: now + chimeTimeoutSeconds)
            return .playChime
        case .chiming(let deadline):
            guard now >= deadline else { return .drop }
            state = .open
            return .keepAfterStall
        case .open:
            return .keep
        }
    }

    /// Returns `true` only when this call opened the gate. Callbacks from an earlier or cancelled press are ignored.
    public mutating func chimeEnded(press token: UInt64) -> Bool {
        guard token == press, case .chiming = state else { return false }
        state = .open
        return true
    }
}
