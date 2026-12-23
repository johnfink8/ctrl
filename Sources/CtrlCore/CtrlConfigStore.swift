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

    /// Finding #8: Seatbelt-protected file under `~/.ctrl/` mirroring `excludedBundleIDs` so an unsandboxed
    /// `cfprefsd` write via `defaults write com.ctrl.app` cannot strip Excluded Apps from disk.
    public static var defaultProtectedExcludedAppsURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".ctrl/excluded-apps.json")
    }

    private let backing: ConfigBacking
    private let protectedExcludedAppsURL: URL?
    private let lock = NSLock()
    public private(set) var lastLoadError: String?

    public init(
        backing: ConfigBacking = UserDefaultsConfigBacking(),
        protectedExcludedAppsURL: URL? = nil
    ) {
        self.backing = backing
        if let explicit = protectedExcludedAppsURL {
            self.protectedExcludedAppsURL = explicit
        } else if backing is UserDefaultsConfigBacking {
            self.protectedExcludedAppsURL = Self.defaultProtectedExcludedAppsURL
        } else {
            self.protectedExcludedAppsURL = nil
        }
    }

    public func load() -> CtrlConfig {
        var config: CtrlConfig
        if let data = backing.readData(forKey: Self.configKey) {
            do {
                config = try JSONDecoder().decode(CtrlConfig.self, from: data)
                lock.withLock { lastLoadError = nil }
            } catch {
                // M6: Preserve corrupt raw config under backup key so a subsequent save never destroys it.
                backing.writeData(data, forKey: Self.corruptBackupKey)
                lock.withLock { lastLoadError = "\(error)" }
                CtrlLogger.shared.error("config", "Failed to decode saved CtrlConfig (backed up raw bytes): \(error)")
                config = CtrlConfig()
            }
        } else {
            lock.withLock { lastLoadError = nil }
            config = CtrlConfig()
        }

        // Finding #8: Enforce Seatbelt-protected Excluded Apps file as authoritative when present.
        if let url = protectedExcludedAppsURL {
            if let protectedData = try? Data(contentsOf: url),
               let protectedList = try? JSONDecoder().decode([String].self, from: protectedData) {
                config.excludedBundleIDs = protectedList
            } else {
                writeProtectedExcludedApps(config.excludedBundleIDs, to: url)
            }
        }
        return config
    }

    public func corruptBackupData() -> Data? {
        backing.readData(forKey: Self.corruptBackupKey)
    }

    public func save(_ config: CtrlConfig) throws {
        let data = try JSONEncoder().encode(config)
        backing.writeData(data, forKey: Self.configKey)
        if let url = protectedExcludedAppsURL {
            writeProtectedExcludedApps(config.excludedBundleIDs, to: url)
        }
    }

    private func writeProtectedExcludedApps(_ bundleIDs: [String], to url: URL) {
        do {
            let dir = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(bundleIDs)
            try data.write(to: url, options: .atomic)
        } catch {
            CtrlLogger.shared.warn("config", "Failed to persist protected excluded-apps mirror at \(url.path): \(error)")
        }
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
        if let url = protectedExcludedAppsURL {
            try? FileManager.default.removeItem(at: url)
        }
    }
}
