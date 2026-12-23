import Foundation

public protocol ConfigBacking: Sendable {
    func readData(forKey key: String) -> Data?
    func writeData(_ data: Data?, forKey key: String)
}

public final class UserDefaultsConfigBacking: ConfigBacking, @unchecked Sendable {
    private let defaults: UserDefaults
    private let lock = NSLock()

    public init(suiteName: String = CtrlConfigStore.suiteName) {
        self.defaults = UserDefaults(suiteName: suiteName) ?? .standard
    }

    public func readData(forKey key: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return defaults.data(forKey: key)
    }

    public func writeData(_ data: Data?, forKey key: String) {
        lock.lock()
        defer { lock.unlock() }
        if let data {
            defaults.set(data, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }
}

/// Zero-side-effect in-memory backing for unit tests (never creates `~/Library/Preferences/*.plist`).
public final class InMemoryConfigBacking: ConfigBacking, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]

    public init() {}

    public func readData(forKey key: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return storage[key]
    }

    public func writeData(_ data: Data?, forKey key: String) {
        lock.lock()
        defer { lock.unlock() }
        storage[key] = data
    }
}

/// Settings-only configuration store backed by macOS `UserDefaults` (or `InMemoryConfigBacking` in tests).
/// Enforces the single-source-of-truth rule: zero hand-written config files and zero env vars.
public final class CtrlConfigStore: @unchecked Sendable {
    public static let suiteName = "com.ctrl.app"
    private static let configKey = "ctrl.config.v1"

    private let backing: ConfigBacking

    public init(backing: ConfigBacking = UserDefaultsConfigBacking()) {
        self.backing = backing
    }

    public func load() -> CtrlConfig {
        guard let data = backing.readData(forKey: Self.configKey) else {
            return CtrlConfig()
        }
        do {
            return try JSONDecoder().decode(CtrlConfig.self, from: data)
        } catch {
            CtrlLogger.shared.error("config", "Failed to decode saved CtrlConfig: \(error)")
            return CtrlConfig()
        }
    }

    public func save(_ config: CtrlConfig) throws {
        let data = try JSONEncoder().encode(config)
        backing.writeData(data, forKey: Self.configKey)
    }

    @discardableResult
    public func update(_ mutate: (inout CtrlConfig) -> Void) throws -> CtrlConfig {
        var current = load()
        mutate(&current)
        try save(current)
        return current
    }

    public func reset() {
        backing.writeData(nil, forKey: Self.configKey)
    }
}
