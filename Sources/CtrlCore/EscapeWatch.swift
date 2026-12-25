/// Notices Esc and Esc Esc from regular readings of whether the key is down.
public struct EscapeWatch: Sendable {
    public enum Press: Equatable, Sendable {
        case once
        /// The second within a second, which stops everything.
        case twice
    }

    private static let pairSeconds = 1.0
    /// Nil until the first reading, so an Esc already down before that does not count.
    private var wasDown: Bool?
    private var lastPress: Double?

    public init() {}

    /// Whether a second Esc would still make a pair.
    public func awaitsSecond(at now: Double) -> Bool {
        lastPress.map { now - $0 <= Self.pairSeconds } ?? false
    }

    public mutating func read(isDown: Bool, at now: Double) -> Press? {
        defer { wasDown = isDown }
        guard isDown, wasDown == false else { return nil }
        if awaitsSecond(at: now) {
            lastPress = nil
            return .twice
        }
        lastPress = now
        return .once
    }
}
