import CtrlCore
import Foundation

/// What a command prints, kept in two files while it runs, so that all of it can be read at any time.
public final class CommandOutput: @unchecked Sendable {
    /// More than this in one result is shortened in the middle. About 8,000 tokens.
    static let resultLimit = 30_000
    /// A look at a running command shows at most this much, the newest.
    static let lookLimit = 10_000
    /// A command that prints without end must not fill the disk.
    static let fileLimit = 200_000_000
    static let folder = URL(fileURLWithPath: "/tmp/ctrl-output", isDirectory: true)

    /// What one stream has printed since the last look.
    public struct News: Equatable, Sendable {
        public var text: String
        /// Bytes that came before `text` and are not in it.
        public var skipped: Int
    }

    public struct Look: Equatable, Sendable {
        public var out: News
        public var err: News
        public var isEmpty: Bool { out.text.isEmpty && err.text.isEmpty }
    }

    final class Stream: @unchecked Sendable {
        let file: URL
        private let lock = NSLock()
        private let writer: FileHandle
        private var printed = 0
        private var lookedAt = 0
        private var last: Date?

        fileprivate init(file: URL) throws {
            self.file = file
            let descriptor = open(file.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            writer = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        }

        var size: Int { lock.withLock { printed } }
        var lastPrinted: Date? { lock.withLock { last } }

        func append(_ data: Data) {
            lock.withLock {
                last = Date()
                let room = CommandOutput.fileLimit - printed
                if room > 0 {
                    do {
                        try writer.write(contentsOf: data.prefix(room))
                    } catch {
                        CtrlLogger.shared.error("command", "Could not write to \(file.path): \(error)")
                    }
                }
                printed += data.count
            }
        }

        func bytes(from start: Int, to end: Int) -> Data {
            guard end > start, let reader = FileHandle(forReadingAtPath: file.path) else { return Data() }
            defer { try? reader.close() }
            do {
                try reader.seek(toOffset: UInt64(start))
                return try reader.read(upToCount: end - start) ?? Data()
            } catch {
                CtrlLogger.shared.error("command", "Could not read \(file.path): \(error)")
                return Data()
            }
        }

        func news(limit: Int) -> News {
            let (from, to) = lock.withLock {
                defer { lookedAt = printed }
                return (lookedAt, min(printed, CommandOutput.fileLimit))
            }
            let start = max(from, to - limit)
            return News(text: CommandOutput.text(bytes(from: start, to: to)), skipped: max(0, start - from))
        }

        /// All of it, or the beginning and the end with a note of where the rest is.
        func result() -> (text: String, truncated: Bool) {
            let size = min(self.size, CommandOutput.fileLimit)
            guard size > CommandOutput.resultLimit else {
                let all = bytes(from: 0, to: size)
                return (CommandOutput.text(all), CommandOutput.isBinary(all))
            }
            let head = bytes(from: 0, to: CommandOutput.resultLimit * 2 / 3)
            let tail = bytes(from: size - CommandOutput.resultLimit / 3, to: size)
            if CommandOutput.isBinary(head) || CommandOutput.isBinary(tail) { return (CommandOutput.binaryNote(size), true) }
            let left = size - head.count - tail.count
            return ("""
            \(CommandOutput.text(head))
            … [\(left) bytes left out here. All of it is in \(file.path), for run_command to search or read in parts.] …
            \(CommandOutput.text(tail))
            """, true)
        }
    }

    let out: Stream
    let err: Stream

    public init() throws {
        let files = FileManager.default
        try files.createDirectory(at: Self.folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let name = UUID().uuidString.prefix(8).lowercased()
        out = try Stream(file: Self.folder.appendingPathComponent("\(name).out.txt"))
        err = try Stream(file: Self.folder.appendingPathComponent("\(name).err.txt"))
    }

    public var lastPrinted: Date? { [out.lastPrinted, err.lastPrinted].compactMap { $0 }.max() }
    /// Bytes.
    public var printed: Int { out.size + err.size }
    public var files: (out: URL, err: URL) { (out.file, err.file) }

    public func add(_ text: String, isError: Bool = false) { (isError ? err : out).append(Data(text.utf8)) }

    public func look() -> Look {
        Look(out: out.news(limit: Self.lookLimit), err: err.news(limit: Self.lookLimit))
    }

    /// Removes the files, unless a result refers to them.
    func finish() {
        for stream in [out, err] where stream.size <= Self.resultLimit {
            do {
                try FileManager.default.removeItem(at: stream.file)
            } catch {
                CtrlLogger.shared.warn("command", "Could not remove \(stream.file.path): \(error)")
            }
        }
    }

    /// Removes output that nobody can still be working with.
    public static func removeOld(now: Date = Date()) {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for file in files {
            guard let changed = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  now.timeIntervalSince(changed) > 7 * 86_400 else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }

    static func text(_ data: Data) -> String {
        isBinary(data) ? binaryNote(data.count) : String(decoding: data, as: UTF8.self)
    }

    fileprivate static func binaryNote(_ count: Int) -> String { "[Binary output suppressed: \(count) bytes]" }

    /// NUL bytes, or many other control characters, which JSON would turn into six characters each.
    static func isBinary(_ data: Data) -> Bool {
        let sample = data.prefix(4096)
        guard !sample.isEmpty else { return false }
        if sample.contains(0) { return true }
        let controls = sample.count { $0 < 0x20 && ![0x09, 0x0A, 0x0D, 0x1B].contains($0) }
        return Double(controls) / Double(sample.count) > 0.20
    }
}
