import CoreGraphics
import CtrlCore
import Foundation

/// Tracks when `ctrl` is actively posting synthetic input so our own events can never
/// accidentally approve our own confirmation UI.
public final class InjectedInput: @unchecked Sendable {
    public static let shared = InjectedInput()
    public static let grace = 0.3

    var clock: () -> Double = { ProcessInfo.processInfo.systemUptime }
    private let lock = NSLock()
    private var active = 0
    private var lastEnd = -Double.infinity

    public init() {}

    public func begin() {
        lock.lock()
        active += 1
        lock.unlock()
    }

    public func end() {
        lock.lock()
        active = max(0, active - 1)
        lastEnd = clock()
        lock.unlock()
    }

    public var posting: Bool {
        lock.lock()
        defer { lock.unlock() }
        return active > 0 || clock() - lastEnd < Self.grace
    }

    public static func isOurs(_ event: CGEvent?) -> Bool {
        event?.getIntegerValueField(.eventSourceUserData) == Ctrl.eventTag
    }
}
