import AppKit
import CtrlCore
import Darwin
import Foundation

public enum WatchKind: String, Codable, CaseIterable, Sendable {
    case timer
    case file
    case process
    case window
}

public enum WatchCondition: String, Codable, CaseIterable, Sendable {
    // Timer
    case elapsed
    // File / directory
    case exists
    case changed
    case newFile = "new_file"
    case contains
    // Process
    case exits
    // Window / AX
    case titleContains = "title_contains"
    case titleChanges = "title_changes"
    case axContains = "ax_contains"
    case axDisappears = "ax_disappears"
    case axIdle = "ax_idle"
}

public enum WatchWakeup: String, Codable, CaseIterable, Sendable {
    /// Speaks/prints the notification directly in `CtrlApp` with zero LLM tokens.
    case notify
    /// Wakes `TurnCoordinator` with the trigger event and `onTrigger` instruction.
    case agent
}

public struct WatchRequest: Codable, Equatable, Sendable {
    public var kind: WatchKind
    public var label: String
    public var target: String?
    public var condition: WatchCondition?
    public var pattern: String?
    public var delaySeconds: Int?
    public var timeoutSeconds: Int?
    public var idleSeconds: Int?
    public var wakeup: WatchWakeup
    public var onTrigger: String?

    public init(
        kind: WatchKind,
        label: String,
        target: String? = nil,
        condition: WatchCondition? = nil,
        pattern: String? = nil,
        delaySeconds: Int? = nil,
        timeoutSeconds: Int? = nil,
        idleSeconds: Int? = nil,
        wakeup: WatchWakeup = .notify,
        onTrigger: String? = nil
    ) {
        self.kind = kind
        self.label = label
        self.target = target
        self.condition = condition
        self.pattern = pattern
        self.delaySeconds = delaySeconds
        self.timeoutSeconds = timeoutSeconds
        self.idleSeconds = idleSeconds
        self.wakeup = wakeup
        self.onTrigger = onTrigger
    }
}

public struct WatchSummary: Codable, Equatable, Sendable {
    public var id: String
    public var kind: WatchKind
    public var condition: WatchCondition
    public var label: String
    public var target: String?
    public var pattern: String?
    public var wakeup: WatchWakeup
    public var onTrigger: String?
    public var createdAt: Double
    public var expiresAt: Double

    public init(
        id: String,
        kind: WatchKind,
        condition: WatchCondition,
        label: String,
        target: String? = nil,
        pattern: String? = nil,
        wakeup: WatchWakeup = .notify,
        onTrigger: String? = nil,
        createdAt: Double = Date().timeIntervalSince1970,
        expiresAt: Double = Date().timeIntervalSince1970 + 1800
    ) {
        self.id = id
        self.kind = kind
        self.condition = condition
        self.label = label
        self.target = target
        self.pattern = pattern
        self.wakeup = wakeup
        self.onTrigger = onTrigger
        self.createdAt = createdAt
        self.expiresAt = expiresAt
    }
}

public enum WatchEventKind: String, Codable, Equatable, Sendable {
    case triggered
    case timedOut = "timed_out"
    case failed
}

public struct WatchEvent: Equatable, Sendable {
    public var watch: WatchSummary
    public var kind: WatchEventKind
    public var detail: String
    public var matchedValue: String?
    /// True when `detail`/`matchedValue` came from external file, window, or AX content (untrusted data).
    public var carriesUntrustedContent: Bool

    public init(
        watch: WatchSummary,
        kind: WatchEventKind,
        detail: String,
        matchedValue: String? = nil,
        carriesUntrustedContent: Bool = false
    ) {
        self.watch = watch
        self.kind = kind
        self.detail = detail
        self.matchedValue = matchedValue
        self.carriesUntrustedContent = carriesUntrustedContent
    }
}

public enum WatchError: Error, CustomStringConvertible, Equatable, Sendable {
    case invalidArguments(String)
    case limitReached(max: Int)
    case notFound(String)
    case excludedApp(String)
    case targetNotFound(String)

    public var description: String {
        switch self {
        case .invalidArguments(let msg): return "Invalid watch arguments: \(msg)"
        case .limitReached(let max): return "Maximum active watches (\(max)) reached. Cancel an existing watch first."
        case .notFound(let id): return "No active watch with id '\(id)'."
        case .excludedApp(let app): return "Refused watch targeting Excluded App '\(app)'."
        case .targetNotFound(let msg): return msg
        }
    }
}

