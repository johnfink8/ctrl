import CtrlCore
import Foundation

/// Where pairings are kept. What is in here opens a core, so it is stored like a password.
public protocol LinkVault: Sendable {
    func read(_ name: String) throws -> Data?
    func write(_ data: Data?, _ name: String) throws
}

public extension LinkVault {
    func load<Value: Decodable>(_ type: Value.Type, _ name: String) throws -> Value? {
        try read(name).map { try JSONDecoder().decode(type, from: $0) }
    }

    func save(_ value: (some Encodable)?, _ name: String) throws {
        try write(value.map { try JSONEncoder().encode($0) }, name)
    }
}

public struct KeychainLinkVault: LinkVault {
    private let items: KeychainItems

    public init(service: String = KeychainSecretStore.defaultService) {
        items = KeychainItems(service: service)
    }

    public func read(_ name: String) throws -> Data? { try items.read("link \(name)") }
    public func write(_ data: Data?, _ name: String) throws { try items.write(data, "link \(name)") }
}

/// A folder only its owner can read, for command-line use, where the Keychain would ask again after every build.
public struct FileLinkVault: LinkVault {
    private let folder: URL

    public init(folder: URL) { self.folder = folder }

    private func file(_ name: String) -> URL { folder.appendingPathComponent("\(name).json") }

    public func read(_ name: String) throws -> Data? {
        let file = file(name)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        return try Data(contentsOf: file)
    }

    public func write(_ data: Data?, _ name: String) throws {
        let file = file(name)
        let files = FileManager.default
        guard let data else {
            if files.fileExists(atPath: file.path) { try files.removeItem(at: file) }
            return
        }
        try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Written under a private name first, so the contents are never readable by others, even briefly.
        let draft = folder.appendingPathComponent(".\(UUID().uuidString)")
        guard files.createFile(atPath: draft.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: draft.path])
        }
        guard rename(draft.path, file.path) == 0 else {
            let reason = String(cString: strerror(errno))
            try? files.removeItem(at: draft)
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: file.path, NSLocalizedFailureReasonErrorKey: reason])
        }
    }
}

public final class InMemoryLinkVault: LinkVault, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]

    public init() {}

    public func read(_ name: String) throws -> Data? { lock.withLock { values[name] } }
    public func write(_ data: Data?, _ name: String) throws { lock.withLock { values[name] = data } }
}
