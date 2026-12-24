import CoreGraphics
import CtrlSystem
import Foundation

/// The keyboard and mouse of a machine that runs only the core. Needs Accessibility.
@MainActor
public final class DesktopPresence {
    private let tap = UserInputTap()
    private let shared: Shared
    public private(set) var isWatching = false
    /// Esc Esc on the machine being controlled.
    public var onKillSwitch: () -> Void = {}

    public var presence: any UserPresence { shared }

    /// What the core reads. The tap's callbacks run on the main thread.
    private final class Shared: UserPresence, @unchecked Sendable {
        private let lock = NSLock()
        private var _agentBusy: @Sendable () -> Bool = { false }
        private var _onUserTakeover: (@Sendable () -> Void)?

        var agentBusy: @Sendable () -> Bool {
            get { lock.withLock { _agentBusy } }
            set { lock.withLock { _agentBusy = newValue } }
        }

        var onUserTakeover: (@Sendable () -> Void)? {
            get { lock.withLock { _onUserTakeover } }
            set { lock.withLock { _onUserTakeover = newValue } }
        }

        var idleForSeconds: Double {
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
        }
    }

    public init() {
        let shared = Shared()
        self.shared = shared
        tap.agentBusy = { shared.agentBusy() }
        tap.onDecision = { [weak self] decision, _ in
            switch decision {
            case .interrupt: shared.onUserTakeover?()
            case .killAll: MainActor.assumeIsolated { self?.onKillSwitch() }
            case .ignore: break
            }
        }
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
