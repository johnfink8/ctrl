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

/// Pressing Esc twice within `window` seconds kills all active work immediately.
public struct KillSwitch: Sendable {
    public var window: Double
    public private(set) var lastEscape: Double?
    public private(set) var reason: String?
    public var stopped: Bool { reason != nil }

    public init(window: Double = 1.0) {
        self.window = window
    }

    public mutating func onEscape(at t: Double) -> Bool {
        if let last = lastEscape, t - last >= 0, t - last <= window {
            trigger("Esc pressed twice")
            lastEscape = nil
            return true
        }
        lastEscape = t
        return false
    }

    public mutating func trigger(_ why: String) {
        if reason == nil { reason = why }
    }

    public mutating func reset() {
        reason = nil
        lastEscape = nil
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
    public var x: Double?
    public var y: Double?
    public var flags: UInt64?

    public init(
        kind: Kind,
        keyCode: UInt16? = nil,
        userData: Int64 = 0,
        time: Double,
        x: Double? = nil,
        y: Double? = nil,
        flags: UInt64? = nil
    ) {
        self.kind = kind
        self.keyCode = keyCode
        self.userData = userData
        self.time = time
        self.x = x
        self.y = y
        self.flags = flags
    }

    public var isOurs: Bool { userData == Ctrl.eventTag }
}

/// User-priority arbiter: ignores `Ctrl.eventTag` events and duplicate Karabiner `flagsChanged`
/// events, yields on deliberate user input while busy, and triggers `.killAll` on `Esc Esc`.
/// People keep using their mouse while ctrl works, so moving it is never a request to stop.
public struct InputArbiter: Sendable {
    public enum Decision: Equatable, Sendable {
        case ignore
        case interrupt
        case killAll
    }

    public var killSwitch = KillSwitch()
    public private(set) var lastUserInput: Double?
    public private(set) var lastFlags: UInt64 = 0

    public init() {}

    public mutating func observe(_ e: ObservedInput, agentBusy: Bool) -> Decision {
        if e.isOurs { return .ignore }
        if e.kind == .flagsChanged, let f = e.flags {
            let unchanged = f == lastFlags
            lastFlags = f
            if unchanged { return .ignore }
        }
        if e.kind == .keyDown, e.keyCode == Keys.escapeKeyCode {
            lastUserInput = e.time
            if killSwitch.onEscape(at: e.time) { return .killAll }
            return agentBusy ? .interrupt : .ignore
        }
        lastUserInput = e.time
        guard agentBusy else { return .ignore }
        switch e.kind {
        case .keyDown, .mouseDown, .scroll, .mouseDrag, .flagsChanged:
            return .interrupt
        case .keyUp, .mouseUp, .mouseMove:
            return .ignore
        }
    }

    public func idleFor(now: Double) -> Double {
        lastUserInput.map { now - $0 } ?? .infinity
    }
}
