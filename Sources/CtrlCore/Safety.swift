import Foundation

/// Monotonic session clock in seconds.
public final class SessionClock: Sendable {
    private let start: UInt64

    public init() { start = DispatchTime.now().uptimeNanoseconds }
    public init(startNanos: UInt64) { start = startNanos }

    public func now() -> Double {
        Double(DispatchTime.now().uptimeNanoseconds &- start) / 1e9
    }

    public func ms(since t: Double) -> Double {
        (now() - t) * 1000
    }

    public func at(hostTicks: UInt64) -> Double? {
        var tb = mach_timebase_info_data_t()
        guard mach_timebase_info(&tb) == 0, tb.denom != 0 else { return nil }
        let nanos = UInt64((Double(hostTicks) * Double(tb.numer) / Double(tb.denom)).rounded())
        return at(uptimeNanos: nanos)
    }

    public func at(uptimeNanos: UInt64) -> Double? {
        uptimeNanos >= start ? Double(uptimeNanos - start) / 1e9 : nil
    }
}

/// Reduced event observed by the listen-only `UserInputTap`.
public struct ObservedInput: Equatable, Sendable {
    public enum Kind: String, Sendable {
        case keyDown, keyUp, flagsChanged, mouseDown, mouseUp, mouseMove, mouseDrag, scroll
    }

    public var kind: Kind
    public var keyCode: UInt16?
    public var userData: Int64
    public var time: Double

    public init(kind: Kind, keyCode: UInt16? = nil, userData: Int64 = 0, time: Double) {
        self.kind = kind
        self.keyCode = keyCode
        self.userData = userData
        self.time = time
    }

    public var isOurs: Bool { userData == Ctrl.eventTag }
}

/// Notices when the user presses Esc twice, and when they last did something themselves. Ignores what ctrl types and clicks.
public struct InputWatcher: Sendable {
    private static let escapePairSeconds = 1.0
    private var lastEscape: Double?
    /// When the user last typed, clicked, dragged or scrolled. Moving the mouse changes nothing, and modifier keys
    /// include the one held to talk.
    public private(set) var lastDeliberate: Double?

    public init() {}

    /// Returns true for the second Esc of a pair, which stops everything.
    public mutating func observe(_ e: ObservedInput) -> Bool {
        guard !e.isOurs else { return false }
        switch e.kind {
        case .keyDown, .mouseDown, .mouseDrag, .scroll: lastDeliberate = e.time
        case .keyUp, .mouseUp, .mouseMove, .flagsChanged: return false
        }
        guard e.kind == .keyDown, e.keyCode == Keys.escapeKeyCode else { return false }
        if let last = lastEscape, e.time - last <= Self.escapePairSeconds {
            lastEscape = nil
            return true
        }
        lastEscape = e.time
        return false
    }

    public func idleSeconds(now: Double) -> Double {
        lastDeliberate.map { now - $0 } ?? .infinity
    }
}
