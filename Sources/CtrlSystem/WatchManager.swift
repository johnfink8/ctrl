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
    /// Finding #2: Captures whether the thread that created this watch had already observed untrusted content.
    public var createdInUntrustedThread: Bool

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
        onTrigger: String? = nil,
        createdInUntrustedThread: Bool = false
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
        self.createdInUntrustedThread = createdInUntrustedThread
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
    public var createdInUntrustedThread: Bool
    public var warning: String?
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
        createdInUntrustedThread: Bool = false,
        warning: String? = nil,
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
        self.createdInUntrustedThread = createdInUntrustedThread
        self.warning = warning
        self.createdAt = createdAt
        self.expiresAt = expiresAt
    }

    public func toStoredRecord() -> StoredWatchRecord {
        StoredWatchRecord(
            id: id,
            kind: kind.rawValue,
            condition: condition.rawValue,
            label: label,
            target: target,
            pattern: pattern,
            wakeup: wakeup.rawValue,
            onTrigger: onTrigger,
            createdInUntrustedThread: createdInUntrustedThread,
            createdAt: createdAt,
            expiresAt: expiresAt
        )
    }

    public static func fromStoredRecord(_ r: StoredWatchRecord) -> WatchSummary? {
        guard let kind = WatchKind(rawValue: r.kind),
              let condition = WatchCondition(rawValue: r.condition),
              let wakeup = WatchWakeup(rawValue: r.wakeup) else { return nil }
        return WatchSummary(
            id: r.id,
            kind: kind,
            condition: condition,
            label: r.label,
            target: r.target,
            pattern: r.pattern,
            wakeup: wakeup,
            onTrigger: r.onTrigger,
            createdInUntrustedThread: r.createdInUntrustedThread,
            warning: nil,
            createdAt: r.createdAt,
            expiresAt: r.expiresAt
        )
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
    /// True when `detail`/`matchedValue` came from external file, window, or AX content, OR when
    /// the watch itself was created in an already-tainted thread (Finding #2).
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
        self.carriesUntrustedContent = carriesUntrustedContent || watch.createdInUntrustedThread
    }
}

public struct WatchRestoreReport: Equatable, Sendable {
    public var restoredTimers: [WatchSummary]
    public var overdueTimerEvents: [WatchEvent]
    public var droppedNonTimers: [WatchSummary]

