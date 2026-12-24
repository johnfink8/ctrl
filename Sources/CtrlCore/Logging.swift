import Foundation

public enum LogLevel: String, Sendable {
    case debug = "DEBUG"
    case info = "INFO"
    case warn = "WARN"
    case error = "ERROR"
}

/// Rotating structured file logger writing to `~/Library/Logs/ctrl/ctrl.log`.
public final class CtrlLogger: @unchecked Sendable {
    public static let shared = CtrlLogger()

    public let logFileURL: URL
    public let maxBytes: UInt64
    public var enabled: Bool
    private let lock = NSLock()
    private let isoFormatter: ISO8601DateFormatter

    public init(
        logFileURL: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/ctrl/ctrl.log"),
        maxBytes: UInt64 = 5 * 1024 * 1024,
        enabled: Bool = !CtrlLogger.isRunningUnderXCTest
    ) {
        self.logFileURL = logFileURL
        self.maxBytes = maxBytes
        self.enabled = enabled
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        self.isoFormatter = fmt
    }

    public static var isRunningUnderXCTest: Bool {
        let process = ProcessInfo.processInfo.processName
        return NSClassFromString("XCTestCase") != nil || process.contains("PackageTests") || process == "swiftpm-testing-helper"
    }

    public func log(_ level: LogLevel, _ component: String, _ message: String) {
        guard enabled else { return }
        let ts = isoFormatter.string(from: Date())
        let line = "\(ts) [\(level.rawValue)] [\(component)] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }

        lock.lock()
        defer { lock.unlock() }

        let fm = FileManager.default
        let dir = logFileURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        if let attrs = try? fm.attributesOfItem(atPath: logFileURL.path),
           let size = attrs[.size] as? UInt64,
           size >= maxBytes {
            let rotated = logFileURL.appendingPathExtension("1")
            try? fm.removeItem(at: rotated)
            try? fm.moveItem(at: logFileURL, to: rotated)
        }
        if fm.fileExists(atPath: logFileURL.path), let fh = try? FileHandle(forWritingTo: logFileURL) {
            defer { try? fh.close() }
            _ = try? fh.seekToEnd()
            try? fh.write(contentsOf: data)
        } else {
            try? data.write(to: logFileURL)
        }
    }

    public func info(_ component: String, _ message: String) { log(.info, component, message) }
    public func debug(_ component: String, _ message: String) { log(.debug, component, message) }
    public func warn(_ component: String, _ message: String) { log(.warn, component, message) }
    public func error(_ component: String, _ message: String) { log(.error, component, message) }
}
