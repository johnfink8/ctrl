import CtrlCore
import Darwin
import Foundation

public struct CommandRunResult: Codable, Equatable, Sendable {
    public var ok: Bool
    public var exitCode: Int
    public var stdout: String
    public var stderr: String
    public var stdoutTruncated: Bool
    public var stderrTruncated: Bool
    public var timedOut: Bool
    public var cancelled: Bool
    public var durationMs: Double
    public var cwd: String
    public var error: String?

    public init(
        ok: Bool,
        exitCode: Int,
        stdout: String = "",
        stderr: String = "",
        stdoutTruncated: Bool = false,
        stderrTruncated: Bool = false,
        timedOut: Bool = false,
        cancelled: Bool = false,
        durationMs: Double = 0,
        cwd: String = "",
        error: String? = nil
    ) {
        self.ok = ok
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.stdoutTruncated = stdoutTruncated
        self.stderrTruncated = stderrTruncated
        self.timedOut = timedOut
        self.cancelled = cancelled
        self.durationMs = durationMs
        self.cwd = cwd
        self.error = error
    }
}

/// Executes local macOS shell commands cleanly via `/bin/zsh -c` with:
/// - Enriched PATH (so GUI-launched `Ctrl.app` finds `/opt/homebrew/bin`, `~/.local/bin`, etc.)
/// - Bounded head+tail stdout/stderr capture (never deadlocks pipes or blows LLM context)
/// - Wall-clock timeout + Swift Task cancellation tearing down the entire child process tree via `proc_listchildpids`
/// - Explicit failure on missing/non-directory `cwd` (never silently falls back)
public enum CommandRunner {
    public static let defaultTimeoutSeconds = 30
    public static let minTimeoutSeconds = 1
    public static let maxTimeoutSeconds = 120
    public static let headBytesCap = 8_000
    public static let tailBytesCap = 4_000