    public init(
        restoredTimers: [WatchSummary] = [],
        overdueTimerEvents: [WatchEvent] = [],
        droppedNonTimers: [WatchSummary] = []
    ) {
        self.restoredTimers = restoredTimers
        self.overdueTimerEvents = overdueTimerEvents
        self.droppedNonTimers = droppedNonTimers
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
/// - `timer`: wall-clock countdown persisted across restarts in SQLite
/// - `file`: kernel `DispatchSourceFileSystemObject` + rename-safe quiescing stat/stream fallback (`exists`, `changed`, `new_file`, `contains`)
/// - `process`: kernel kqueue `DispatchSourceProcess` `.exit` event (`exits`) with unambiguous exact/substring matching
/// - `window`: lightweight deterministic AX / CGWindowList check (`title_contains`, `title_changes`, `ax_contains`, `ax_disappears`, `ax_idle`)
public actor WatchManager {
    public static let maxActiveWatches = 16
    public static let defaultTimeoutSeconds = 1800
    public static let minTimeoutSeconds = 5
    public static let maxTimeoutSeconds = 86_400
    public static let defaultIdleSeconds = 6
    public static let minIdleSeconds = 2
    public static let maxIdleSeconds = 120

    private struct ActiveWatch {
        let summary: WatchSummary
        let task: Task<Void, Never>
        let cleanup: @Sendable () -> Void
    }

    public struct WindowWatchSnapshot: Sendable {
        public var appName: String
        public var bundleID: String?
        public var windowTitles: [String]
        public var axText: String
        public var axTableHash: String?
        /// Finding #5: Distinguishes an actual Accessibility capture from an unreadable/permission-denied AX read.
        public var axAvailable: Bool

        public init(
            appName: String,
            bundleID: String?,
            windowTitles: [String],
            axText: String,
            axTableHash: String? = nil,
            axAvailable: Bool = true
        ) {
            self.appName = appName
            self.bundleID = bundleID
            self.windowTitles = windowTitles
            self.axText = axText
            self.axTableHash = axTableHash
            self.axAvailable = axAvailable
        }
    }

    private var active: [String: ActiveWatch] = [:]
    private var eventHandler: (@Sendable (WatchEvent) -> Void)?
    private let store: CtrlStore?
    private let filePollIntervalNanos: UInt64
    private let fileSettleIntervalNanos: UInt64
    private let windowPollIntervalNanos: UInt64
    private let windowProbe: (@Sendable (_ app: String, _ excludedBundleIDs: [String]) -> WindowWatchSnapshot?)?

    public init(
        store: CtrlStore? = nil,
        filePollIntervalMs: Int = 500,
        fileSettleIntervalMs: Int? = nil,
        windowPollIntervalMs: Int = 1500,
        windowProbe: (@Sendable (_ app: String, _ excludedBundleIDs: [String]) -> WindowWatchSnapshot?)? = nil
    ) {
        self.store = store
        let clampedFilePoll = max(20, filePollIntervalMs)
        self.filePollIntervalNanos = UInt64(clampedFilePoll) * 1_000_000
        let settleMs = max(20, fileSettleIntervalMs ?? min(250, clampedFilePoll))
        self.fileSettleIntervalNanos = UInt64(settleMs) * 1_000_000
        self.windowPollIntervalNanos = UInt64(max(20, windowPollIntervalMs)) * 1_000_000
        self.windowProbe = windowProbe
    }

    public func setEventHandler(_ handler: (@Sendable (WatchEvent) -> Void)?) {
        self.eventHandler = handler
    }

    public func listWatches() -> [WatchSummary] {
        active.values.map(\.summary).sorted { $0.createdAt < $1.createdAt }
    }

    /// Strictly validates watch arguments, numeric bounds (no silent clamping — Finding #9),
    /// and Excluded Apps without starting any OS resources.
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
        if let timeout = req.timeoutSeconds {
            guard (Self.minTimeoutSeconds...Self.maxTimeoutSeconds).contains(timeout) else {
                throw WatchError.invalidArguments("timeout_seconds must be in \(Self.minTimeoutSeconds)...\(Self.maxTimeoutSeconds) (got \(timeout)).")
            }
        }
        if let idle = req.idleSeconds {
            guard (Self.minIdleSeconds...Self.maxIdleSeconds).contains(idle) else {
                throw WatchError.invalidArguments("idle_seconds must be in \(Self.minIdleSeconds)...\(Self.maxIdleSeconds) (got \(idle)).")
            }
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
                createdInUntrustedThread: req.createdInUntrustedThread,
                createdAt: now,
                expiresAt: now + Double(delay)
            )
            startTimerWatch(summary: summary, delaySeconds: delay)
            persistWatchSafe(summary)
            return summary

        case .file:
            let rawTarget = req.target!.trimmingCharacters(in: .whitespacesAndNewlines)
            let expandedPath = URL(fileURLWithPath: (rawTarget as NSString).expandingTildeInPath).standardizedFileURL.path
            let pattern = req.pattern?.trimmingCharacters(in: .whitespacesAndNewlines)
            let fm = FileManager.default
            var isDir: ObjCBool = false
            let existsAtStart = fm.fileExists(atPath: expandedPath, isDirectory: &isDir)

            // Finding #6 & #9: Fail loudly on already-existing `exists`, missing `changed`, and unreadable directories!
            if condition == .exists && existsAtStart {
                throw WatchError.invalidArguments("File '\(expandedPath)' already exists; use condition=\"changed\" to watch for modifications.")
            }
            if condition == .changed && !existsAtStart {
                throw WatchError.targetNotFound("File '\(expandedPath)' does not exist for changed watch (use condition=\"exists\" for files not yet created).")
            }
            var baselineEntries = Set<String>()
            if condition == .newFile {
                guard existsAtStart && isDir.boolValue else {
                    throw WatchError.targetNotFound("Directory '\(expandedPath)' does not exist for new_file watch.")
                }
                do {
                    baselineEntries = Set(try fm.contentsOfDirectory(atPath: expandedPath))
                } catch {
                    throw WatchError.targetNotFound("Directory '\(expandedPath)' cannot be listed: \(error.localizedDescription)")
                }
            }

            let timeout = req.timeoutSeconds ?? Self.defaultTimeoutSeconds
            let summary = WatchSummary(
                id: id,
                kind: .file,
                condition: condition,
                label: label,
                target: expandedPath,
                pattern: (pattern?.isEmpty == false) ? pattern : nil,
                wakeup: req.wakeup,
                onTrigger: req.onTrigger?.trimmingCharacters(in: .whitespacesAndNewlines),
                createdInUntrustedThread: req.createdInUntrustedThread,
                createdAt: now,
                expiresAt: now + Double(timeout)
            )
            let baselineStat = Self.fileStat(atPath: expandedPath)
            let pollNanos = filePollIntervalNanos
            let settleNanos = fileSettleIntervalNanos

            let fsSourceBox = DispatchSourceBox()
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
                    settleNanos: settleNanos,
                    fsEvents: signalStream.stream
                ) {
                    await self?.emitAndFinish(id: id, event: ev)
                }
            }
            active[id] = ActiveWatch(summary: summary, task: task, cleanup: {
                signalStream.continuation.finish()
                fsSourceBox.cancel()
            })
            persistWatchSafe(summary)
            return summary

