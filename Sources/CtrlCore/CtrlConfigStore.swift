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
    private static let corruptBackupKey = "ctrl.config.v1.corrupt_backup"

    private let backing: ConfigBacking
    private let lock = NSLock()
    public private(set) var lastLoadError: String?

    public init(backing: ConfigBacking = UserDefaultsConfigBacking()) {
        self.backing = backing
    }

    public func load() -> CtrlConfig {
        guard let data = backing.readData(forKey: Self.configKey) else {
            lock.withLock { lastLoadError = nil }
            return CtrlConfig()
        }
        do {
            let decoded = try JSONDecoder().decode(CtrlConfig.self, from: data)
            lock.withLock { lastLoadError = nil }
            return decoded
        } catch {
            // M6: Preserve corrupt raw config under backup key so a subsequent save never destroys it.
            backing.writeData(data, forKey: Self.corruptBackupKey)
            lock.withLock { lastLoadError = "\(error)" }
            CtrlLogger.shared.error("config", "Failed to decode saved CtrlConfig (backed up raw bytes): \(error)")
            return CtrlConfig()
        }
    }

    public func corruptBackupData() -> Data? {
        backing.readData(forKey: Self.corruptBackupKey)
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
