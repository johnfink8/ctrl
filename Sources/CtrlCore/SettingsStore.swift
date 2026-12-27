import Foundation

public protocol ConfigBacking: Sendable {
    func readData(forKey key: String) -> Data?
    func writeData(_ data: Data?, forKey key: String)
}

public final class UserDefaultsConfigBacking: ConfigBacking, @unchecked Sendable {
    public static let suiteName = "com.ctrl.app"

    private let defaults: UserDefaults
    private let lock = NSLock()

    public init(suiteName: String = UserDefaultsConfigBacking.suiteName) {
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

/// Keeps nothing after the test ends (never creates `~/Library/Preferences/*.plist`).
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

/// One half's settings. `init()` gives the defaults, and a missing field keeps its default when decoding, so settings
/// saved by another version of ctrl still load.
public protocol StoredSettings: Codable, Equatable, Sendable {
    static var storageKey: String { get }
    init()
}

extension KeyedDecodingContainer {
    func read<Value: Decodable>(_ key: Key, into value: inout Value) throws {
        if let saved = try decodeIfPresent(Value.self, forKey: key) { value = saved }
    }
}

public typealias HostSettingsStore = SettingsStore<HostSettings>
public typealias ClientSettingsStore = SettingsStore<ClientSettings>

/// Keeps one half's settings in macOS `UserDefaults`, their only source: there are no configuration files or variables.
public final class SettingsStore<Settings: StoredSettings>: @unchecked Sendable {
    /// Holds the settings of both halves together, for a half that has not saved its own yet. Never written.
    private static var sharedKey: String { "ctrl.config.v1" }
    private static var corruptBackupKey: String { Settings.storageKey + ".corrupt_backup" }

    private let backing: any ConfigBacking
    private let lock = NSLock()
    private var loadError: String?
    public var lastLoadError: String? { lock.withLock { loadError } }

    public init(backing: any ConfigBacking = UserDefaultsConfigBacking()) {
        self.backing = backing
    }

    public func load() -> Settings {
        var settings = Settings()
        var problem: String?
        if let data = backing.readData(forKey: Settings.storageKey) ?? backing.readData(forKey: Self.sharedKey) {
            do {
                settings = try JSONDecoder().decode(Settings.self, from: data)
            } catch {
                // Kept, because the next save replaces what could not be read.
                backing.writeData(data, forKey: Self.corruptBackupKey)
                problem = "\(error)"
                CtrlLogger.shared.error("config", "Could not read the saved settings, so ctrl starts with the defaults: \(error)")
            }
        }
        lock.withLock { loadError = problem }
        return settings
    }

    public func corruptBackupData() -> Data? {
        backing.readData(forKey: Self.corruptBackupKey)
    }

    public func save(_ settings: Settings) throws {
        backing.writeData(try JSONEncoder().encode(settings), forKey: Settings.storageKey)
    }

    @discardableResult
    public func update(_ mutate: (inout Settings) -> Void) throws -> Settings {
        var current = load()
        mutate(&current)
        try save(current)
        return current
    }
}
