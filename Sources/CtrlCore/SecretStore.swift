import Foundation
import Security

/// Named credential slots stored outside `HostSettings` / `UserDefaults` so API keys
/// never land in plaintext preference plists, logs, or traces.
public enum SecretKey: String, CaseIterable, Equatable, Sendable {
    case inferenceAPIKey = "inference_api_key"
    case sttAPIKey = "stt_api_key"
    case ttsAPIKey = "tts_api_key"
}

public enum SecretStoreError: Error, LocalizedError, Equatable, CustomStringConvertible, Sendable {
    case keychain(operation: String, status: OSStatus)
    case invalidUTF8(SecretKey)
    case invalidServer(URL)

    public var errorDescription: String? { description }

    public var description: String {
        switch self {
        case .keychain(let operation, let status):
            let msg = SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)"
            return "Keychain \(operation) failed (\(status)): \(msg)"
        case .invalidUTF8(let key):
            return "Stored secret '\(key.rawValue)' is not valid UTF-8."
        case .invalidServer(let url):
            return "'\(url.absoluteString)' is not a server address an API key can be saved for."
        }
    }
}

/// Every key is stored for one server, so a key entered for one provider is never sent to another.
public protocol SecretStore: Sendable {
    func read(_ key: SecretKey, for server: URL) throws -> String?
    func write(_ value: String?, _ key: SecretKey, for server: URL) throws
}

public extension SecretStore {
    /// The key for a speech server: its own if it has one, otherwise the inference key saved for that same server.
    func speechKey(_ key: SecretKey, for server: URL) throws -> String? {
        try read(key, for: server) ?? read(.inferenceAPIKey, for: server)
    }
}

private func account(_ key: SecretKey, _ server: URL) throws -> String {
    guard let origin = APIEndpointAuth.origin(server) else { throw SecretStoreError.invalidServer(server) }
    return "\(key.rawValue) \(origin)"
}

/// Generic password items of one service in the macOS Keychain, each found by its account name.
public struct KeychainItems: Sendable {
    public let service: String

    public init(service: String) {
        self.service = service
    }

    private func query(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    public func read(_ account: String) throws -> Data? {
        var query = query(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else {
            throw SecretStoreError.keychain(operation: "read", status: status)
        }
        guard let data = result as? Data else {
            throw SecretStoreError.keychain(operation: "read", status: errSecDecode)
        }
        return data
    }

    /// Saves `data`, or deletes the item when it is nil.
    public func write(_ data: Data?, _ account: String) throws {
        let query = query(account)
        guard let data else {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw SecretStoreError.keychain(operation: "delete", status: status)
            }
            return
        }
        let values: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if updateStatus == errSecSuccess { return }
        guard updateStatus == errSecItemNotFound else {
            throw SecretStoreError.keychain(operation: "update", status: updateStatus)
        }
        let addStatus = SecItemAdd(query.merging(values) { $1 } as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw SecretStoreError.keychain(operation: "add", status: addStatus)
        }
    }
}

/// macOS Keychain-backed credential store (`kSecClassGenericPassword`, service `"com.ctrl.app"`).
public final class KeychainSecretStore: SecretStore, Sendable {
    public static let defaultService = "com.ctrl.app"

    private let items: KeychainItems
    public var service: String { items.service }

    public init(service: String = KeychainSecretStore.defaultService) {
        items = KeychainItems(service: service)
    }

    public func read(_ key: SecretKey, for server: URL) throws -> String? {
        guard let data = try items.read(try account(key, server)) else { return nil }
        guard let text = String(data: data, encoding: .utf8) else { throw SecretStoreError.invalidUTF8(key) }
        return APIEndpointAuth.normalizedAPIKey(text)
    }

    public func write(_ value: String?, _ key: SecretKey, for server: URL) throws {
        try items.write(APIEndpointAuth.normalizedAPIKey(value).map { Data($0.utf8) }, try account(key, server))
    }
}

/// Reads each key from the underlying store once, so a Keychain lookup does not precede every request.
public final class CachingSecretStore: SecretStore, @unchecked Sendable {
    private let store: SecretStore
    private let lock = NSLock()
    private var values: [String: String?] = [:]