/// Pure-Swift, event-driven background monitoring subsystem (zero LLM tokens while waiting).
///
/// Supports:
/// - `timer`: wall-clock countdown (`Task.sleep`)
/// - `file`: kernel `DispatchSourceFileSystemObject` + rename-safe stat fallback (`exists`, `changed`, `new_file`, `contains`)
/// - `process`: kernel kqueue `DispatchSourceProcess` `.exit` event (`exits`)
/// - `window`: lightweight deterministic AX / CGWindowList check (`title_contains`, `title_changes`, `ax_contains`, `ax_disappears`, `ax_idle`)
public actor WatchManager {
    public static let maxActiveWatches = 16
    public static let defaultTimeoutSeconds = 1800
    public static let minTimeoutSeconds = 5
    public static let maxTimeoutSeconds = 86_400
    public static let defaultIdleSeconds = 6

    private struct ActiveWatch {
        let summary: WatchSummary
        let task: Task<Void, Never>
        let cleanup: @Sendable () -> Void
    }

    private var active: [String: ActiveWatch] = [:]
    private var eventHandler: (@Sendable (WatchEvent) -> Void)?
    /// Injectable clock/poll interval override (default 0.75 s for file fallback, 1.5 s for window checks)
    /// so unit tests stay deterministic and fast without sleeping for seconds.
    private let filePollIntervalNanos: UInt64
    private let windowPollIntervalNanos: UInt64
    private let windowProbe: (@Sendable (_ app: String, _ excludedBundleIDs: [String]) -> WindowWatchSnapshot?)?

    public struct WindowWatchSnapshot: Sendable {
        public var appName: String
        public var bundleID: String?
        public var windowTitles: [String]
        public var axText: String
        public var axTableHash: String?

        public init(appName: String, bundleID: String?, windowTitles: [String], axText: String, axTableHash: String? = nil) {
            self.appName = appName
            self.bundleID = bundleID
            self.windowTitles = windowTitles
            self.axText = axText
            self.axTableHash = axTableHash
        }
    }

    public init(
        filePollIntervalMs: Int = 500,
        windowPollIntervalMs: Int = 1500,
        windowProbe: (@Sendable (_ app: String, _ excludedBundleIDs: [String]) -> WindowWatchSnapshot?)? = nil
    ) {
        self.filePollIntervalNanos = UInt64(max(20, filePollIntervalMs)) * 1_000_000
        self.windowPollIntervalNanos = UInt64(max(20, windowPollIntervalMs)) * 1_000_000
        self.windowProbe = windowProbe
    }

    public func setEventHandler(_ handler: (@Sendable (WatchEvent) -> Void)?) {
        self.eventHandler = handler
    }

    public func listWatches() -> [WatchSummary] {
        active.values.map(\.summary).sorted { $0.createdAt < $1.createdAt }
    }

    /// Strictly validates watch arguments and Excluded Apps without starting any OS resources.
    /// Shared by both dry-run tool validation and live `createWatch`.
    public static func validateSchema(
        _ req: WatchRequest,
        excludedBundleIDs: [String] = [],
        resolvedTargetBundleID: String? = nil
    ) throws -> WatchCondition {
        let label = req.label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty else {
            throw WatchError.invalidArguments("label cannot be empty.")
        }
        if req.wakeup == .agent, (req.onTrigger?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
            throw WatchError.invalidArguments("wakeup=\"agent\" requires a non-empty on_trigger instruction.")
        }

        switch req.kind {
        case .timer:
            if let cond = req.condition, cond != .elapsed {
                throw WatchError.invalidArguments("timer watch condition must be elapsed (or omitted).")
            }
            guard let delay = req.delaySeconds, delay >= 1, delay <= Self.maxTimeoutSeconds else {
                throw WatchError.invalidArguments("timer watch requires delay_seconds in 1...\(Self.maxTimeoutSeconds).")
            }
            return .elapsed

        case .file:
            guard let rawTarget = req.target?.trimmingCharacters(in: .whitespacesAndNewlines), !rawTarget.isEmpty else {
                throw WatchError.invalidArguments("file watch requires target path (file or directory).")
            }
            let condition = req.condition ?? .exists
            guard [.exists, .changed, .newFile, .contains].contains(condition) else {
                throw WatchError.invalidArguments("file watch condition must be exists, changed, new_file, or contains.")
            }
            let pattern = req.pattern?.trimmingCharacters(in: .whitespacesAndNewlines)
            if condition == .contains && (pattern?.isEmpty ?? true) {
                throw WatchError.invalidArguments("file watch with condition=\"contains\" requires a non-empty pattern.")
            }
            return condition

        case .process:
            guard let rawTarget = req.target?.trimmingCharacters(in: .whitespacesAndNewlines), !rawTarget.isEmpty else {
                throw WatchError.invalidArguments("process watch requires target (numeric PID or running process name).")
            }
            let condition = req.condition ?? .exits
            guard condition == .exits else {
                throw WatchError.invalidArguments("process watch supports condition=\"exits\".")
            }
            return .exits

        case .window:
            guard let rawTarget = req.target?.trimmingCharacters(in: .whitespacesAndNewlines), !rawTarget.isEmpty else {
                throw WatchError.invalidArguments("window watch requires target app name or bundle ID (e.g. \"Claude\", \"Antigravity\").")
            }
            if SafetyGate.isExcluded(
                bundleID: resolvedTargetBundleID ?? rawTarget,
                appName: rawTarget,
                excludedBundleIDs: excludedBundleIDs
            ) {
                throw WatchError.excludedApp(rawTarget)
            }
            let condition = req.condition ?? .axIdle
            guard [.titleContains, .titleChanges, .axContains, .axDisappears, .axIdle].contains(condition) else {
                throw WatchError.invalidArguments("window watch condition must be title_contains, title_changes, ax_contains, ax_disappears, or ax_idle.")
            }
            let pattern = req.pattern?.trimmingCharacters(in: .whitespacesAndNewlines)
            if [.titleContains, .axContains, .axDisappears].contains(condition) && (pattern?.isEmpty ?? true) {
                throw WatchError.invalidArguments("window watch with condition=\"\(condition.rawValue)\" requires a non-empty pattern.")
            }
            return condition
        }
    }

    public func createWatch(
        _ req: WatchRequest,
        excludedBundleIDs: [String] = [],
        resolvedTargetBundleID: String? = nil
    ) throws -> WatchSummary {
        guard active.count < Self.maxActiveWatches else {
            throw WatchError.limitReached(max: Self.maxActiveWatches)
        }
        let condition = try Self.validateSchema(
            req,
            excludedBundleIDs: excludedBundleIDs,
            resolvedTargetBundleID: resolvedTargetBundleID
        )
        let label = req.label.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = "w_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8).lowercased()
        let now = Date().timeIntervalSince1970

        switch req.kind {
        case .timer:
            let delay = req.delaySeconds!
            let summary = WatchSummary(
                id: id,
                kind: .timer,
                condition: condition,
                label: label,
                target: nil,
                pattern: nil,
                wakeup: req.wakeup,
                onTrigger: req.onTrigger?.trimmingCharacters(in: .whitespacesAndNewlines),
                createdAt: now,
                expiresAt: now + Double(delay)
            )
            let task = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000_000)
                guard !Task.isCancelled else { return }
                await self?.emitAndFinish(
                    id: id,
                    event: WatchEvent(
                        watch: summary,
                        kind: .triggered,
                        detail: "Timer finished: \(label) (\(Self.formatDuration(delay))).",
                        carriesUntrustedContent: false
                    )
                )
            }
            active[id] = ActiveWatch(summary: summary, task: task, cleanup: {})
            return summary

        case .file:
            let rawTarget = req.target!.trimmingCharacters(in: .whitespacesAndNewlines)
            let expandedPath = URL(fileURLWithPath: (rawTarget as NSString).expandingTildeInPath).standardizedFileURL.path
            let pattern = req.pattern?.trimmingCharacters(in: .whitespacesAndNewlines)
            let fm = FileManager.default
            var isDir: ObjCBool = false
            let existsAtStart = fm.fileExists(atPath: expandedPath, isDirectory: &isDir)
            if condition == .newFile {
                guard existsAtStart && isDir.boolValue else {
                    throw WatchError.targetNotFound("Directory '\(expandedPath)' does not exist for new_file watch.")
                }
            } else if condition == .changed && !existsAtStart {
                throw WatchError.targetNotFound("File '\(expandedPath)' does not exist for changed watch (use condition=\"exists\" for files not yet created).")
            }

            let timeout = min(max(req.timeoutSeconds ?? Self.defaultTimeoutSeconds, Self.minTimeoutSeconds), Self.maxTimeoutSeconds)
            let summary = WatchSummary(
                id: id,
                kind: .file,
                condition: condition,
                label: label,
                target: expandedPath,
                pattern: (pattern?.isEmpty == false) ? pattern : nil,
                wakeup: req.wakeup,
                onTrigger: req.onTrigger?.trimmingCharacters(in: .whitespacesAndNewlines),
                createdAt: now,
                expiresAt: now + Double(timeout)
            )
            let baselineStat = Self.fileStat(atPath: expandedPath)
            let baselineEntries: Set<String> = (condition == .newFile)
                ? Set((try? fm.contentsOfDirectory(atPath: expandedPath)) ?? [])
                : []
            let pollNanos = filePollIntervalNanos

            let fsSourceBox = DispatchSourceBox()
            // Attach kernel DispatchSourceFileSystemObject when the path (or parent dir) exists for instant wakeup.
            let watchFDPath = existsAtStart ? expandedPath : URL(fileURLWithPath: expandedPath).deletingLastPathComponent().path
            let fd = Darwin.open(watchFDPath, O_EVTONLY)
            let signalStream = AsyncStream<Void>.makeStream()
            if fd >= 0 {
                let src = DispatchSource.makeFileSystemObjectSource(
                    fileDescriptor: fd,
                    eventMask: [.write, .rename, .extend, .attrib, .delete, .link],
                    queue: DispatchQueue.global(qos: .utility)
                )
                src.setEventHandler {
                    signalStream.continuation.yield(())
                }
                src.setCancelHandler {
                    Darwin.close(fd)
                }
                fsSourceBox.store(src)
                src.resume()
            }

            let task = Task { [weak self] in
                if let ev = await Self.runFileWatchLoop(
                    summary: summary,
                    path: expandedPath,
                    condition: condition,
                    pattern: pattern,
                    baselineStat: baselineStat,
                    baselineEntries: baselineEntries,
                    timeoutSeconds: timeout,
                    pollNanos: pollNanos,
                    fsEvents: signalStream.stream
                ) {
                    await self?.emitAndFinish(id: id, event: ev)
                }
            }
            active[id] = ActiveWatch(summary: summary, task: task, cleanup: {
                signalStream.continuation.finish()
                fsSourceBox.cancel()
            })
            return summary

        case .process:
            let rawTarget = req.target!.trimmingCharacters(in: .whitespacesAndNewlines)
            let pid: pid_t
            if let numeric = pid_t(rawTarget), numeric > 0 {
                guard Darwin.kill(numeric, 0) == 0 || errno == EPERM else {
                    throw WatchError.targetNotFound("Process PID \(numeric) is not currently running.")
                }
                pid = numeric
            } else if let matched = Self.findRunningPID(matching: rawTarget) {
                pid = matched
            } else {
                throw WatchError.targetNotFound("No running process matched '\(rawTarget)'.")
            }

            let timeout = min(max(req.timeoutSeconds ?? Self.defaultTimeoutSeconds, Self.minTimeoutSeconds), Self.maxTimeoutSeconds)
            let summary = WatchSummary(
                id: id,
                kind: .process,
                condition: .exits,
                label: label,
                target: "\(rawTarget) (pid \(pid))",
                pattern: nil,
                wakeup: req.wakeup,
                onTrigger: req.onTrigger?.trimmingCharacters(in: .whitespacesAndNewlines),
                createdAt: now,
                expiresAt: now + Double(timeout)
            )

            let procSourceBox = DispatchSourceBox()
            let exitStream = AsyncStream<Void>.makeStream()
            let src = DispatchSource.makeProcessSource(
                identifier: pid,
                eventMask: .exit,
                queue: DispatchQueue.global(qos: .utility)
            )
            src.setEventHandler {
                exitStream.continuation.yield(())
                exitStream.continuation.finish()
            }
            procSourceBox.store(src)
            src.resume()

            let task = Task { [weak self] in
                if let ev = await Self.runProcessWatchLoop(
                    summary: summary,
                    pid: pid,
                    timeoutSeconds: timeout,
                    exitStream: exitStream.stream
                ) {
                    await self?.emitAndFinish(id: id, event: ev)
                }
            }
            active[id] = ActiveWatch(summary: summary, task: task, cleanup: {
                exitStream.continuation.finish()
                procSourceBox.cancel()
            })
            return summary

        case .window:
            let rawTarget = req.target!.trimmingCharacters(in: .whitespacesAndNewlines)
            let pattern = req.pattern?.trimmingCharacters(in: .whitespacesAndNewlines)

            let probeFn = windowProbe ?? Self.defaultWindowProbe
            if let initial = probeFn(rawTarget, excludedBundleIDs),
               SafetyGate.isExcluded(bundleID: initial.bundleID, appName: initial.appName, excludedBundleIDs: excludedBundleIDs) {
                throw WatchError.excludedApp(initial.appName)
            }

            let timeout = min(max(req.timeoutSeconds ?? Self.defaultTimeoutSeconds, Self.minTimeoutSeconds), Self.maxTimeoutSeconds)
            let idleSec = min(max(req.idleSeconds ?? Self.defaultIdleSeconds, 2), 120)
            let summary = WatchSummary(
                id: id,
                kind: .window,
                condition: condition,
                label: label,
                target: rawTarget,
                pattern: (pattern?.isEmpty == false) ? pattern : nil,
                wakeup: req.wakeup,
                onTrigger: req.onTrigger?.trimmingCharacters(in: .whitespacesAndNewlines),
                createdAt: now,
                expiresAt: now + Double(timeout)
            )
            let pollNanos = windowPollIntervalNanos

            let task = Task { [weak self] in
                if let ev = await Self.runWindowWatchLoop(
                    summary: summary,
                    appTarget: rawTarget,
                    condition: condition,
                    pattern: pattern,
                    idleSeconds: idleSec,
                    timeoutSeconds: timeout,
                    pollNanos: pollNanos,
                    excludedBundleIDs: excludedBundleIDs,
                    probe: probeFn
                ) {
                    await self?.emitAndFinish(id: id, event: ev)
                }
            }
            active[id] = ActiveWatch(summary: summary, task: task, cleanup: {})
            return summary
        }
    }

    @discardableResult
    public func cancelWatch(id: String) throws -> WatchSummary {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let entry = active.removeValue(forKey: trimmed) else {
            throw WatchError.notFound(trimmed)
        }
        entry.task.cancel()
        entry.cleanup()
        return entry.summary
    }

    @discardableResult
    public func cancelAllWatches() -> Int {
        let count = active.count
        let entries = Array(active.values)
        active.removeAll()
        for entry in entries {
            entry.task.cancel()
            entry.cleanup()
        }
        return count
    }

    // MARK: - Internal Event Emission

    private func emitAndFinish(id: String, event: WatchEvent) {
        guard let entry = active.removeValue(forKey: id) else { return }
        entry.cleanup()
        CtrlLogger.shared.info("watch", "[\(event.kind.rawValue)] \(event.watch.id) (\(event.watch.label)): \(event.detail)")
        eventHandler?(event)
    }

    // MARK: - File Watch Loop

    private struct FileStatSnapshot: Equatable {
        var exists: Bool
        var size: UInt64
        var mtime: TimeInterval
    }

    private static func fileStat(atPath path: String) -> FileStatSnapshot {
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: resolved) else {
            return FileStatSnapshot(exists: false, size: 0, mtime: 0)
        }
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return FileStatSnapshot(exists: true, size: size, mtime: mtime)
    }

    private static func runFileWatchLoop(
        summary: WatchSummary,
        path: String,
        condition: WatchCondition,
        pattern: String?,
        baselineStat: FileStatSnapshot,
        baselineEntries: Set<String>,
        timeoutSeconds: Int,
        pollNanos: UInt64,
        fsEvents: AsyncStream<Void>
    ) async -> WatchEvent? {
        let deadline = Date().addingTimeInterval(TimeInterval(timeoutSeconds))

        let checkOnce: @Sendable () -> WatchEvent? = {
            switch condition {
            case .exists:
                let cur = fileStat(atPath: path)
                if cur.exists {
                    return WatchEvent(
                        watch: summary,
                        kind: .triggered,
                        detail: "File appeared: \(path) (\(cur.size) bytes).",
                        matchedValue: path,
                        carriesUntrustedContent: true
                    )
                }
            case .changed:
                let cur = fileStat(atPath: path)
                if cur.exists && (cur.mtime != baselineStat.mtime || cur.size != baselineStat.size) {
                    return WatchEvent(
                        watch: summary,
                        kind: .triggered,
                        detail: "File changed: \(path) (\(cur.size) bytes).",
                        matchedValue: path,
                        carriesUntrustedContent: true
                    )
                }
            case .newFile:
                guard let entries = try? FileManager.default.contentsOfDirectory(atPath: path) else { return nil }
                let added = entries.filter { !baselineEntries.contains($0) && !$0.hasPrefix(".") }.sorted()
                for name in added {
                    if let pat = pattern, !pat.isEmpty {
                        let ok = matchesSimplePattern(name: name, pattern: pat)
                        if !ok { continue }
                    }
                    let fullPath = URL(fileURLWithPath: path).appendingPathComponent(name).path
                    return WatchEvent(
                        watch: summary,
                        kind: .triggered,
                        detail: "New file detected: \(fullPath)",
                        matchedValue: fullPath,
                        carriesUntrustedContent: true
                    )
                }
            case .contains:
                guard let pat = pattern, !pat.isEmpty else { return nil }
                guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
                defer { try? fh.close() }
                let data = (try? fh.read(upToCount: 262_144)) ?? Data()
                let text = String(decoding: data, as: UTF8.self)
                if text.localizedCaseInsensitiveContains(pat) {
                    return WatchEvent(
                        watch: summary,
                        kind: .triggered,
                        detail: "File '\(path)' matched pattern '\(pat)'.",
                        matchedValue: path,
                        carriesUntrustedContent: true
                    )
                }
            default:
                break
            }
            return nil
        }

        // Immediate check in case condition is already met.
        if let hit = checkOnce() {
            return hit
        }

        // Race kernel DispatchSource fs events directly against a lightweight fallback ticker & deadline
        // so normal writes wake up instantaneously while atomic renames / not-yet-created files are still caught.
        let result: WatchEvent? = await withTaskGroup(of: WatchEvent?.self) { group in
            group.addTask {
                for await _ in fsEvents {
                    guard !Task.isCancelled else { return nil }
                    if let hit = checkOnce() {
                        if condition == .newFile || condition == .exists {
                            try? await Task.sleep(nanoseconds: 200_000_000)
                            guard !Task.isCancelled else { return nil }
                        }
                        return hit
                    }
                }
                return nil
            }
            group.addTask {
                while !Task.isCancelled && Date() < deadline {
                    try? await Task.sleep(nanoseconds: pollNanos)
                    guard !Task.isCancelled else { return nil }
                    if let hit = checkOnce() {
                        if condition == .newFile || condition == .exists {
                            try? await Task.sleep(nanoseconds: 200_000_000)
                            guard !Task.isCancelled else { return nil }
                        }
                        return hit
                    }
                }
                guard !Task.isCancelled else { return nil }
                return WatchEvent(
                    watch: summary,
                    kind: .timedOut,
                    detail: "Watch timed out after \(formatDuration(timeoutSeconds)): \(summary.label).",
                    carriesUntrustedContent: false
                )
            }

            var resolved: WatchEvent? = nil
            for await candidate in group {
                if let candidate {
                    resolved = candidate
                    group.cancelAll()
                    break
                }
            }
            return resolved
        }

        guard !Task.isCancelled else { return nil }
        return result
    }

    private static func matchesSimplePattern(name: String, pattern: String) -> Bool {
        let lowerName = name.lowercased()
        let lowerPat = pattern.lowercased()
        if lowerPat.contains("*") {
            let parts = lowerPat.split(separator: "*", omittingEmptySubsequences: false).map(String.init)
            var searchStart = lowerName.startIndex
            for (idx, part) in parts.enumerated() {
                if part.isEmpty { continue }
                if idx == 0 && !lowerPat.hasPrefix("*") {
                    guard lowerName.hasPrefix(part) else { return false }
                    searchStart = lowerName.index(lowerName.startIndex, offsetBy: part.count)
                } else if idx == parts.count - 1 && !lowerPat.hasSuffix("*") {
                    guard lowerName[searchStart...].hasSuffix(part) else { return false }
                } else {
                    guard let range = lowerName[searchStart...].range(of: part) else { return false }
                    searchStart = range.upperBound
                }
            }
            return true
        }
        return lowerName.contains(lowerPat)
    }

    // MARK: - Process Watch Loop

    private static func findRunningPID(matching name: String) -> pid_t? {
        let lower = name.lowercased()
        let own = ProcessInfo.processInfo.processIdentifier
        // Prefer NSWorkspace GUI apps first, then Darwin proc list for CLI tools.
        for app in NSWorkspace.shared.runningApplications where app.processIdentifier != own {
            if let loc = app.localizedName?.lowercased(), loc.contains(lower) {
                return app.processIdentifier
            }
        }
        var buf = [pid_t](repeating: 0, count: 1024)
        let count = proc_listallpids(&buf, Int32(buf.count * MemoryLayout<pid_t>.size))
        guard count > 0 else { return nil }
        for pid in buf.prefix(min(Int(count), buf.count)) where pid > 0 && pid != own {
            var nameBuf = [CChar](repeating: 0, count: 256)
            if proc_name(pid, &nameBuf, UInt32(nameBuf.count)) > 0 {
                let procName = String(decoding: nameBuf.prefix(while: { $0 != 0 }).map(UInt8.init), as: UTF8.self).lowercased()
                if procName.contains(lower) {
                    return pid
                }
            }
        }
        return nil
    }

    private static func runProcessWatchLoop(
        summary: WatchSummary,
        pid: pid_t,
        timeoutSeconds: Int,
        exitStream: AsyncStream<Void>
    ) async -> WatchEvent? {
        // Race kernel kqueue .exit event against timeout!
        let result: WatchEventKind = await withTaskGroup(of: WatchEventKind?.self) { group in
            group.addTask {
                for await _ in exitStream {
                    return .triggered
                }
                // Check if process already exited before source attached.
                if Darwin.kill(pid, 0) != 0 && errno == ESRCH {
                    return .triggered
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds) * 1_000_000_000)
                return Task.isCancelled ? nil : .timedOut
            }
            var outcome: WatchEventKind = .timedOut
            for await val in group {
                if let val {
                    outcome = val
                    group.cancelAll()
                    break
                }
            }
            return outcome
        }

        guard !Task.isCancelled else { return nil }
        switch result {
        case .triggered:
            return WatchEvent(
                watch: summary,
                kind: .triggered,
                detail: "Process exited: \(summary.target ?? "pid \(pid)").",
                matchedValue: "\(pid)",
                carriesUntrustedContent: false
            )
        case .timedOut, .failed:
            return WatchEvent(
                watch: summary,
                kind: .timedOut,
                detail: "Process watch timed out after \(formatDuration(timeoutSeconds)): \(summary.label).",
                carriesUntrustedContent: false
            )
        }
    }

    // MARK: - Window / AX Watch Loop

    private static let defaultWindowProbe: @Sendable (_ app: String, _ excludedBundleIDs: [String]) -> WindowWatchSnapshot? = { appName, excluded in
        let windows = WindowInspector.listWindows(appName: appName, excludedBundleIDs: excluded)
        let titles = windows.map(\.title).filter { !$0.isEmpty }
        guard let running = Apps.find(appName) else {
            return titles.isEmpty ? nil : WindowWatchSnapshot(appName: appName, bundleID: nil, windowTitles: titles, axText: "", axTableHash: nil)
        }
        if SafetyGate.isExcluded(bundleID: running.bundleIdentifier, appName: running.localizedName, excludedBundleIDs: excluded) {
            return WindowWatchSnapshot(appName: running.localizedName ?? appName, bundleID: running.bundleIdentifier, windowTitles: [], axText: "", axTableHash: nil)
        }
        var axText = ""
        var axHash: String? = nil
        if AXPermission.trusted, let snap = AXSearch.captureTable(of: running, limit: 60) {
            axHash = snap.hash
            axText = snap.elements.map { el in
                [el.title, el.label, el.value, el.dialog].compactMap { $0 }.joined(separator: " ")
            }.joined(separator: "\n")
        }
        return WindowWatchSnapshot(
            appName: running.localizedName ?? appName,
            bundleID: running.bundleIdentifier,
            windowTitles: titles,
            axText: axText,
            axTableHash: axHash
        )
    }

    private static func runWindowWatchLoop(
        summary: WatchSummary,
        appTarget: String,
        condition: WatchCondition,
        pattern: String?,
        idleSeconds: Int,
        timeoutSeconds: Int,
        pollNanos: UInt64,
        excludedBundleIDs: [String],
        probe: @Sendable (_ app: String, _ excludedBundleIDs: [String]) -> WindowWatchSnapshot?
    ) async -> WatchEvent? {
        let deadline = Date().addingTimeInterval(TimeInterval(timeoutSeconds))
        let initial = probe(appTarget, excludedBundleIDs)
        let baselineTitle = initial?.windowTitles.first ?? ""
        var lastHash = initial?.axTableHash
        var stableSince: Date = Date()
        var consecutiveDisappearedChecks = 0

        while !Task.isCancelled && Date() < deadline {
            try? await Task.sleep(nanoseconds: pollNanos)
            guard !Task.isCancelled else { return nil }

            guard let snap = probe(appTarget, excludedBundleIDs) else { continue }
            if SafetyGate.isExcluded(bundleID: snap.bundleID, appName: snap.appName, excludedBundleIDs: excludedBundleIDs) {
                return WatchEvent(
                    watch: summary,
                    kind: .failed,
                    detail: "Cancelled watch: '\(snap.appName)' is in Excluded Apps.",
                    carriesUntrustedContent: false
                )
            }

            switch condition {
            case .titleContains:
                if let pat = pattern, let match = snap.windowTitles.first(where: { $0.localizedCaseInsensitiveContains(pat) }) {
                    return WatchEvent(
                        watch: summary,
                        kind: .triggered,
                        detail: "\(snap.appName) window title matched '\(pat)': \"\(match)\".",
                        matchedValue: match,
                        carriesUntrustedContent: true
                    )
                }
            case .titleChanges:
                let currentTitle = snap.windowTitles.first ?? ""
                if !currentTitle.isEmpty && currentTitle != baselineTitle {
                    return WatchEvent(
                        watch: summary,
                        kind: .triggered,
                        detail: "\(snap.appName) window title changed to \"\(currentTitle)\".",
                        matchedValue: currentTitle,
                        carriesUntrustedContent: true
                    )
                }
            case .axContains:
                if let pat = pattern, snap.axText.localizedCaseInsensitiveContains(pat) {
                    return WatchEvent(
                        watch: summary,
                        kind: .triggered,
                        detail: "\(snap.appName) UI matched '\(pat)'.",
                        matchedValue: pat,
                        carriesUntrustedContent: true
                    )
                }
            case .axDisappears:
                if let pat = pattern {
                    if !snap.axText.localizedCaseInsensitiveContains(pat) {
                        consecutiveDisappearedChecks += 1
                        if consecutiveDisappearedChecks >= 2 {
                            return WatchEvent(
                                watch: summary,
                                kind: .triggered,
                                detail: "\(snap.appName): '\(pat)' is no longer shown.",
                                matchedValue: pat,
                                carriesUntrustedContent: true
                            )
                        }
                    } else {
                        consecutiveDisappearedChecks = 0
                    }
                }
            case .axIdle:
                if let h = snap.axTableHash {
                    if h != lastHash {
                        lastHash = h
                        stableSince = Date()
                    } else if Date().timeIntervalSince(stableSince) >= TimeInterval(idleSeconds) {
                        return WatchEvent(
                            watch: summary,
                            kind: .triggered,
                            detail: "\(snap.appName) UI has been idle/unchanged for \(idleSeconds)s.",
                            matchedValue: snap.windowTitles.first,
                            carriesUntrustedContent: true
                        )
                    }
                }
            default:
                break
            }
        }

        guard !Task.isCancelled else { return nil }
        return WatchEvent(
            watch: summary,
            kind: .timedOut,
            detail: "Window watch timed out after \(formatDuration(timeoutSeconds)): \(summary.label).",
            carriesUntrustedContent: false
        )
    }

    private static func formatDuration(_ seconds: Int) -> String {
        if seconds < 60 { return "\(seconds)s" }
        let mins = seconds / 60
        let rem = seconds % 60
        return rem == 0 ? "\(mins)m" : "\(mins)m \(rem)s"
    }
}

private final class DispatchSourceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var source: DispatchSourceProtocol?

    func store(_ src: DispatchSourceProtocol) {
        lock.lock()
        source = src
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        let s = source
        source = nil
        lock.unlock()
        s?.cancel()
    }
}
