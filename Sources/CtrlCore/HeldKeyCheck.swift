import Foundation

/// Pure, clock-injected check that ends a Push-to-Talk press whose release the keyboard hook never reported, which can
/// happen when macOS switches the hook off or withholds key events from it.
///
/// Feed it regular readings of whether the trigger is physically down. A reading of "up" counts only after one of "down"
/// during the same press, because some remappers press keys in a way that cannot be read back. A press ends once its key
/// has been unreadable for `unreadableLimitSeconds`, so the microphone is never left open.
public struct HeldKeyCheck: Equatable, Sendable {
    public enum Verdict: Equatable, Sendable {
        case held
        case released
        case unreadableLimitReached
    }

    public static let unreadableLimitSeconds = 30.0
    /// The hook's own report of a release can be moments behind the first "up" reading, so one is not enough.
    private static let upReadingsNeeded = 2

    public private(set) var keyIsReadable = false
    private var unreadableSince = 0.0
    private var upReadings = 0

    public init() {}

    public mutating func pressBegan(at now: Double) {
        distrustReadings(at: now)
    }

    /// Call when ctrl itself typed something, which can make a held key read as up. Trust returns with the next "down".
    public mutating func distrustReadings(at now: Double) {
        keyIsReadable = false
        unreadableSince = now
        upReadings = 0
    }

    public mutating func read(isDown: Bool, at now: Double) -> Verdict {
        if isDown {
            keyIsReadable = true
            upReadings = 0
            return .held
        }
        guard keyIsReadable else {
            return now - unreadableSince >= Self.unreadableLimitSeconds ? .unreadableLimitReached : .held
        }
        upReadings += 1
        return upReadings >= Self.upReadingsNeeded ? .released : .held
    }
}
