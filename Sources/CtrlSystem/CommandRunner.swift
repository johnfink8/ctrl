import CtrlCore
import Darwin
import Foundation

public struct CommandRunResult: Codable, Equatable, Sendable {
    public var ok: Bool
    public var exitCode: Int
    public var terminatedBySignal: Int?
    public var stdout: String
    public var stderr: String
    public var stdoutTruncated: Bool
    public var stderrTruncated: Bool
    public var backgroundProcessesRunning: Bool
    public var timedOut: Bool
    public var cancelled: Bool
    public var durationMs: Double
    public var cwd: String
    public var error: String?

    public init(
        ok: Bool,
        exitCode: Int,
        terminatedBySignal: Int? = nil,
        stdout: String = "",
        stderr: String = "",
        stdoutTruncated: Bool = false,
        stderrTruncated: Bool = false,
        backgroundProcessesRunning: Bool = false,
        timedOut: Bool = false,
        cancelled: Bool = false,
        durationMs: Double = 0,
        cwd: String = "",
        error: String? = nil
    ) {
        self.ok = ok
        self.exitCode = exitCode
        self.terminatedBySignal = terminatedBySignal
        self.stdout = stdout
        self.stderr = stderr
        self.stdoutTruncated = stdoutTruncated
        self.stderrTruncated = stderrTruncated
        self.backgroundProcessesRunning = backgroundProcessesRunning
        self.timedOut = timedOut
        self.cancelled = cancelled
        self.durationMs = durationMs
        self.cwd = cwd
        self.error = error
    }
}

/// Executes local macOS shell commands via `/usr/bin/sandbox-exec` + `/bin/zsh -c` with:
/// - Allow-default Seatbelt write protection on ctrl's own state (`~/.ctrl`, `~/Library/Application Support/ctrl`,
///   `~/Library/Preferences/com.ctrl.app.plist`) so shell commands can never plant skills or tamper with settings
/// - Default empty scratch working directory (`/tmp/ctrl-scratch`) instead of `$HOME` to prevent accidental `rm -rf *` wipes
/// - Enriched PATH (so GUI-launched `Ctrl.app` finds `/opt/homebrew/bin`, `~/.local/bin`, etc.)
/// - Bounded head+tail stdout/stderr capture with binary-output suppression (never deadlocks pipes or balloons JSON)
/// - Process-group (`killpg`) timeout + non-blocking Swift Task cancellation handling backgrounded children cleanly
/// - Signal crash reporting (`terminationReason == .uncaughtSignal`)
public enum CommandRunner {
    public static let defaultTimeoutSeconds = 30
    public static let minTimeoutSeconds = 1
    public static let maxTimeoutSeconds = 120
    public static let headBytesCap = 8_000
    public static let tailBytesCap = 4_000
    /// Grace period to wait for stdout/stderr EOF after the shell itself exits cleanly
    /// (prevents `foo &` background children from blocking the turn indefinitely).
    public static let postExitPipeGraceMs = 350

    public static var defaultScratchDirectoryURL: URL {
        URL(fileURLWithPath: "/tmp/ctrl-scratch", isDirectory: true)
    }

    public static func defaultProtectedWritePaths() -> (subpaths: [String], prefixes: [String]) {
        let home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().standardizedFileURL
        let ctrlDir = home.appendingPathComponent(".ctrl", isDirectory: true).resolvingSymlinksInPath().standardizedFileURL.path
        let appSupportDir = home.appendingPathComponent("Library/Application Support/ctrl", isDirectory: true).resolvingSymlinksInPath().standardizedFileURL.path
        let prefsPrefix = home.appendingPathComponent("Library/Preferences/com.ctrl.app.plist").resolvingSymlinksInPath().standardizedFileURL.path
        return (subpaths: [ctrlDir, appSupportDir], prefixes: [prefsPrefix])
    }