    public static func run(
        command rawCommand: String,
        cwd rawCwd: String? = nil,
        timeoutSeconds rawTimeout: Int = defaultTimeoutSeconds,
        dryRun: Bool = false
    ) async -> CommandRunResult {
        let startNanos = DispatchTime.now().uptimeNanoseconds
        let command = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else {
            return CommandRunResult(ok: false, exitCode: -1, error: "Command cannot be empty.")
        }

        let resolvedCwd: String
        if let rawCwd, !rawCwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let expanded = (rawCwd.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded).standardizedFileURL
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
                return CommandRunResult(
                    ok: false,
                    exitCode: -1,
                    cwd: url.path,
                    error: "Working directory does not exist or is not a directory: '\(url.path)'."
                )
            }
            resolvedCwd = url.path
        } else {
            resolvedCwd = FileManager.default.homeDirectoryForCurrentUser.path
        }

        let timeout = min(max(rawTimeout, minTimeoutSeconds), maxTimeoutSeconds)

        if dryRun {
            return CommandRunResult(
                ok: true,
                exitCode: 0,
                stdout: "Dry-run: would run `/bin/zsh -c` in \(resolvedCwd): \(command)",
                durationMs: elapsedMs(since: startNanos),
                cwd: resolvedCwd
            )
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
        proc.arguments = ["-c", command]
        proc.currentDirectoryURL = URL(fileURLWithPath: resolvedCwd)
        proc.standardInput = FileHandle.nullDevice
        proc.environment = enrichedEnvironment()

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let outBuf = BoundedStreamCollector(headCap: headBytesCap, tailCap: tailBytesCap)
        let errBuf = BoundedStreamCollector(headCap: headBytesCap, tailCap: tailBytesCap)
        let state = ProcessRunState(process: proc)

        let ioGroup = DispatchGroup()
        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            Self.drainHandle(outPipe.fileHandleForReading, into: outBuf)
            ioGroup.leave()
        }
        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            Self.drainHandle(errPipe.fileHandleForReading, into: errBuf)
            ioGroup.leave()
        }

        do {
            try proc.run()
        } catch {
            try? outPipe.fileHandleForWriting.close()
            try? errPipe.fileHandleForWriting.close()
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                ioGroup.notify(queue: DispatchQueue.global(qos: .userInitiated)) {
                    cont.resume()
                }
            }
            return CommandRunResult(
                ok: false,
                exitCode: -1,
                durationMs: elapsedMs(since: startNanos),
                cwd: resolvedCwd,
                error: "Failed to launch /bin/zsh: \(error.localizedDescription)"
            )
        }

        // Close parent's write ends immediately so EOF arrives cleanly when child exits.
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()

        let timeoutTask = Task.detached {
            try? await Task.sleep(nanoseconds: UInt64(timeout) * 1_000_000_000)
            guard !Task.isCancelled else { return }
            state.markTimedOutAndTerminate()
        }

        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                proc.terminationHandler = { _ in
                    state.resumeOnce(ioGroup: ioGroup, cont: cont)
                }
                if !proc.isRunning {
                    state.resumeOnce(ioGroup: ioGroup, cont: cont)
                }
            }
        } onCancel: {
            state.markCancelledAndTerminate()
        }

        timeoutTask.cancel()

        let outRes = outBuf.render()
        let errRes = errBuf.render()
        let timedOut = state.wasTimedOut
        let cancelled = state.wasCancelled
        let exitCode = Int(proc.terminationStatus)
        let duration = elapsedMs(since: startNanos)

        let errorMsg: String?
        if cancelled {
            errorMsg = "Command cancelled."
        } else if timedOut {
            errorMsg = "Command timed out after \(timeout)s."
        } else if exitCode != 0 {
            errorMsg = "Command exited with status \(exitCode)."
        } else {
            errorMsg = nil
        }

        return CommandRunResult(
            ok: exitCode == 0 && !timedOut && !cancelled,
            exitCode: exitCode,
            stdout: outRes.text,
            stderr: errRes.text,
            stdoutTruncated: outRes.truncated,
            stderrTruncated: errRes.truncated,
            timedOut: timedOut,
            cancelled: cancelled,
            durationMs: duration,
            cwd: resolvedCwd,
            error: errorMsg
        )
    }

    /// Builds an environment inheriting the current process env with standard Homebrew/user CLI paths ensured.
    public static func enrichedEnvironment(base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var env = base
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let preferred = [
            "/opt/homebrew/bin",
            "/opt/homebrew/sbin",
            "/usr/local/bin",
            "\(home)/.local/bin",
            "\(home)/.cargo/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin",
        ]
        let existing = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        var seen = Set<String>()
        var merged: [String] = []
        for p in preferred + existing where !p.isEmpty {
            if seen.insert(p).inserted {
                merged.append(p)
            }
        }
        env["PATH"] = merged.joined(separator: ":")
        if env["HOME"] == nil || env["HOME"]?.isEmpty == true {
            env["HOME"] = home
        }
        if env["TERM"] == nil {
            env["TERM"] = "dumb"
        }
        env["GIT_TERMINAL_PROMPT"] = "0"
        return env
    }

    private static func drainHandle(_ handle: FileHandle, into collector: BoundedStreamCollector) {
        while true {
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            collector.append(chunk)
        }
        try? handle.close()
    }

    /// Recursively terminates a subprocess and all its descendants via `proc_listchildpids`.
    /// Note: on macOS Darwin, `proc_listchildpids` returns the NUMBER of PIDs (NOT bytes!).
    fileprivate static func terminateProcessTree(rootPID: pid_t) {
        guard rootPID > 0 else { return }
        var visited = Set<pid_t>()
        func collectDescendants(of pid: pid_t) -> [pid_t] {
            guard visited.insert(pid).inserted else { return [] }
            var buf = [pid_t](repeating: 0, count: 128)
            let returned = proc_listchildpids(pid, &buf, Int32(buf.count * MemoryLayout<pid_t>.size))
            guard returned > 0 else { return [] }
            let count = min(Int(returned), buf.count)
            var all: [pid_t] = []
            for child in buf.prefix(count) where child > 0 && child != pid {
                all.append(contentsOf: collectDescendants(of: child))
                all.append(child)
            }
            return all
        }
        // Kill deepest descendants FIRST so children cannot be reparented to launchd before signaling.
        let targets = collectDescendants(of: rootPID) + [rootPID]
        for pid in targets {
            _ = Darwin.kill(pid, SIGTERM)
        }
        let deadline = Date().addingTimeInterval(0.35)
        while Date() < deadline {
            if targets.allSatisfy({ Darwin.kill($0, 0) != 0 }) {
                return
            }
            usleep(20_000)
        }
        for pid in targets where Darwin.kill(pid, 0) == 0 {
            _ = Darwin.kill(pid, SIGKILL)
        }
    }

    private static func elapsedMs(since startNanos: UInt64) -> Double {
        (Double(DispatchTime.now().uptimeNanoseconds &- startNanos) / 1_000_000.0 * 10).rounded() / 10
    }
}