        case .process:
            let rawTarget = req.target!.trimmingCharacters(in: .whitespacesAndNewlines)
            let matched = try Self.resolveProcessTarget(rawTarget)
            let pid = matched.pid
            let timeout = req.timeoutSeconds ?? Self.defaultTimeoutSeconds
            let summary = WatchSummary(
                id: id,
                kind: .process,
                condition: .exits,
                label: label,
                target: "\(matched.name) (pid \(pid))",
                pattern: nil,
                wakeup: req.wakeup,
                onTrigger: req.onTrigger?.trimmingCharacters(in: .whitespacesAndNewlines),
                createdInUntrustedThread: req.createdInUntrustedThread,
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
            persistWatchSafe(summary)
            return summary

        case .window:
            let rawTarget = req.target!.trimmingCharacters(in: .whitespacesAndNewlines)
            let pattern = req.pattern?.trimmingCharacters(in: .whitespacesAndNewlines)
            let probeFn = windowProbe ?? Self.defaultWindowProbe

            // Finding #9: Reject watches on apps that aren't running instead of hanging 30 minutes.
            guard let initial = probeFn(rawTarget, excludedBundleIDs) else {
                throw WatchError.targetNotFound("App '\(rawTarget)' is not currently running.")
            }
            if SafetyGate.isExcluded(bundleID: initial.bundleID, appName: initial.appName, excludedBundleIDs: excludedBundleIDs) {
                throw WatchError.excludedApp(initial.appName)
            }
            // Finding #5: Fail loudly if AX condition requested when Accessibility UI isn't readable.
            let needsAX = [.axContains, .axDisappears, .axIdle].contains(condition)
            if needsAX && !initial.axAvailable {
                throw WatchError.invalidArguments("Cannot read Accessibility UI for '\(initial.appName)' (grant Accessibility permission or use title_contains/title_changes).")
            }
            var warning: String? = nil
            if condition == .axDisappears, let pat = pattern,
               !initial.axText.localizedCaseInsensitiveContains(pat) {
                warning = "'\(pat)' is not currently visible in \(initial.appName); this watch will wait until '\(pat)' appears and then disappears."
            }

            let timeout = req.timeoutSeconds ?? Self.defaultTimeoutSeconds
            let idleSec = req.idleSeconds ?? Self.defaultIdleSeconds
            let summary = WatchSummary(
                id: id,
                kind: .window,
                condition: condition,
                label: label,
                target: initial.appName,
                pattern: (pattern?.isEmpty == false) ? pattern : nil,
                wakeup: req.wakeup,
                onTrigger: req.onTrigger?.trimmingCharacters(in: .whitespacesAndNewlines),
                createdInUntrustedThread: req.createdInUntrustedThread,
                warning: warning,
                createdAt: now,
                expiresAt: now + Double(timeout)
            )
            let pollNanos = windowPollIntervalNanos

            let task = Task { [weak self] in
                if let ev = await Self.runWindowWatchLoop(
                    summary: summary,
                    appTarget: rawTarget,
                    initial: initial,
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
            persistWatchSafe(summary)
            return summary
        }
    }

    private func startTimerWatch(summary: WatchSummary, delaySeconds: Int) {
        let id = summary.id
        let label = summary.label
        let task = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(1, delaySeconds)) * 1_000_000_000)
            guard !Task.isCancelled else { return }
            await self?.emitAndFinish(
                id: id,
                event: WatchEvent(
                    watch: summary,
                    kind: .triggered,
                    detail: "Timer finished: \(label) (\(Self.formatDuration(delaySeconds))).",
                    carriesUntrustedContent: summary.createdInUntrustedThread
                )
            )
        }
        active[id] = ActiveWatch(summary: summary, task: task, cleanup: {})
    }

    /// Finding #10: Restores persisted timers from SQLite on launch, returns overdue timers as immediate
    /// events, and reports non-timer watches that were dropped by quit/restart/crash.
    public func restorePersistedWatches(now: Double = Date().timeIntervalSince1970) -> WatchRestoreReport {
        guard let store else { return WatchRestoreReport() }
        let rows: [StoredWatchRecord]
        do {
            rows = try store.listWatches()
        } catch {
            CtrlLogger.shared.error("watch", "Failed to load persisted watches: \(error)")
            return WatchRestoreReport()
        }
        var report = WatchRestoreReport()
        for row in rows {
            guard let summary = WatchSummary.fromStoredRecord(row) else {
                try? store.deleteWatch(id: row.id)
                continue
            }
            if summary.kind == .timer {
                let remaining = summary.expiresAt - now
                if remaining <= 0 {
                    try? store.deleteWatch(id: summary.id)
                    let ev = WatchEvent(
                        watch: summary,
                        kind: .triggered,
                        detail: "Timer finished while ctrl was closed: \(summary.label).",
                        carriesUntrustedContent: summary.createdInUntrustedThread
                    )
                    report.overdueTimerEvents.append(ev)
                } else if active.count < Self.maxActiveWatches {
                    let secs = max(1, Int(ceil(remaining)))
                    startTimerWatch(summary: summary, delaySeconds: secs)
                    report.restoredTimers.append(summary)
                }
            } else {
                try? store.deleteWatch(id: summary.id)
                report.droppedNonTimers.append(summary)
            }
        }
        return report
    }

    @discardableResult
    public func cancelWatch(id: String) throws -> WatchSummary {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let entry = active.removeValue(forKey: trimmed) else {
            throw WatchError.notFound(trimmed)
        }
        entry.task.cancel()
        entry.cleanup()
        deletePersistedWatchSafe(id: trimmed)
        return entry.summary
    }

    /// Finding #12: Cancels only watches with a matching wakeup mode (e.g. `Esc Esc` cancels `.agent`
    /// watches while leaving plain `.notify` reminders running).
    @discardableResult
    public func cancelWatches(wakeup: WatchWakeup) -> [WatchSummary] {
        let ids = active.values.filter { $0.summary.wakeup == wakeup }.map(\.summary.id)
        var cancelled: [WatchSummary] = []
        for id in ids {
            if let entry = active.removeValue(forKey: id) {
                entry.task.cancel()
                entry.cleanup()
                deletePersistedWatchSafe(id: id)
                cancelled.append(entry.summary)
            }
        }
        return cancelled
    }

    @discardableResult
    public func cancelAllWatches() -> Int {
        let count = active.count
        let entries = Array(active.values)
        active.removeAll()
        for entry in entries {
            entry.task.cancel()
            entry.cleanup()
            deletePersistedWatchSafe(id: entry.summary.id)
        }
        return count
    }

    /// Cancels in-memory watch tasks/sources cleanly on app quit WITHOUT removing SQLite rows
    /// so timers resume and dropped non-timers are reported on next launch (Finding #10).
    public func stopAllForShutdown() {
        let entries = Array(active.values)
        active.removeAll()
        for entry in entries {
            entry.task.cancel()
            entry.cleanup()
        }
    }

    // MARK: - Internal Event Emission & Persistence

    private func emitAndFinish(id: String, event: WatchEvent) {
        guard let entry = active.removeValue(forKey: id) else { return }
        entry.cleanup()
        deletePersistedWatchSafe(id: id)
        var finalEvent = event
        if entry.summary.createdInUntrustedThread {
            finalEvent.carriesUntrustedContent = true
        }
        CtrlLogger.shared.info("watch", "[\(finalEvent.kind.rawValue)] \(finalEvent.watch.id) (\(finalEvent.watch.label)): \(finalEvent.detail)")
        eventHandler?(finalEvent)
    }

    private func persistWatchSafe(_ summary: WatchSummary) {
        guard let store else { return }
        do {
            try store.upsertWatch(summary.toStoredRecord())
        } catch {
            CtrlLogger.shared.error("watch", "Failed to persist watch \(summary.id): \(error)")
        }
    }

    private func deletePersistedWatchSafe(id: String) {
        guard let store else { return }
        do {
            try store.deleteWatch(id: id)
        } catch {
            CtrlLogger.shared.error("watch", "Failed to remove persisted watch \(id): \(error)")
        }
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

    /// Finding #4: Streaming incremental tail scanner for `condition="contains"`.
    /// Starts scanning at the file size observed when the watch was created (so stale matches from
    /// previous runs never fire immediately), resets to 0 on truncation/rotation, and scans arbitrarily
    /// large files in 64 KB chunks with pattern-length overlap.
    private final class IncrementalContainsScanner: @unchecked Sendable {
        private let lock = NSLock()
        private let path: String
        private let pattern: String
        private var offset: UInt64
        private var tailOverlap: String = ""
        private let overlapChars: Int

        init(path: String, pattern: String, initialOffset: UInt64) {
            self.path = path
            self.pattern = pattern
            self.offset = initialOffset
            self.overlapChars = max(pattern.count * 2, 128)
        }

        func scanAppendedBytes() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard let fh = FileHandle(forReadingAtPath: path) else { return false }
            defer { try? fh.close() }
            guard let fileSize = try? fh.seekToEnd() else { return false }
            if fileSize < offset {
                offset = 0
                tailOverlap = ""
            }
            if fileSize == offset { return false }
            do {
                try fh.seek(toOffset: offset)
            } catch {
                return false
            }
            let chunkSize = 65_536
            while offset < fileSize {
                guard let chunk = try? fh.read(upToCount: chunkSize), !chunk.isEmpty else { break }
                offset += UInt64(chunk.count)
                let decoded = String(decoding: chunk, as: UTF8.self)
                let combined = tailOverlap + decoded
                if combined.localizedCaseInsensitiveContains(pattern) {
                    tailOverlap = String(combined.suffix(overlapChars))
                    return true
                }
                tailOverlap = String(combined.suffix(overlapChars))
            }
            return false
        }
    }

    /// Finding #6: Waits until a matched file's `(size, mtime)` stay steady across two consecutive
    /// checks and verifies the path still exists (preventing 0-byte reads and transient `.tmp` paths).
    private static func settleFile(atPath path: String, settleNanos: UInt64, deadline: Date) async -> FileStatSnapshot? {
        var prev = fileStat(atPath: path)
        guard prev.exists else { return nil }
        var stableChecks = 0
        for _ in 0..<40 {
            guard !Task.isCancelled, Date() < deadline else { return nil }
            try? await Task.sleep(nanoseconds: settleNanos)
            guard !Task.isCancelled else { return nil }
            let cur = fileStat(atPath: path)
            guard cur.exists else { return nil }
            if cur.size == prev.size && cur.mtime == prev.mtime {
                stableChecks += 1
                if stableChecks >= 2 {
                    return cur
                }
            } else {
                prev = cur
                stableChecks = 0
            }
        }
        return prev.exists ? prev : nil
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
        settleNanos: UInt64,
        fsEvents: AsyncStream<Void>
    ) async -> WatchEvent? {
        let deadline = Date().addingTimeInterval(TimeInterval(timeoutSeconds))
        let containsScanner: IncrementalContainsScanner? = (condition == .contains && pattern != nil)
            ? IncrementalContainsScanner(path: path, pattern: pattern!, initialOffset: baselineStat.exists ? baselineStat.size : 0)
            : nil

        let checkOnce: @Sendable () async -> WatchEvent? = {
            switch condition {
            case .exists:
                let cur = fileStat(atPath: path)
                if cur.exists {
                    guard let settled = await settleFile(atPath: path, settleNanos: settleNanos, deadline: deadline) else {
                        return nil
                    }
                    return WatchEvent(
                        watch: summary,
                        kind: .triggered,
                        detail: "File appeared: \(path) (\(settled.size) bytes).",
                        matchedValue: path,
                        carriesUntrustedContent: true
                    )
                }
            case .changed:
                let cur = fileStat(atPath: path)
                if cur.exists && (cur.mtime != baselineStat.mtime || cur.size != baselineStat.size) {
                    guard let settled = await settleFile(atPath: path, settleNanos: settleNanos, deadline: deadline) else {
                        return nil
                    }
                    return WatchEvent(
                        watch: summary,
                        kind: .triggered,
                        detail: "File changed: \(path) (\(settled.size) bytes).",
                        matchedValue: path,
                        carriesUntrustedContent: true
                    )
                }
            case .newFile:
                guard let entries = try? FileManager.default.contentsOfDirectory(atPath: path) else { return nil }
                let added = entries.filter { !baselineEntries.contains($0) && !$0.hasPrefix(".") }.sorted()
                for name in added {
                    if let pat = pattern, !pat.isEmpty {
                        if !matchesSimplePattern(name: name, pattern: pat) { continue }
                    }
                    let fullPath = URL(fileURLWithPath: path).appendingPathComponent(name).path
                    guard let settled = await settleFile(atPath: fullPath, settleNanos: settleNanos, deadline: deadline) else {
                        // File disappeared (e.g. transient `.tmp` renamed away); keep scanning!
                        continue
                    }
                    return WatchEvent(
                        watch: summary,
                        kind: .triggered,
                        detail: "New file detected: \(fullPath) (\(settled.size) bytes).",
                        matchedValue: fullPath,
                        carriesUntrustedContent: true
                    )
                }
            case .contains:
                guard let pat = pattern, !pat.isEmpty, let scanner = containsScanner else { return nil }
                if scanner.scanAppendedBytes() {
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

        // Race kernel DispatchSource fs events against a lightweight fallback ticker & deadline.
        let result: WatchEvent? = await withTaskGroup(of: WatchEvent?.self) { group in
            group.addTask {
                for await _ in fsEvents {
                    guard !Task.isCancelled else { return nil }
                    if let hit = await checkOnce() {
                        return hit
                    }
                }
                return nil
            }
            group.addTask {
                while !Task.isCancelled && Date() < deadline {
                    try? await Task.sleep(nanoseconds: pollNanos)
                    guard !Task.isCancelled else { return nil }
                    if let hit = await checkOnce() {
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

    public struct RunningProcessMatch: Equatable, Sendable {
        public var pid: pid_t
        public var name: String

        public init(pid: pid_t, name: String) {
            self.pid = pid
            self.name = name
        }
    }

    /// Finding #8: Exact name matching first; fails loudly listing candidate PIDs if ambiguous!
    public static func resolveProcessTarget(
        _ rawTarget: String,
        candidates: [RunningProcessMatch]? = nil
    ) throws -> RunningProcessMatch {
        let trimmed = rawTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        if let numeric = pid_t(trimmed), numeric > 0 {
            if let candidates {
                guard let hit = candidates.first(where: { $0.pid == numeric }) else {
                    throw WatchError.targetNotFound("Process PID \(numeric) is not currently running.")
                }
                return hit
            }
            guard Darwin.kill(numeric, 0) == 0 || errno == EPERM else {
                throw WatchError.targetNotFound("Process PID \(numeric) is not currently running.")
            }
            let procName = processName(for: numeric) ?? "pid \(numeric)"
            return RunningProcessMatch(pid: numeric, name: procName)
        }

        let all = candidates ?? listRunningProcesses()
        let lower = trimmed.lowercased()
        let exact = all.filter { $0.name.lowercased() == lower }
        if exact.count == 1 {
            return exact[0]
        }
        if exact.count > 1 {
            let listing = exact.prefix(8).map { "\($0.name) (pid \($0.pid))" }.joined(separator: ", ")
            throw WatchError.invalidArguments("Multiple processes named '\(trimmed)' are running: \(listing). Specify the exact PID.")
        }

        let partial = all.filter { $0.name.lowercased().contains(lower) }
        if partial.count == 1 {
            return partial[0]
        }
        if partial.count > 1 {
            let listing = partial.prefix(8).map { "\($0.name) (pid \($0.pid))" }.joined(separator: ", ")
            throw WatchError.invalidArguments("Multiple processes match '\(trimmed)': \(listing). Specify an exact process name or PID.")
        }
        throw WatchError.targetNotFound("No running process matched '\(trimmed)'.")
    }

    private static func processName(for pid: pid_t) -> String? {
        if let app = NSRunningApplication(processIdentifier: pid),
           let loc = app.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines), !loc.isEmpty {
            return loc
        }
        var nameBuf = [CChar](repeating: 0, count: 256)
        if proc_name(pid, &nameBuf, UInt32(nameBuf.count)) > 0 {
            let s = String(decoding: nameBuf.prefix(while: { $0 != 0 }).map(UInt8.init), as: UTF8.self)
            if !s.isEmpty { return s }
        }
        return nil
    }

    private static func listRunningProcesses() -> [RunningProcessMatch] {
        let own = ProcessInfo.processInfo.processIdentifier
        var byPID: [pid_t: String] = [:]
        for app in NSWorkspace.shared.runningApplications where app.processIdentifier != own {
            if let loc = app.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines), !loc.isEmpty {
                byPID[app.processIdentifier] = loc
            }
        }
        var buf = [pid_t](repeating: 0, count: 2048)
        let count = proc_listallpids(&buf, Int32(buf.count * MemoryLayout<pid_t>.size))
        if count > 0 {
            for pid in buf.prefix(min(Int(count), buf.count)) where pid > 0 && pid != own && byPID[pid] == nil {
                var nameBuf = [CChar](repeating: 0, count: 256)
                if proc_name(pid, &nameBuf, UInt32(nameBuf.count)) > 0 {
                    let s = String(decoding: nameBuf.prefix(while: { $0 != 0 }).map(UInt8.init), as: UTF8.self)
                    if !s.isEmpty { byPID[pid] = s }
                }
            }
        }
        return byPID.map { RunningProcessMatch(pid: $0.key, name: $0.value) }.sorted { $0.pid < $1.pid }
    }

    private static func runProcessWatchLoop(
        summary: WatchSummary,
        pid: pid_t,
        timeoutSeconds: Int,
        exitStream: AsyncStream<Void>
    ) async -> WatchEvent? {
        let result: WatchEventKind = await withTaskGroup(of: WatchEventKind?.self) { group in
            group.addTask {
                for await _ in exitStream {
                    return .triggered
                }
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
        guard let running = Apps.find(appName) else {
            return nil
        }
        if SafetyGate.isExcluded(bundleID: running.bundleIdentifier, appName: running.localizedName, excludedBundleIDs: excluded) {
            return WindowWatchSnapshot(
                appName: running.localizedName ?? appName,
                bundleID: running.bundleIdentifier,
                windowTitles: [],
                axText: "",
                axTableHash: nil,
                axAvailable: false
            )
        }
        let windows = WindowInspector.listWindows(appName: running.localizedName ?? appName, excludedBundleIDs: excluded)
        let titles = windows.map(\.title).filter { !$0.isEmpty }
        var axText = ""
        var axHash: String? = nil
        var axAvailable = false
        if AXPermission.trusted, let snap = AXSearch.captureTable(of: running, limit: 150) {
            axAvailable = true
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
            axTableHash: axHash,
            axAvailable: axAvailable
        )
    }

    private static func runWindowWatchLoop(
        summary: WatchSummary,
        appTarget: String,
        initial: WindowWatchSnapshot,
        condition: WatchCondition,
        pattern: String?,
        idleSeconds: Int,
        timeoutSeconds: Int,
        pollNanos: UInt64,
        excludedBundleIDs: [String],
        probe: @Sendable (_ app: String, _ excludedBundleIDs: [String]) -> WindowWatchSnapshot?
    ) async -> WatchEvent? {
        let deadline = Date().addingTimeInterval(TimeInterval(timeoutSeconds))
        let baselineTitleSet = Set(initial.windowTitles)
        var lastHash = initial.axAvailable ? initial.axTableHash : nil
        var stableSince: Date = Date()
        var sawPattern: Bool = {
            guard condition == .axDisappears, let pat = pattern, initial.axAvailable else { return false }
            return initial.axText.localizedCaseInsensitiveContains(pat)
        }()
        var consecutiveDisappearedChecks = 0
        var consecutiveNilProbes = 0

        while !Task.isCancelled && Date() < deadline {
            try? await Task.sleep(nanoseconds: pollNanos)
            guard !Task.isCancelled else { return nil }

            guard let snap = probe(appTarget, excludedBundleIDs) else {
                consecutiveNilProbes += 1
                if consecutiveNilProbes >= 2 {
                    return WatchEvent(
                        watch: summary,
                        kind: .failed,
                        detail: "Watched app '\(initial.appName)' is no longer running.",
                        carriesUntrustedContent: false
                    )
                }
                continue
            }
            consecutiveNilProbes = 0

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
                // Finding #7: Compare the set of titles so switching focus between two unchanged windows doesn't fire!
                let currentTitleSet = Set(snap.windowTitles)
                if !currentTitleSet.isEmpty && currentTitleSet != baselineTitleSet {
                    let changedTitle = currentTitleSet.subtracting(baselineTitleSet).sorted().first
                        ?? snap.windowTitles.first ?? ""
                    return WatchEvent(
                        watch: summary,
                        kind: .triggered,
                        detail: "\(snap.appName) window title changed to \"\(changedTitle)\".",
                        matchedValue: changedTitle,
                        carriesUntrustedContent: true
                    )
                }
            case .axContains:
                guard snap.axAvailable else { continue }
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
                // Finding #5: Never treat failed/unavailable AX read as "disappeared", and only fire
                // after the pattern has actually been seen at least once.
                guard snap.axAvailable, let pat = pattern else { continue }
                if snap.axText.localizedCaseInsensitiveContains(pat) {
                    sawPattern = true
                    consecutiveDisappearedChecks = 0
                } else if sawPattern {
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
                }
            case .axIdle:
                guard snap.axAvailable, let h = snap.axTableHash else { continue }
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