    public static func run(
        command rawCommand: String,
        cwd rawCwd: String? = nil,
        timeoutSeconds rawTimeout: Int = defaultTimeoutSeconds,
        dryRun: Bool = false,
        extraProtectedSubpaths: [String] = []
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
            let scratch = defaultScratchDirectoryURL
            do {
                try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            } catch {
                return CommandRunResult(
                    ok: false,
                    exitCode: -1,
                    cwd: scratch.path,
                    error: "Failed to prepare default scratch directory '\(scratch.path)': \(error.localizedDescription)"
                )
            }
            resolvedCwd = scratch.path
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

        let sandboxExecPath = "/usr/bin/sandbox-exec"
        guard FileManager.default.isExecutableFile(atPath: sandboxExecPath) else {
            return CommandRunResult(
                ok: false,
                exitCode: -1,
                durationMs: elapsedMs(since: startNanos),
                cwd: resolvedCwd,
                error: "Required macOS sandbox helper not found at \(sandboxExecPath)."
            )
        }

        let profile = buildSeatbeltProfile(extraProtectedSubpaths: extraProtectedSubpaths)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: sandboxExecPath)
        proc.arguments = ["-p", profile, "/bin/zsh", "-c", command]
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
                error: "Failed to launch sandboxed /bin/zsh: \(error.localizedDescription)"
            )
        }

        // Capture PID & child process group immediately while `proc` is running so `killpg` works
        // even after the top-level shell exits while a backgrounded child is still alive (#2).
        let childPID = proc.processIdentifier
        let rawPGID = getpgid(childPID)
        let ownPGID = getpgrp()
        let isolatedPGID: pid_t? = (rawPGID > 0 && rawPGID != ownPGID) ? rawPGID : nil
        state.recordStarted(pid: childPID, isolatedPGID: isolatedPGID)

        // Close parent's write ends immediately so EOF arrives cleanly when child(ren) exit.
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()

        let timeoutTask = Task.detached {
            try? await Task.sleep(nanoseconds: UInt64(timeout) * 1_000_000_000)
            guard !Task.isCancelled else { return }
            state.markTimedOutAndTerminate()
        }

        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                state.attachContinuation(cont, ioGroup: ioGroup)
                proc.terminationHandler = { _ in
                    state.handleProcessTerminated()
                }
                if !proc.isRunning {
                    state.handleProcessTerminated()
                }
            }
        } onCancel: {
            // Non-blocking: sends SIGTERM immediately and schedules SIGKILL off-thread so
            // `cancelAllTurns` / `releaseHeldInput` is never stalled by 350ms (#9).
            state.markCancelledAndTerminate()
        }

        timeoutTask.cancel()
        state.markRunFinished()

        let outRes = outBuf.render()
        let errRes = errBuf.render()
        let timedOut = state.wasTimedOut
        let cancelled = state.wasCancelled
        let bgRunning = state.hasBackgroundProcessesRunning
        let exitCode = Int(proc.terminationStatus)
        let crashedSignal: Int? = (proc.terminationReason == .uncaughtSignal) ? exitCode : nil
        let duration = elapsedMs(since: startNanos)

        let errorMsg: String?
        if cancelled {
            errorMsg = "Command cancelled."
        } else if timedOut {
            errorMsg = "Command timed out after \(timeout)s."
        } else if let sig = crashedSignal {
            errorMsg = "Command terminated by signal \(sig)."
        } else if exitCode != 0 {
            errorMsg = "Command exited with status \(exitCode)."
        } else {
            errorMsg = nil
        }

        return CommandRunResult(
            ok: exitCode == 0 && crashedSignal == nil && !timedOut && !cancelled,
            exitCode: exitCode,
            terminatedBySignal: crashedSignal,
            stdout: outRes.text,
            stderr: errRes.text,
            stdoutTruncated: outRes.truncated,
            stderrTruncated: errRes.truncated,
            backgroundProcessesRunning: bgRunning,
            timedOut: timedOut,
            cancelled: cancelled,
            durationMs: duration,
            cwd: resolvedCwd,
            error: errorMsg
        )
    }

    /// Builds an allow-default Seatbelt profile denying writes to ctrl's own config, skills, and DB paths.
    /// Finding #6: Explicitly permits read-only setuid system inspection binaries (`/bin/ps`, `/usr/bin/top`)
    /// with `(with no-sandbox)` so macOS does not fail them with `EPERM` inside the sandbox.
    public static func buildSeatbeltProfile(extraProtectedSubpaths: [String] = []) -> String {
        let defaults = defaultProtectedWritePaths()
        var clauses: [String] = []
        var seenSubpaths = Set<String>()
        for raw in defaults.subpaths + extraProtectedSubpaths {
            let resolved = resolveKernelPath(raw)
            guard !resolved.isEmpty, seenSubpaths.insert(resolved).inserted else { continue }
            clauses.append("(subpath \"\(escapeSBPL(resolved))\")")
        }
        for rawPrefix in defaults.prefixes {
            let resolved = resolveKernelPath(rawPrefix)
            guard !resolved.isEmpty else { continue }
            clauses.append("(prefix \"\(escapeSBPL(resolved))\")")
        }
        return """
        (version 1)
        (allow default)
        (allow process-exec (with no-sandbox) (literal "/bin/ps") (literal "/usr/bin/top"))
        (deny file-write* \(clauses.joined(separator: " ")))
        """
    }

    /// Resolves the TRUE kernel path using Darwin `realpath` (unlike `URL.resolvingSymlinksInPath()`,
    /// which strips `/private` back off `/private/var` and `/private/tmp` and breaks macOS Seatbelt rules).
    /// For paths that don't exist yet, resolves the nearest existing ancestor and re-appends the tail.
    private static func resolveKernelPath(_ raw: String) -> String {
        let std = URL(fileURLWithPath: raw).standardizedFileURL
        if let cPath = Darwin.realpath(std.path, nil) {
            defer { Darwin.free(cPath) }
            return String(cString: cPath)
        }
        var probe = std
        var tail: [String] = []
        while probe.path != "/" {
            tail.append(probe.lastPathComponent)
            probe = probe.deletingLastPathComponent()
            if let cPath = Darwin.realpath(probe.path, nil) {
                defer { Darwin.free(cPath) }
                var base = URL(fileURLWithPath: String(cString: cPath))
                for comp in tail.reversed() {
                    base.appendPathComponent(comp)
                }
                return base.path
            }
        }
        return std.path
    }

    private static func escapeSBPL(_ path: String) -> String {
        path
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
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

    /// Non-blocking termination of the child process group (via `killpg`) plus any descendants via `proc_listchildpids`.
    /// Sends `SIGTERM` immediately on the caller thread and runs the 0.35 s grace + `SIGKILL` escalation
    /// asynchronously on a background queue so `onCancel` never stalls `cancelAllTurns` (#2, #9).
    fileprivate static func terminateProcessGroupAsync(rootPID: pid_t, isolatedPGID: pid_t?) {
        guard rootPID > 0 else { return }
        let descendants = collectDescendants(of: rootPID)
        let targets = descendants + [rootPID]

        if let pgid = isolatedPGID, pgid > 0 {
            _ = Darwin.killpg(pgid, SIGTERM)
        }
        for pid in targets {
            _ = Darwin.kill(pid, SIGTERM)
        }

        DispatchQueue.global(qos: .userInitiated).async {
            let deadline = Date().addingTimeInterval(0.35)
            while Date() < deadline {
                let pgidAlive = isolatedPGID.map { Darwin.killpg($0, 0) == 0 } ?? false
                let anyTargetAlive = targets.contains { Darwin.kill($0, 0) == 0 }
                if !pgidAlive && !anyTargetAlive {
                    return
                }
                usleep(20_000)
            }
            if let pgid = isolatedPGID, pgid > 0 {
                _ = Darwin.killpg(pgid, SIGKILL)
            }
            // Re-walk once in case a child spawned another process before SIGTERM landed.
            let finalTargets = Set(targets + collectDescendants(of: rootPID))
            for pid in finalTargets where Darwin.kill(pid, 0) == 0 {
                _ = Darwin.kill(pid, SIGKILL)
            }
        }
    }

    /// Note: on macOS Darwin, `proc_listchildpids` returns the NUMBER of PIDs (NOT bytes!).
    fileprivate static func collectDescendants(of rootPID: pid_t) -> [pid_t] {
        var visited = Set<pid_t>()
        func walk(_ pid: pid_t) -> [pid_t] {
            guard visited.insert(pid).inserted else { return [] }
            var buf = [pid_t](repeating: 0, count: 128)
            let returned = proc_listchildpids(pid, &buf, Int32(buf.count * MemoryLayout<pid_t>.size))
            guard returned > 0 else { return [] }
            let count = min(Int(returned), buf.count)
            var all: [pid_t] = []
            for child in buf.prefix(count) where child > 0 && child != pid {
                all.append(contentsOf: walk(child))
                all.append(child)
            }
            return all
        }
        return walk(rootPID)
    }

    private static func elapsedMs(since startNanos: UInt64) -> Double {
        (Double(DispatchTime.now().uptimeNanoseconds &- startNanos) / 1_000_000.0 * 10).rounded() / 10
    }
}

