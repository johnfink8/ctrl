import CtrlCore
import CtrlInference
import CtrlSystem
import Foundation

/// What a tool call produced: the JSON the model reads, and what the turn that receives it has to take note of.
struct DispatchOutcome: Sendable {
    var ok: Bool
    var detail: String
    var json: String
    var readSensitive: Bool = false
    var readUntrustedScreen: Bool = false
    var observedURLs: Set<String> = []
    var clipboardRead: String? = nil
    var redactDiskPersistence: Bool = false
    var axTableHash: String? = nil
    /// The screen table in `json`, which later turns are described against once the model has it.
    var axBaseline: CapturedAXContext? = nil
    var reusedScreenshot: Bool = false
    var visionAttachment: (shotID: String, jpeg: Data, caption: String, frameHash: String)? = nil
    var haltTurnAction: SessionControlAction? = nil
    /// The job this call became. `json` then only says that it is still running.
    var backgroundID: String? = nil
}

/// Tool calls that took too long to wait for. They carry on here while the agent does something else, and it gets their
/// results when they are done.
public actor BackgroundWork {
    /// More commands than this at once are refused.
    static let commandLimit = 8

    public struct Job: Equatable, Sendable {
        public let id: String
        public let tool: String
        /// The command, or the call's arguments, on one line.
        public let what: String
        public let started: Date
        /// Done, and waiting to be handed to the agent.
        public let isFinished: Bool
        /// Bytes a command has printed so far, and when it last did.
        var printed = 0
        var lastPrinted: Date?
    }

    struct Result: Sendable {
        let job: Job
        let seconds: Int
        let outcome: DispatchOutcome

        /// How the model gets to see it. Output cannot close the block early and pass itself off as something else.
        var block: String {
            func contained(_ text: String) -> String { text.replacingOccurrences(of: "</", with: "<\\/") }
            return """
            <background_result id="\(job.id)" tool="\(job.tool)" seconds="\(seconds)">
            \(contained(String(job.what.prefix(200))))
            \(contained(outcome.json))
            </background_result>
            """
        }
    }

    private struct Entry {
        let id: String
        let call: ToolCall
        let started: Date
        let task: Task<DispatchOutcome, Never>
        /// Only commands have it.
        let output: CommandOutput?
        var outcome: DispatchOutcome?
        var ended: Date?
        /// The agent hears about it with the next request instead of being woken for it.
        var canWait = false

        var job: Job {
            Job(
                id: id, tool: call.name, what: BackgroundWork.describe(call), started: started, isFinished: outcome != nil,
                printed: output?.printed ?? 0, lastPrinted: output?.lastPrinted
            )
        }
    }

    private var entries: [Entry] = []
    /// What the current turn was given, in case it has to be given again.
    private var handedOver: [Entry] = []
    /// The number of the last job.
    private(set) var lastID = 0

    /// Fires whenever `jobs` may have changed.
    public nonisolated let changes: AsyncStream<Void>
    private let changed: AsyncStream<Void>.Continuation

    public init() {
        (changes, changed) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    deinit { changed.finish() }

    // MARK: - What There Is

    /// Everything running, and everything finished that the agent is to be woken for. Oldest first.
    public var jobs: [Job] { entries.filter { !($0.canWait && $0.outcome != nil) }.map(\.job) }

    /// Everything whose result is not in the conversation yet.
    var unreported: [Job] { entries.map(\.job) }

    public func isRunning(anyOf ids: [String]) -> Bool {
        entries.contains { ids.contains($0.id) && $0.outcome == nil }
    }

    /// The job that is already doing exactly this.
    func running(_ call: ToolCall) -> Job? {
        entries.first { $0.outcome == nil && $0.call.name == call.name && $0.call.rawArguments == call.rawArguments }?.job
    }

    var runningCommands: Int { entries.count { $0.outcome == nil && $0.call.name == "run_command" } }

    /// Hands out only IDs after this one.
    func continueIDs(after id: Int) { lastID = max(lastID, id) }

    // MARK: - Running and Handing Over

    func adopt(_ task: Task<DispatchOutcome, Never>, call: ToolCall, started: Date, output: CommandOutput? = nil) -> String {
        lastID += 1
        let id = "b\(lastID)"
        entries.append(Entry(id: id, call: call, started: started, task: task, output: output))
        CtrlLogger.shared.info("background", "\(id) \(call.name) moved to the background")
        changed.yield()
        Task { finished(id, await task.value) }
        return id
    }

    private func finished(_ id: String, _ outcome: DispatchOutcome) {
        guard let index = entries.firstIndex(where: { $0.id == id && $0.outcome == nil }) else { return }
        entries[index].outcome = outcome
        let ended = Date()
        entries[index].ended = ended
        let seconds = String(format: "%.1f", ended.timeIntervalSince(entries[index].started))
        CtrlLogger.shared.info("background", "\(id) \(entries[index].call.name) finished after \(seconds)s ok=\(outcome.ok)")
        changed.yield()
    }

    /// Results nobody has been given yet. The caller must put them in the conversation, or call `putBack`.
    func takeFinished(startingTurn: Bool) -> [Result] {
        if startingTurn { handedOver.removeAll() }
        let done = entries.filter { $0.outcome != nil }
        guard !done.isEmpty else { return [] }
        entries.removeAll { $0.outcome != nil }
        handedOver += done
        changed.yield()
        return done.compactMap { entry in
            guard let outcome = entry.outcome, let ended = entry.ended else { return nil }
            return Result(job: entry.job, seconds: max(0, Int(ended.timeIntervalSince(entry.started).rounded())), outcome: outcome)
        }
    }

    /// The turn that took results ended before it could act on them.
    public func putBack() {
        guard !handedOver.isEmpty else { return }
        entries.insert(contentsOf: handedOver, at: 0)
        handedOver.removeAll()
        changed.yield()
    }

    /// Finished work no longer wakes the agent. It gets the results with its next request.
    public func holdResults() {
        for index in entries.indices where entries[index].outcome != nil { entries[index].canWait = true }
        changed.yield()
    }

    // MARK: - Looking and Stopping

    /// What a running command has printed since the last look. The command carries on.
    func look(at id: String) -> (job: Job, output: CommandOutput?)? {
        entries.first { $0.id == id }.map { ($0.job, $0.output) }
    }

    /// The user stopped it. The agent is told with its next request.
    @discardableResult
    public func cancel(_ id: String) -> Job? {
        guard let index = entries.firstIndex(where: { $0.id == id && !$0.canWait }) else { return nil }
        let job = entries[index].job
        entries[index].canWait = true
        if entries[index].outcome == nil {
            entries[index].task.cancel()
            let detail = "The user stopped this before it finished."
            entries[index].outcome = DispatchOutcome(
                ok: false, detail: detail, json: #"{"cancelled":true,"detail":"\#(detail)","ok":false}"#
            )
            entries[index].ended = Date()
            CtrlLogger.shared.info("background", "\(id) \(job.tool) stopped by the user")
        }
        changed.yield()
        return job
    }

    @discardableResult
    public func cancelAll() -> [Job] { jobs.compactMap { cancel($0.id) } }

    /// The agent stopped it, so there is nothing left to tell it. Work that has already finished is left to be handed over.
    func cancelForAgent(_ id: String) -> Job? {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return nil }
        let job = entries[index].job
        guard !job.isFinished else { return job }
        entries[index].task.cancel()
        entries.remove(at: index)
        CtrlLogger.shared.info("background", "\(id) \(job.tool) stopped by ctrl")
        changed.yield()
        return job
    }

    // MARK: - Describing

    static func describe(_ call: ToolCall) -> String {
        let text = call.name == "run_command" ? (try? call.arguments.requireString("command")) ?? call.rawArguments : call.rawArguments
        return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

extension BackgroundWork.Job {
    /// For the `Background:` part of a request's header.
    func headerText(now: Date = Date()) -> String {
        "\(id) \(tool) (\(progress(now: now))): \(what.prefix(90))"
    }

    func progress(now: Date = Date()) -> String {
        var parts = ["running \(Self.time(since: started, now: now))"]
        if tool == "run_command" {
            parts.append(lastPrinted.map { "printed \(printed) bytes, the last \(Self.time(since: $0, now: now)) ago" } ?? "nothing printed yet")
        }
        return parts.joined(separator: ", ")
    }

    private static func time(since start: Date, now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(start)))
        if seconds < 120 { return "\(seconds)s" }
        return seconds < 7200 ? "\(seconds / 60)m" : "\(seconds / 3600)h \(seconds % 3600 / 60)m"
    }
}

extension Task where Failure == Never {
    /// The value, or nil if it takes longer than `seconds` or the caller is cancelled first. The task itself carries on.
    func value(within seconds: Double) async -> Success? {
        let (answers, answer) = AsyncStream.makeStream(of: Success?.self)
        Task<Void, Never> { answer.yield(await self.value) }
        let timer = Task<Void, Never> {
            try? await Task<Never, Never>.sleep(for: .seconds(seconds))
            answer.yield(nil)
        }
        defer { timer.cancel() }
        for await first in answers { return first }
        return nil
    }
}
