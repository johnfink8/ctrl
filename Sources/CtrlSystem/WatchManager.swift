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
    /// The moment a timer goes off, instead of `delaySeconds`.
    public var at: Date?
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
        at: Date? = nil,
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
        self.at = at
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
    /// When a timer goes off, or when a watch gives up. A watch without one waits until it happens.
    public var expiresAt: Double?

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
        expiresAt: Double? = nil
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

    func toStoredRecord(_ baseline: WatchBaseline) throws -> StoredWatchRecord {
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
            expiresAt: expiresAt,
            baseline: String(decoding: try JSONEncoder().encode(baseline), as: UTF8.self)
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

/// How things stood when a watch was set: what it compares with, also after a restart.
struct WatchBaseline: Codable, Equatable, Sendable {
    var file: FileState?
    /// The names in a folder watched for new files.
    var entries: [String]?
    var pid: Int32?
    var processName: String?
    /// The app as the agent named it.
    var app: String?
    var idleSeconds: Int?
    var windowTitles: [String]?
    /// Whether the text a watch waits to see disappear has been there.
    var sawPattern: Bool?

    struct FileState: Codable, Equatable, Sendable {
        var size: UInt64
        var modified: Double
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
    public var restored: [WatchSummary] = []
    /// What came true, or could no longer be waited for, while ctrl was closed.
    public var events: [WatchEvent] = []
}

public enum WatchError: Error, CustomStringConvertible, Equatable, Sendable {
    case invalidArguments(String)
    case notFound(String)
    case excludedApp(String)
    case targetNotFound(String)

    public var description: String {
        switch self {
        case .invalidArguments(let msg): return "Invalid watch arguments: \(msg)"
        case .notFound(let id): return "No active watch with id '\(id)'."
        case .excludedApp(let app): return "Refused watch targeting Excluded App '\(app)'."
        case .targetNotFound(let msg): return msg
        }
    }
}

/// Pure-Swift, event-driven background monitoring subsystem (zero LLM tokens while waiting).
///
/// Supports:
/// - `timer`: goes off at a moment on the wall clock
/// - `file`: kernel `DispatchSourceFileSystemObject` + rename-safe quiescing stat/stream fallback (`exists`, `changed`, `new_file`, `contains`)
/// - `process`: kernel kqueue `DispatchSourceProcess` `.exit` event (`exits`) with unambiguous exact/substring matching
/// - `window`: lightweight deterministic AX / CGWindowList check (`title_contains`, `title_changes`, `ax_contains`, `ax_disappears`, `ax_idle`)
///
/// Every watch is saved in SQLite and carries on after a restart.
public actor WatchManager {
    public static let defaultIdleSeconds = 6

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
        /// Whether `axText` is all there is, as opposed to what the app gave in the time and rows allowed.
        public var complete: Bool

        public init(
            appName: String,
            bundleID: String?,
            windowTitles: [String],
            axText: String,
            axTableHash: String? = nil,
            axAvailable: Bool = true,
            complete: Bool = true
        ) {
            self.appName = appName
            self.bundleID = bundleID
            self.windowTitles = windowTitles
            self.axText = axText
            self.axTableHash = axTableHash
            self.axAvailable = axAvailable
            self.complete = complete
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

    /// Validates watch arguments and Excluded Apps without starting any OS resources.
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
        if let timeout = req.timeoutSeconds, timeout < 1 {
            throw WatchError.invalidArguments("timeout_seconds must be at least 1 (got \(timeout)). Leave it out to wait for as long as it takes.")
        }
        if let idle = req.idleSeconds, idle < 1 {
            throw WatchError.invalidArguments("idle_seconds must be at least 1 (got \(idle)).")
        }

        switch req.kind {
        case .timer:
            if let cond = req.condition, cond != .elapsed {
                throw WatchError.invalidArguments("timer watch condition must be elapsed (or omitted).")
            }
            switch (req.delaySeconds, req.at) {
            case (let delay?, nil):
                guard delay >= 1 else { throw WatchError.invalidArguments("delay_seconds must be at least 1 (got \(delay)).") }
            case (nil, let at?):
                guard at > Date() else {
                    throw WatchError.invalidArguments("\(WatchTime.text(at)) has passed; it is now \(WatchTime.text(Date())).")
                }
            default:
                throw WatchError.invalidArguments("a timer needs either delay_seconds or at.")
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
        let condition = try Self.validateSchema(
            req,
            excludedBundleIDs: excludedBundleIDs,
            resolvedTargetBundleID: resolvedTargetBundleID
        )
        func trimmed(_ text: String?) -> String? {
            let text = text?.trimmingCharacters(in: .whitespacesAndNewlines)
            return text?.isEmpty == false ? text : nil
        }
        let now = Date().timeIntervalSince1970
        var summary = WatchSummary(
            id: "w_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8).lowercased(),
            kind: req.kind,
            condition: condition,
            label: trimmed(req.label) ?? "",
            pattern: req.kind == .file || req.kind == .window ? trimmed(req.pattern) : nil,
            wakeup: req.wakeup,
            onTrigger: trimmed(req.onTrigger),
            createdInUntrustedThread: req.createdInUntrustedThread,
            createdAt: now,
            expiresAt: req.timeoutSeconds.map { now + Double($0) }
        )
        let target = trimmed(req.target) ?? ""
        var baseline = WatchBaseline()

        switch req.kind {
        case .timer:
            summary.expiresAt = req.at?.timeIntervalSince1970 ?? now + Double(req.delaySeconds!)

        case .file:
            let path = URL(fileURLWithPath: (target as NSString).expandingTildeInPath).standardizedFileURL.path
            summary.target = path
            let fm = FileManager.default
            var isDir: ObjCBool = false
            let exists = fm.fileExists(atPath: path, isDirectory: &isDir)
            if condition == .exists && exists {
                throw WatchError.invalidArguments("File '\(path)' already exists; use condition=\"changed\" to watch for modifications.")
            }
            if condition == .changed && !exists {
                throw WatchError.targetNotFound("File '\(path)' does not exist for changed watch (use condition=\"exists\" for files not yet created).")
            }
            if condition == .newFile {
                guard exists && isDir.boolValue else {
                    throw WatchError.targetNotFound("Directory '\(path)' does not exist for new_file watch.")
                }
                do {
                    baseline.entries = try fm.contentsOfDirectory(atPath: path)
                } catch {
                    throw WatchError.targetNotFound("Directory '\(path)' cannot be listed: \(error.localizedDescription)")
                }
            }
            baseline.file = Self.fileState(atPath: path)

        case .process:
            let match = try Self.resolveProcessTarget(target)
            summary.target = "\(match.name) (pid \(match.pid))"
            baseline.pid = match.pid
            baseline.processName = match.name

        case .window:
            guard let initial = (windowProbe ?? Self.defaultWindowProbe)(target, excludedBundleIDs) else {
                throw WatchError.targetNotFound("App '\(target)' is not currently running.")
            }
            if SafetyGate.isExcluded(bundleID: initial.bundleID, appName: initial.appName, excludedBundleIDs: excludedBundleIDs) {
                throw WatchError.excludedApp(initial.appName)
            }
            if [.axContains, .axDisappears, .axIdle].contains(condition) && !initial.axAvailable {
                throw WatchError.invalidArguments("Cannot read Accessibility UI for '\(initial.appName)' (grant Accessibility permission or use title_contains/title_changes).")
            }
            summary.target = initial.appName
            baseline.app = target
            baseline.windowTitles = initial.windowTitles
            baseline.idleSeconds = req.idleSeconds ?? Self.defaultIdleSeconds
            if condition == .axDisappears, let pattern = summary.pattern {
                let seen = initial.axText.localizedCaseInsensitiveContains(pattern)
                baseline.sawPattern = seen
                if !seen {
                    summary.warning = "'\(pattern)' is not currently visible in \(initial.appName); this watch will wait until '\(pattern)' appears and then disappears."
                }
            }
        }

        start(summary, baseline, excludedBundleIDs: excludedBundleIDs)
        persistWatchSafe(summary, baseline)
        return summary
    }

    private func start(_ summary: WatchSummary, _ baseline: WatchBaseline, excludedBundleIDs: [String]) {
        switch summary.kind {
        case .timer: startTimer(summary)
        case .file: startFileWatch(summary, baseline)
        case .process: startProcessWatch(summary, pid: baseline.pid ?? 0)
        case .window: startWindowWatch(summary, baseline, excludedBundleIDs: excludedBundleIDs)
        }
    }

    private static func deadline(of summary: WatchSummary) -> Date {
        summary.expiresAt.map { Date(timeIntervalSince1970: $0) } ?? .distantFuture
    }

    private static func timedOut(_ summary: WatchSummary) -> WatchEvent {
        let waited = Int(((summary.expiresAt ?? summary.createdAt) - summary.createdAt).rounded())
        return WatchEvent(
            watch: summary, kind: .timedOut,
            detail: "Gave up waiting after \(formatDuration(waited)): \(summary.label)."
        )
    }

    /// Waits by the wall clock, checking it now and then, so that a paused machine or a corrected clock does not make
    /// it late.
    private static func sleep(until date: Date) async throws {
        while case let left = date.timeIntervalSinceNow, left > 0 {
            try await Task.sleep(for: .seconds(min(left, 30)))
        }
    }

    private func startTimer(_ summary: WatchSummary) {
        let due = Self.deadline(of: summary)
        let task = Task { [weak self] in
            do { try await Self.sleep(until: due) } catch { return }
            let length = Int((due.timeIntervalSince1970 - summary.createdAt).rounded())
            await self?.emitAndFinish(
                id: summary.id,
                event: WatchEvent(
                    watch: summary, kind: .triggered,
                    detail: "Timer finished: \(summary.label) (\(Self.formatDuration(length)))."
                )
            )
        }
        active[summary.id] = ActiveWatch(summary: summary, task: task, cleanup: {})
    }

    private func startFileWatch(_ summary: WatchSummary, _ baseline: WatchBaseline) {
        let path = summary.target ?? ""
        let poll = filePollIntervalNanos
        let settle = fileSettleIntervalNanos
        let (signals, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        wake.yield()

        let source = DispatchSourceBox()
        let exists = FileManager.default.fileExists(atPath: path)
        let fd = Darwin.open(exists ? path : (path as NSString).deletingLastPathComponent, O_EVTONLY)
        if fd >= 0 {
            let events = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .rename, .extend, .attrib, .delete, .link],
                queue: DispatchQueue.global(qos: .utility)
            )
            events.setEventHandler { wake.yield() }
            events.setCancelHandler { Darwin.close(fd) }
            source.store(events)
            events.resume()
        }
        let ticker = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: poll)
                wake.yield()
            }
        }
        let task = Task { [weak self] in
            if let event = await Self.watchFile(summary, path: path, baseline: baseline, settleNanos: settle, signals: signals) {
                await self?.emitAndFinish(id: summary.id, event: event)
            }
        }
        active[summary.id] = ActiveWatch(summary: summary, task: task, cleanup: {
            ticker.cancel()
            wake.finish()
            source.cancel()
        })
    }

    private func startProcessWatch(_ summary: WatchSummary, pid: pid_t) {
        let source = DispatchSourceBox()
        let (exits, exited) = AsyncStream<Void>.makeStream()
        let events = DispatchSource.makeProcessSource(
            identifier: pid, eventMask: .exit, queue: DispatchQueue.global(qos: .utility)
        )
        events.setEventHandler {
            exited.yield()
            exited.finish()
        }
        source.store(events)
        events.resume()
        // It may have ended before the source was there to see it.
        if Darwin.kill(pid, 0) != 0 && errno == ESRCH {
            exited.yield()
            exited.finish()
        }

        let task = Task { [weak self] in
            if let event = await Self.watchProcess(summary, pid: pid, exits: exits) {
                await self?.emitAndFinish(id: summary.id, event: event)
            }
        }
        active[summary.id] = ActiveWatch(summary: summary, task: task, cleanup: {
            exited.finish()
            source.cancel()
        })
    }

    private func startWindowWatch(_ summary: WatchSummary, _ baseline: WatchBaseline, excludedBundleIDs: [String]) {
        let poll = windowPollIntervalNanos
        let probe = windowProbe ?? Self.defaultWindowProbe
        let task = Task { [weak self] in
            let event = await Self.watchWindow(
                summary, baseline: baseline, pollNanos: poll, excludedBundleIDs: excludedBundleIDs, probe: probe,
                onPatternSeen: { [weak self] in
                    var baseline = baseline
                    baseline.sawPattern = true
                    await self?.saveIfActive(summary, baseline)
                }
            )
            if let event { await self?.emitAndFinish(id: summary.id, event: event) }
        }
        active[summary.id] = ActiveWatch(summary: summary, task: task, cleanup: {})
    }

    /// Carries on with the watches that were active when ctrl last stopped, and reports what happened in between.
    public func restorePersistedWatches(excludedBundleIDs: [String] = []) -> WatchRestoreReport {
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
                CtrlLogger.shared.error("watch", "Dropped saved watch \(row.id) (\(row.label)): unknown kind \(row.kind)/\(row.condition)/\(row.wakeup)")
                deletePersistedWatchSafe(id: row.id)
                continue
            }
            let baseline = Self.baseline(of: row)
            if let event = Self.event(whileClosed: summary, baseline) {
                deletePersistedWatchSafe(id: summary.id)
                report.events.append(event)
            } else {
                start(summary, baseline ?? WatchBaseline(), excludedBundleIDs: excludedBundleIDs)
                report.restored.append(summary)
            }
        }
        return report
    }

    private static func baseline(of row: StoredWatchRecord) -> WatchBaseline? {
        guard let json = row.baseline else { return nil }
        do {
            return try JSONDecoder().decode(WatchBaseline.self, from: Data(json.utf8))
        } catch {
            CtrlLogger.shared.error("watch", "Could not read what watch \(row.id) compares with: \(error)")
            return nil
        }
    }

    /// What ended the watch while nobody was looking, or nil if it can go on.
    private static func event(whileClosed summary: WatchSummary, _ baseline: WatchBaseline?) -> WatchEvent? {
        if summary.kind == .timer {
            guard deadline(of: summary) <= Date() else { return nil }
            return WatchEvent(watch: summary, kind: .triggered, detail: "Timer finished while ctrl was closed: \(summary.label).")
        }
        guard let baseline else {
            return WatchEvent(
                watch: summary, kind: .failed,
                detail: "Stopped watching when ctrl restarted: \(summary.label)."
            )
        }
        guard summary.kind == .process, let pid = baseline.pid else { return nil }
        let running = try? resolveProcessTarget("\(pid)")
        guard running?.name != baseline.processName else { return nil }
        return WatchEvent(
            watch: summary, kind: .triggered,
            detail: "Process exited while ctrl was closed: \(summary.target ?? "pid \(pid)").",
            matchedValue: "\(pid)"
        )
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
    /// so they carry on at the next launch.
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

    private func saveIfActive(_ summary: WatchSummary, _ baseline: WatchBaseline) {
        if active[summary.id] != nil { persistWatchSafe(summary, baseline) }
    }

    private func persistWatchSafe(_ summary: WatchSummary, _ baseline: WatchBaseline) {
        guard let store else { return }
        do {
            try store.upsertWatch(summary.toStoredRecord(baseline))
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

    /// Nil if there is no such file.
    private static func fileState(atPath path: String) -> WatchBaseline.FileState? {
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: resolved) else { return nil }
        return .init(
            size: (attrs[.size] as? NSNumber)?.uint64Value ?? 0,
            modified: (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        )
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

    /// Waits until the file has stopped growing, or for ten seconds or so if it does not. Nil if it is gone by then, as
    /// temporary files are.
    private static func settleFile(atPath path: String, settleNanos: UInt64) async -> WatchBaseline.FileState? {
        guard var last = fileState(atPath: path) else { return nil }
        var stableChecks = 0
        for _ in 0..<40 {
            try? await Task.sleep(nanoseconds: settleNanos)
            guard !Task.isCancelled, let state = fileState(atPath: path) else { return nil }
            stableChecks = state == last ? stableChecks + 1 : 0
            if stableChecks >= 2 { return state }
            last = state
        }
        return last
    }

    private static func watchFile(
        _ summary: WatchSummary, path: String, baseline: WatchBaseline, settleNanos: UInt64, signals: AsyncStream<Void>
    ) async -> WatchEvent? {
        let deadline = deadline(of: summary)
        let pattern = summary.pattern
        let known = Set(baseline.entries ?? [])
        let scanner = IncrementalContainsScanner(path: path, pattern: pattern ?? "", initialOffset: baseline.file?.size ?? 0)
        var missingSince: Date?

        func triggered(_ detail: String, _ match: String) -> WatchEvent {
            WatchEvent(watch: summary, kind: .triggered, detail: detail, matchedValue: match, carriesUntrustedContent: true)
        }
        /// Many programs save a file by replacing it, so one that is missing for a moment is not gone.
        func isGone() -> Bool {
            guard !FileManager.default.fileExists(atPath: path) else {
                missingSince = nil
                return false
            }
            let since = missingSince ?? Date()
            missingSince = since
            return Date().timeIntervalSince(since) * 1_000_000_000 >= Double(settleNanos) * 20
        }
        func check() async -> WatchEvent? {
            switch summary.condition {
            case .exists:
                guard let file = await settleFile(atPath: path, settleNanos: settleNanos) else { return nil }
                return triggered("File appeared: \(path) (\(file.size) bytes).", path)
            case .changed:
                if isGone() { return triggered("File was deleted: \(path).", path) }
                guard let now = fileState(atPath: path), now != baseline.file,
                      let file = await settleFile(atPath: path, settleNanos: settleNanos) else { return nil }
                return triggered("File changed: \(path) (\(file.size) bytes).", path)
            case .newFile:
                if isGone() {
                    return WatchEvent(watch: summary, kind: .failed, detail: "The watched folder is gone: \(path).")
                }
                let entries = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
                for name in entries.sorted() where !known.contains(name) && !name.hasPrefix(".") {
                    if let pattern, !matchesSimplePattern(name: name, pattern: pattern) { continue }
                    let file = (path as NSString).appendingPathComponent(name)
                    if let settled = await settleFile(atPath: file, settleNanos: settleNanos) {
                        return triggered("New file detected: \(file) (\(settled.size) bytes).", file)
                    }
                }
                return nil
            case .contains:
                guard let pattern, scanner.scanAppendedBytes() else { return nil }
                return triggered("File '\(path)' matched pattern '\(pattern)'.", path)
            default:
                return nil
            }
        }

        for await _ in signals {
            let event = await check()
            guard !Task.isCancelled else { return nil }
            if let event { return event }
            if Date() >= deadline { return timedOut(summary) }
        }
        return nil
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

    private static func watchProcess(_ summary: WatchSummary, pid: pid_t, exits: AsyncStream<Void>) async -> WatchEvent? {
        let deadline = deadline(of: summary)
        return await withTaskGroup(of: WatchEvent?.self) { group in
            group.addTask {
                for await _ in exits {
                    return WatchEvent(
                        watch: summary, kind: .triggered,
                        detail: "Process exited: \(summary.target ?? "pid \(pid)").",
                        matchedValue: "\(pid)"
                    )
                }
                return nil
            }
            group.addTask {
                do { try await sleep(until: deadline) } catch { return nil }
                return timedOut(summary)
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return Task.isCancelled ? nil : first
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
        var complete = false
        if AXPermission.trusted, let snap = AXSearch.captureTable(of: running, limit: 1000, deadlineSeconds: 2) {
            axAvailable = true
            complete = !snap.truncated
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
            axAvailable: axAvailable,
            complete: complete
        )
    }

    private static func watchWindow(
        _ summary: WatchSummary,
        baseline: WatchBaseline,
        pollNanos: UInt64,
        excludedBundleIDs: [String],
        probe: @Sendable (_ app: String, _ excludedBundleIDs: [String]) -> WindowWatchSnapshot?,
        onPatternSeen: @Sendable () async -> Void
    ) async -> WatchEvent? {
        let deadline = deadline(of: summary)
        let condition = summary.condition
        let pattern = summary.pattern
        let app = summary.target ?? ""
        let idleSeconds = baseline.idleSeconds ?? defaultIdleSeconds
        let baselineTitleSet = Set(baseline.windowTitles ?? [])
        var lastHash: String?
        var stableSince = Date()
        var sawPattern = baseline.sawPattern ?? false
        var consecutiveDisappearedChecks = 0
        var consecutiveNilProbes = 0
        var wait = pollNanos

        while !Task.isCancelled {
            if Date() >= deadline { return timedOut(summary) }
            try? await Task.sleep(nanoseconds: wait)
            guard !Task.isCancelled else { return nil }

            // Reading a slow app also slows the app down, so it is left alone for most of the time.
            let started = DispatchTime.now().uptimeNanoseconds
            let snapshot = probe(baseline.app ?? app, excludedBundleIDs)
            wait = max(pollNanos, (DispatchTime.now().uptimeNanoseconds &- started) * 4)
            guard let snap = snapshot else {
                consecutiveNilProbes += 1
                if consecutiveNilProbes >= 2 {
                    return WatchEvent(
                        watch: summary,
                        kind: .failed,
                        detail: "Watched app '\(app)' is no longer running.",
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
                    if !sawPattern { await onPatternSeen() }
                    sawPattern = true
                    consecutiveDisappearedChecks = 0
                } else if sawPattern {
                    consecutiveDisappearedChecks += 1
                    if consecutiveDisappearedChecks >= (snap.complete ? 2 : 5) {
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

        return nil
    }

    static func formatDuration(_ seconds: Int) -> String {
        let units = [("d", 86_400), ("h", 3_600), ("m", 60), ("s", 1)]
        var left = max(0, seconds)
        var parts: [String] = []
        for (unit, size) in units where left >= size {
            parts.append("\(left / size)\(unit)")
            left %= size
        }
        return parts.isEmpty ? "0s" : parts.prefix(2).joined(separator: " ")
    }
}

/// Moments as the agent writes and reads them: in this Mac's time zone, to the minute.
public enum WatchTime {
    private static let written = Date.ISO8601FormatStyle(timeZone: .current).year().month().day()
        .dateTimeSeparator(.space).time(includingFractionalSeconds: false)

    public static func text(_ date: Date) -> String { String(date.formatted(written).dropLast(3)) }

    /// Reads "2026-12-25 09:00", with a T, seconds or a time zone if given, or "09:00" for the next time it is nine.
    public static func date(_ text: String, now: Date = Date()) throws -> Date {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let match = text.wholeMatch(of: #/(\d{1,2}):(\d{2})/#), let hour = Int(match.1), let minute = Int(match.2),
           let next = Calendar.current.nextDate(after: now, matching: DateComponents(hour: hour, minute: minute, second: 0), matchingPolicy: .nextTime) {
            return next
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        for format in ["yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mmXXXXX", "yyyy-MM-dd'T'HH:mm:ssXXXXX"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: text.replacing(" ", with: "T", maxReplacements: 1)) { return date }
        }
        throw WatchError.invalidArguments("at must look like \"\(self.text(now.addingTimeInterval(3600)))\" or \"09:00\" (got \"\(text)\").")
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