private final class ProcessRunState: @unchecked Sendable {
    private let lock = NSLock()
    private let process: Process
    private var rootPID: pid_t = 0
    private var isolatedPGID: pid_t? = nil
    private var timedOut = false
    private var cancelled = false
    private var runFinished = false
    private var processExited = false
    private var backgroundProcessesRunning = false
    private var resumed = false
    private var continuation: CheckedContinuation<Void, Never>?
    private var ioGroup: DispatchGroup?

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

    var hasBackgroundProcessesRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return backgroundProcessesRunning
    }

    func recordStarted(pid: pid_t, isolatedPGID: pid_t?) {
        lock.lock()
        self.rootPID = pid
        self.isolatedPGID = isolatedPGID
        lock.unlock()
    }

    func attachContinuation(_ cont: CheckedContinuation<Void, Never>, ioGroup: DispatchGroup) {
        lock.lock()
        self.continuation = cont
        self.ioGroup = ioGroup
        let alreadyExited = processExited
        lock.unlock()
        if alreadyExited {
            beginPostExitDrain()
        }
    }

    func markRunFinished() {
        lock.lock()
        runFinished = true
        lock.unlock()
    }

    func handleProcessTerminated() {
        lock.lock()
        if processExited {
            lock.unlock()
            return
        }
        processExited = true
        let hasCont = continuation != nil
        lock.unlock()
        if hasCont {
            beginPostExitDrain()
        }
    }

    func markTimedOutAndTerminate() {
        let pid: pid_t
        let pgid: pid_t?
        lock.lock()
        if runFinished || resumed {
            lock.unlock()
            return
        }
        timedOut = true
        pid = rootPID
        pgid = isolatedPGID
        lock.unlock()
        CommandRunner.terminateProcessGroupAsync(rootPID: pid, isolatedPGID: pgid)
        scheduleAbortFallbackResume()
    }

    func markCancelledAndTerminate() {
        let pid: pid_t
        let pgid: pid_t?
        lock.lock()
        if runFinished || resumed {
            lock.unlock()
            return
        }
        cancelled = true
        pid = rootPID
        pgid = isolatedPGID
        lock.unlock()
        CommandRunner.terminateProcessGroupAsync(rootPID: pid, isolatedPGID: pgid)
        scheduleAbortFallbackResume()
    }

    private func beginPostExitDrain() {
        lock.lock()
        guard let group = ioGroup else {
            lock.unlock()
            return
        }
        let wasAborted = timedOut || cancelled
        let pgid = isolatedPGID
        let root = rootPID
        lock.unlock()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let waitMs = wasAborted ? 500 : CommandRunner.postExitPipeGraceMs
            let waitRes = group.wait(timeout: .now() + .milliseconds(waitMs))
            guard let self else { return }
            if !wasAborted {
                // Finding #14: Detect BOTH pipe-holding background children AND quiet background
                // children (`sleep 3 >/dev/null 2>&1 &`) via live process-group check (`kill(-pgid, 0)`).
                let hasQuietBg: Bool = {
                    if let pgid, pgid > 0 {
                        // A live process remaining in the isolated process group responds to kill(-pgid, 0).
                        if Darwin.kill(-pgid, 0) == 0 || errno == EPERM {
                            return true
                        }
                    }
                    if root > 0 && !CommandRunner.collectDescendants(of: root).isEmpty {
                        return true
                    }
                    return false
                }()
                if waitRes == .timedOut || hasQuietBg {
                    self.lock.lock()
                    if !self.timedOut && !self.cancelled {
                        self.backgroundProcessesRunning = true
                    }
                    self.lock.unlock()
                }
            }
            self.resumeContinuationOnce()
        }
    }

    private func scheduleAbortFallbackResume() {
        // Even if the shell exited earlier and a background child held stdout open, guarantee
        // timeout/cancel resumes within 0.55 s once killpg has fired (#2).
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(550)) { [weak self] in
            self?.resumeContinuationOnce()
        }
    }

    private func resumeContinuationOnce() {
        lock.lock()
        guard !resumed, let cont = continuation else {
            lock.unlock()
            return
        }
        resumed = true
        continuation = nil
        lock.unlock()
        cont.resume()
    }
}

/// Bounded head + tail byte collector with binary-output suppression so giant or binary stdout/stderr
/// streams never blow memory, deadlock pipes, or balloon JSON output (#9).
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
        guard totalBytes > 0 else { return ("", false) }

        if Self.looksBinary(head) || Self.looksBinary(tail) {
            return ("[Binary output suppressed: \(totalBytes) bytes]", true)
        }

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

    /// Detects NUL bytes or high ratio (>20%) of non-printable control bytes so binary output
    /// never expands 6x into `\u0000` JSON escapes.
    private static func looksBinary(_ data: Data) -> Bool {
        guard !data.isEmpty else { return false }
        let sample = data.prefix(4096)
        var controlCount = 0
        for b in sample {
            if b == 0 { return true }
            if b < 0x20 && b != 0x09 && b != 0x0A && b != 0x0D && b != 0x1B {
                controlCount += 1
            }
        }
        return Double(controlCount) / Double(sample.count) > 0.20
    }
}
