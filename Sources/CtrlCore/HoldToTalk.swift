/// Decides, from regular readings of the keyboard, when holding down a modifier key means that the user wants to talk.
///
/// macOS tells an app without permissions at once which modifiers are down, but how many keys were pressed only every half
/// second. So a shortcut such as ⌃C can come to light after ctrl has begun to listen, and is then taken back. Once words
/// were heard the user is talking, and may use the keyboard and mouse besides.
public struct HoldToTalk: Sendable {
    public struct Reading: Sendable {
        /// The key held to talk.
        public var isDown: Bool
        /// Another modifier or a mouse button.
        public var otherIsDown: Bool
        /// A running total of keys pressed and mouse clicks.
        public var presses: UInt32

        public init(isDown: Bool, otherIsDown: Bool = false, presses: UInt32 = 0) {
            self.isDown = isDown
            self.otherIsDown = otherIsDown
            self.presses = presses
        }
    }

    public enum Effect: Equatable, Sendable {
        /// Held alone long enough to get ready to listen, without the user noticing.
        case start
        /// Held longer than an ordinary shortcut: ctrl may show itself and sound the chime.
        case announce
        /// It was not meant for ctrl, and the user does not know that ctrl was about to listen.
        case cancel
        /// It turned out to be a shortcut after `announce`, so the user should see that ctrl stopped listening.
        case reject
        /// Let go. If `isSure` is false, `confirm` or `rejectFinished` follows within `lagSeconds`.
        case finish(isSure: Bool)
        case confirm
        case rejectFinished
    }

    private enum State: Equatable {
        case idle
        case arming(since: Double)
        case preparing(since: Double)
        case listening(since: Double)
        case talking
        /// A shortcut. Nothing more happens until the key is let go.
        case blocked
    }

    /// How late `Reading.presses` can be. A change this soon after the key went down may be from typing before that.
    public static let lagSeconds = 0.52
    /// ⌃C and ⌃-click held Control for 515 to 635 ms in tests.
    public static let announceSeconds = 0.65

    public var thresholdSeconds: Double
    private var state = State.idle
    private var knownPresses: UInt32 = 0
    /// A press that was let go before any words were heard, until it is certain that it was no shortcut.
    private var unconfirmed: (presses: UInt32, until: Double)?

    public init(thresholdMs: Int = 180) {
        thresholdSeconds = Double(max(0, thresholdMs)) / 1000
    }

    /// Whether readings are needed often enough to act on without a noticeable delay.
    public var isActive: Bool { state != .idle || unconfirmed != nil }

    public mutating func wordsHeard() {
        if case .listening = state { state = .talking }
    }

    /// Ends the press in progress, because the keyboard cannot be read for a while.
    public mutating func abandon() -> [Effect] {
        var effects: [Effect] = []
        if unconfirmed != nil { effects.append(.confirm) }
        unconfirmed = nil
        switch state {
        case .idle, .arming, .blocked: break
        case .preparing, .listening, .talking: effects.append(.cancel)
        }
        state = .idle
        return effects
    }

    public mutating func read(_ reading: Reading, at now: Double) -> [Effect] {
        var effects: [Effect] = []
        if let press = unconfirmed {
            if reading.presses != press.presses {
                unconfirmed = nil
                effects.append(.rejectFinished)
            } else if now >= press.until {
                unconfirmed = nil
                effects.append(.confirm)
            }
        }
        if let effect = step(reading, at: now) { effects.append(effect) }
        return effects
    }

    private mutating func step(_ reading: Reading, at now: Double) -> Effect? {
        switch state {
        case .idle:
            guard reading.isDown else { return nil }
            knownPresses = reading.presses
            state = reading.otherIsDown ? .blocked : .arming(since: now)
            return nil

        case .arming(let since):
            guard reading.isDown else {
                state = .idle
                return nil
            }
            if isShortcut(reading, since: since, now: now) {
                state = .blocked
                return nil
            }
            guard now - since >= thresholdSeconds else { return nil }
            state = .preparing(since: since)
            return .start

        case .preparing(let since):
            guard reading.isDown else {
                state = .idle
                return .cancel
            }
            if isShortcut(reading, since: since, now: now) {
                state = .blocked
                return .cancel
            }
            guard now - since >= Self.announceSeconds else { return nil }
            state = .listening(since: since)
            return .announce

        case .listening(let since):
            if isShortcut(reading, since: since, now: now) {
                state = reading.isDown ? .blocked : .idle
                return .reject
            }
            guard !reading.isDown else { return nil }
            state = .idle
            unconfirmed = (knownPresses, now + Self.lagSeconds)
            return .finish(isSure: false)

        case .talking:
            guard !reading.isDown else { return nil }
            state = .idle
            return .finish(isSure: true)

        case .blocked:
            if !reading.isDown { state = .idle }
            return nil
        }
    }

    private mutating func isShortcut(_ reading: Reading, since: Double, now: Double) -> Bool {
        if now - since < Self.lagSeconds {
            knownPresses = reading.presses
            return reading.otherIsDown
        }
        return reading.otherIsDown || reading.presses != knownPresses
    }
}