private final class ProcessRunState: @unchecked Sendable {
    private let lock = NSLock()
    private let process: Process
    private var timedOut = false
    private var cancelled = false
    private var resumed = false

    init(process: Process) {
        self.process = process
    }

    var wasTimedOut: Bool {
        lock.lock()
        defer { lock.unlock() }
        return timedOut
    }

    var wasCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func markTimedOutAndTerminate() {
        let pid: pid_t
        lock.lock()
        if !process.isRunning {
            lock.unlock()
            return
        }
        timedOut = true
        pid = process.processIdentifier
        lock.unlock()
        CommandRunner.terminateProcessTree(rootPID: pid)
    }

    func markCancelledAndTerminate() {
        let pid: pid_t
        lock.lock()
        if !process.isRunning {
            lock.unlock()
            return
        }
        cancelled = true
        pid = process.processIdentifier
        lock.unlock()
        CommandRunner.terminateProcessTree(rootPID: pid)
    }

    func resumeOnce(ioGroup: DispatchGroup, cont: CheckedContinuation<Void, Never>) {
        lock.lock()
        guard !resumed else {
            lock.unlock()
            return
        }
        resumed = true
        let wasAborted = timedOut || cancelled
        lock.unlock()

        if wasAborted {
            // Bound pipe drain to 0.5 s after forced kill so a detached grandchild holding an fd open can never wedge cancellation.
            DispatchQueue.global(qos: .userInitiated).async {
                _ = ioGroup.wait(timeout: .now() + .milliseconds(500))
                cont.resume()
            }
        } else {
            ioGroup.notify(queue: DispatchQueue.global(qos: .userInitiated)) {
                cont.resume()
            }
        }
    }
}

/// Bounded head + tail byte collector so giant stdout/stderr streams never blow memory or context,
/// while preserving both the opening lines and the final error lines.
private final class BoundedStreamCollector: @unchecked Sendable {
    private let lock = NSLock()
    private let headCap: Int
    private let tailCap: Int
    private var head = Data()
    private var tail = Data()
    private var totalBytes = 0

    init(headCap: Int, tailCap: Int) {
        self.headCap = headCap
        self.tailCap = tailCap
    }

    func append(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        totalBytes += chunk.count
        if head.count < headCap {
            let need = headCap - head.count
            if chunk.count <= need {
                head.append(chunk)
                return
            }
            head.append(chunk.prefix(need))
            let overflow = chunk.dropFirst(need)
            appendTail(overflow)
        } else {
            appendTail(chunk)
        }
    }

    private func appendTail(_ slice: Data.SubSequence) {
        if slice.count >= tailCap {
            tail = Data(slice.suffix(tailCap))
        } else {
            tail.append(contentsOf: slice)
            if tail.count > tailCap {
                tail.removeFirst(tail.count - tailCap)
            }
        }
    }

    func render() -> (text: String, truncated: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if totalBytes <= headCap + tailCap {
            var combined = head
            combined.append(tail)
            return (String(decoding: combined, as: UTF8.self), false)
        }
        let omitted = max(0, totalBytes - head.count - tail.count)
        let headStr = String(decoding: head, as: UTF8.self)
        let tailStr = String(decoding: tail, as: UTF8.self)
        return ("\(headStr)\n...[truncated \(omitted) bytes]...\n\(tailStr)", true)
    }
}
