import Foundation

/// Pure, clock-injected gate that holds Push-to-Talk audio back until the ready chime has finished playing.
///
/// 1. `arm(mayChime:)` when the microphone starts. The chime starts once `micBecameReady(at:)` says so or a chunk arrives
///    from a ready microphone, whichever is sooner, but not before `allowChime()`. A Bluetooth headset sends digital silence until its call link is up, and
///    until then it can neither hear the user nor play the chime. A microphone still not ready `silenceLimitSeconds`
///    after its first chunk gets `.playChimeDespiteSilence` so the caller can report it.
/// 2. Chunks are dropped while the chime plays, so nothing captured before the cue reaches dictation.
/// 3. `chimeEnded(press:)` opens the gate, or if no chunk has arrived yet, the first one does and returns
///    `.keepAfterChime`. The next chunk may span the end of the chime and is kept whole, because a sliver of chime is
///    harmless while a clipped first word is not.
/// 4. If the end is never signalled, the first chunk past `chimeTimeoutSeconds` opens the gate anyway and
///    returns `.keepAfterStall` so the caller can report it.
public struct ListeningGate: Equatable, Sendable {
    public enum Decision: Equatable, Sendable {
        case drop
        case playChime
        case playChimeDespiteSilence
        case keep
        /// Kept, and the gate opened just now.
        case keepAfterChime
        case keepAfterStall
    }

    private enum State: Equatable, Sendable {
        case closed
        /// `deadline` is set by the first silent chunk.
        case awaitingMic(deadline: Double?)
        case chiming(deadline: Double, heardAudio: Bool)
        case chimedWithoutAudio
        case open
    }

    public let chimeTimeoutSeconds: Double
    public let silenceLimitSeconds: Double
    private var state: State = .closed
    private var press: UInt64 = 0
    private var mayChime = false

    public init(chimeTimeoutSeconds: Double, silenceLimitSeconds: Double) {
        self.chimeTimeoutSeconds = chimeTimeoutSeconds
        self.silenceLimitSeconds = silenceLimitSeconds
    }

    public var isOpen: Bool { state == .open }
    /// True from `arm()` until a chunk arrives that can be listened to.
    public var isAwaitingAudio: Bool {
        switch state {
        case .awaitingMic, .chiming(_, heardAudio: false), .chimedWithoutAudio: true
        case .closed, .chiming, .open: false
        }
    }

    /// Starts a new press and returns its token, which `chimeEnded(press:)` must present.
    public mutating func arm(mayChime: Bool = true) -> UInt64 {
        self.mayChime = mayChime
        press &+= 1
        state = .awaitingMic(deadline: nil)
        return press
    }

    public mutating func close() {
        state = .closed
    }

    /// Lets the chime play for this press. Ask `micBecameReady(at:)` again if the microphone already is.
    public mutating func allowChime() {
        mayChime = true
    }

    /// Call when the microphone can hear the user, which can be well before its first chunk arrives.
    /// Returns `true` when the chime should play now.
    public mutating func micBecameReady(at now: Double) -> Bool {
        guard mayChime, case .awaitingMic = state else { return false }
        state = .chiming(deadline: now + chimeTimeoutSeconds, heardAudio: false)
        return true
    }

    /// - Parameter micReady: Whether the microphone can hear the user, or is only sending silence until it can.
    public mutating func audioArrived(at now: Double, micReady: Bool) -> Decision {
        switch state {
        case .closed:
            return .drop
        case .awaitingMic(let silenceDeadline):
            let silenceDeadline = silenceDeadline ?? now + silenceLimitSeconds
            guard mayChime, micReady || now >= silenceDeadline else {
                state = .awaitingMic(deadline: silenceDeadline)
                return .drop
            }
            state = .chiming(deadline: now + chimeTimeoutSeconds, heardAudio: true)
            return micReady ? .playChime : .playChimeDespiteSilence
        case .chiming(let deadline, _):
            guard now >= deadline else {
                state = .chiming(deadline: deadline, heardAudio: true)
                return .drop
            }
            state = .open
            return .keepAfterStall
        case .chimedWithoutAudio:
            state = .open
            return .keepAfterChime
        case .open:
            return .keep
        }
    }

    /// Returns `true` only when this call opened the gate. Callbacks from an earlier or cancelled press are ignored.
    public mutating func chimeEnded(press token: UInt64) -> Bool {
        guard token == press, case .chiming(_, let heardAudio) = state else { return false }
        state = heardAudio ? .open : .chimedWithoutAudio
        return heardAudio
    }
}
