import Foundation

/// Settings-only configuration store backed by macOS `UserDefaults`.
/// Enforces the single-source-of-truth rule: zero hand-written config files and zero env vars.
public final class CtrlConfigStore: @unchecked Sendable {
    public static let suiteName = "com.ctrl.app"
    private static let configKey = "ctrl.config.v1"

    private let defaults: UserDefaults
    private let lock = NSLock()

    public init(defaults: UserDefaults? = nil) {
        self.defaults = defaults ?? UserDefaults(suiteName: Self.suiteName) ?? .standard
    }

    public func load() -> CtrlConfig {
        lock.lock()
        defer { lock.unlock() }
        guard let data = defaults.data(forKey: Self.configKey) else {
            return CtrlConfig()
        }
        do {
            return try JSONDecoder().decode(CtrlConfig.self, from: data)
        } catch {
            CtrlLogger.shared.error("config", "Failed to decode saved CtrlConfig, falling back to defaults: \(error)")
            return CtrlConfig()
        }
    }

    public func save(_ config: CtrlConfig) throws {
        let data = try JSONEncoder().encode(config)
        lock.lock()
        defaults.set(data, forKey: Self.configKey)
        lock.unlock()
    }

    @discardableResult
    public func update(_ mutate: (inout CtrlConfig) -> Void) throws -> CtrlConfig {
        var current = load()
        mutate(&current)
        try save(current)
        return current
    }

    public func reset() {
        lock.lock()
        defaults.removeObject(forKey: Self.configKey)
        lock.unlock()
    }
}