    public init(_ store: SecretStore) {
        self.store = store
    }

    public func read(_ key: SecretKey, for server: URL) throws -> String? {
        let account = try account(key, server)
        return try lock.withLock {
            if let known = values[account] { return known }
            let value = try store.read(key, for: server)
            values[account] = .some(value)
            return value
        }
    }

    public func write(_ value: String?, _ key: SecretKey, for server: URL) throws {
        let account = try account(key, server)
        try lock.withLock {
            values[account] = nil
            try store.write(value, key, for: server)
        }
    }
}

/// Zero-side-effect in-memory secret store for unit tests (never touches macOS Keychain).
public final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]

    public init() {}

    public func read(_ key: SecretKey, for server: URL) throws -> String? {
        let account = try account(key, server)
        return lock.withLock { values[account] }
    }

    public func write(_ value: String?, _ key: SecretKey, for server: URL) throws {
        let account = try account(key, server)
        lock.withLock { values[account] = APIEndpointAuth.normalizedAPIKey(value) }
    }
}

/// Pure helpers for classifying and comparing API servers.
public enum APIEndpointAuth {
    /// Trims whitespace/newlines and returns `nil` for empty strings.
    public static func normalizedAPIKey(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Returns true if `url` points at loopback, a name only a private network resolves, or a private address
    /// (RFC1918, link-local, ULA, or the range Tailscale uses).
    /// Used to bypass system HTTP proxies on local/LAN traffic while preserving system proxies for remote APIs,
    /// and to govern `ThinkingParameterStyle.auto`.
    public static func isLocalOrLANHost(_ url: URL) -> Bool {
        guard let rawHost = url.host?.trimmingCharacters(in: .whitespacesAndNewlines), !rawHost.isEmpty else {
            return false
        }
        let host = rawHost.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]."))
        if !host.contains(".") && !host.contains(":") { return true }
        if [".localhost", ".local", ".lan", ".home.arpa", ".internal", ".ts.net"].contains(where: host.hasSuffix) {
            return true
        }
        if host == "::1" || host == "0:0:0:0:0:0:0:1" {
            return true
        }
        if host.hasPrefix("fe80:") || host.hasPrefix("fc") || host.hasPrefix("fd") {
            if host.contains(":") { return true }
        }
        if let ipv4 = parseIPv4(host) {
            let (a, b, _, _) = ipv4
            if a == 127 { return true }                       // 127.0.0.0/8 loopback
            if a == 10 { return true }                        // 10.0.0.0/8 RFC1918
            if a == 172 && (16...31).contains(b) { return true } // 172.16.0.0/12 RFC1918
            if a == 192 && b == 168 { return true }           // 192.168.0.0/16 RFC1918
            if a == 169 && b == 254 { return true }           // 169.254.0.0/16 link-local
            if a == 100 && (64...127).contains(b) { return true } // 100.64.0.0/10 shared (Tailscale)
            if a == 0 { return true }                         // 0.0.0.0/8 local
        }
        return false
    }

    /// The scheme, host and port of `url`, such as `https://api.openai.com:443`, or `nil` if it is not a web address.
    public static func origin(_ url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(), !host.isEmpty else {
            return nil
        }
        return "\(scheme)://\(host):\(url.port ?? (scheme == "https" ? 443 : 80))"
    }

    public static func sameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
        guard let left = origin(lhs) else { return false }
        return left == origin(rhs)
    }

    private static func parseIPv4(_ host: String) -> (UInt8, UInt8, UInt8, UInt8)? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var octets: [UInt8] = []
        octets.reserveCapacity(4)
        for p in parts {
            guard !p.isEmpty, let v = UInt8(p) else { return nil }
            octets.append(v)
        }
        return (octets[0], octets[1], octets[2], octets[3])
    }
}
