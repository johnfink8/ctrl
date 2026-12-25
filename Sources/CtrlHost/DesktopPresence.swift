import CtrlSystem

/// The keyboard and mouse of a machine that runs only the core. Needs Accessibility.
@MainActor
public final class DesktopPresence {
    private let tap = UserInputTap()
    public private(set) var isWatching = false
    /// Esc Esc on the machine being controlled.
    public var onKillSwitch: () -> Void = {}

    public var presence: any UserPresence { tap }

    public init() {
        tap.onKillSwitch = { [weak self] in MainActor.assumeIsolated { self?.onKillSwitch() } }
    }

    /// Returns false until Accessibility is granted. Safe to call again.
    @discardableResult
    public func start() -> Bool {
        if !isWatching { isWatching = tap.start() }
        return isWatching
    }

    public func stop() {
        tap.stop()
        isWatching = false
    }
}

extension UserInputTap: UserPresence {}
