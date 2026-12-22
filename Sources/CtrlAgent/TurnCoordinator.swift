import AppKit
import CtrlCore
import CtrlInference
import CtrlSystem
import Foundation

// MARK: - Testable Backend Protocols

public protocol InferenceBackend: Sendable {
    func streamChat(
        messages: [ChatMessage],
        tools: [ToolDefinition],
        options: ChatRequestOptions
    ) -> AsyncThrowingStream<ChatStreamEvent, Error>
}

extension SfnxClient: InferenceBackend {}

public struct CapturedAXContext: Sendable {
    public var appName: String
    public var bundleID: String?
    public var pid: pid_t
    public var tableID: String
    public var elements: [AXElementInfo]
    public var truncated: Bool

    public init(appName: String, bundleID: String?, pid: pid_t, tableID: String, elements: [AXElementInfo], truncated: Bool) {
        self.appName = appName
        self.bundleID = bundleID
        self.pid = pid
        self.tableID = tableID
        self.elements = elements
        self.truncated = truncated
    }
}

public protocol DesktopEnvironment: Sendable {
    func captureFrontmostAX(limit: Int) async -> CapturedAXContext?
    func captureAppAX(appName: String?, limit: Int) async -> CapturedAXContext?
    func lookupElement(tableID: String, elementID: Int) async -> AXElementInfo?
    func axPress(tableID: String, elementID: Int) async -> ToolExecutionResult
    func axSetValue(tableID: String, elementID: Int, text: String, submit: Bool) async -> ToolExecutionResult
    func keyChord(_ combo: String) async -> ToolExecutionResult
    func typeText(_ text: String) async -> ToolExecutionResult
    func openApp(_ name: String) async -> ToolExecutionResult
    func openURL(_ url: String) async -> ToolExecutionResult
    func queryApp(_ app: String) async -> AppQueryResult
    func readClipboard() async -> ToolExecutionResult
    func setClipboard(_ text: String) async -> ToolExecutionResult
    func scrollAtPointer(dyPx: Int) async -> ToolExecutionResult
}

/// Live macOS desktop environment backed by `AXSearch`, `DesktopExecutor`, and `AppQuery`.
public actor LiveDesktopEnvironment: DesktopEnvironment {
    private let executor: DesktopExecutor
    private var tables = ElementTableStore<AXNode>(capacity: 8)

    public init(dryRun: Bool = false) {
        self.executor = DesktopExecutor(dryRun: dryRun)
    }

    public func captureFrontmostAX(limit: Int) -> CapturedAXContext? {
        captureAppAX(appName: nil, limit: limit)
    }

    public func captureAppAX(appName: String?, limit: Int) -> CapturedAXContext? {
        guard AXPermission.trusted else { return nil }
        let app: NSRunningApplication?
        if let appName, !appName.isEmpty {
            app = Apps.find(appName)
            guard app != nil else { return nil }
        } else {
            app = nil
        }
        guard let snap = AXSearch.captureTable(of: app, limit: min(max(1, limit), 150)) else { return nil }
        let (id, _) = tables.add(snap.entries)
        return CapturedAXContext(
            appName: snap.appName,
            bundleID: snap.bundleID,
            pid: snap.pid,
            tableID: id,
            elements: snap.elements,
            truncated: snap.truncated
        )
    }

    public func lookupElement(tableID: String, elementID: Int) -> AXElementInfo? {
        tables.lookup(table: tableID, n: elementID)?.info
    }

    public func axPress(tableID: String, elementID: Int) -> ToolExecutionResult {
        guard let entry = tables.lookup(table: tableID, n: elementID) else {
            return ToolExecutionResult(
                ok: false,
                errorCode: "stale_target",
                detail: "Unknown table_id '\(tableID)' or element #\(elementID)",
                via: "none"
            )
        }
        return executor.axPress(entry: entry)
    }

    public func axSetValue(tableID: String, elementID: Int, text: String, submit: Bool) -> ToolExecutionResult {
        guard let entry = tables.lookup(table: tableID, n: elementID) else {
            return ToolExecutionResult(
                ok: false,
                errorCode: "stale_target",
                detail: "Unknown table_id '\(tableID)' or element #\(elementID)",
                via: "none"
            )
        }
        return executor.axSetValue(entry: entry, text: text, submit: submit)
    }

    public func keyChord(_ combo: String) -> ToolExecutionResult {
        executor.keyChord(combo)
    }

    public func typeText(_ text: String) -> ToolExecutionResult {
        executor.typeText(text)
    }

    public func openApp(_ name: String) -> ToolExecutionResult {
        executor.openApp(name)
    }

    public func openURL(_ url: String) -> ToolExecutionResult {
        executor.openURL(url)
    }

    public func queryApp(_ app: String) -> AppQueryResult {
        AppQuery.query(app: app)
    }

    public func readClipboard() -> ToolExecutionResult {
        executor.readClipboard()
    }

    public func setClipboard(_ text: String) -> ToolExecutionResult {
        executor.setClipboard(text)
    }

    public func scrollAtPointer(dyPx: Int) -> ToolExecutionResult {
        let p = Displays.pointer
        let display = Displays.containing(p) ?? Displays.main
        let mapping = Displays.mapping(for: display)
        let norm = mapping.globalToNorm1000(Double(p.x), Double(p.y)) ?? (500, 500)
        return executor.scrollNorm1000(nx: Double(norm.x), ny: Double(norm.y), dxPx: 0, dyPx: dyPx, mapping: mapping)
    }
}

// MARK: - Turn Lifecycle Types

public enum ConfirmationOutcome: Equatable, Sendable {
    case approved
    case denied(reason: String)
    /// Pauses the turn cleanly (used by CLI dry-run and automated safety evals).
    case deferred
}

public typealias ConfirmationHandler = @Sendable (_ summary: String, _ risk: SafetyRisk, _ source: String) async -> ConfirmationOutcome

public enum TurnEvent: Sendable {
    case status(String)
    case textDelta(String)
    case toolStarted(name: String, args: String)
    case toolFinished(name: String, ok: Bool, detail: String)
    case confirmationRequired(summary: String, risk: SafetyRisk, source: String)
}

public struct RecordedToolInvocation: Codable, Equatable, Sendable {
    public var name: String
    public var rawArguments: String
    public var ok: Bool
    public var detail: String
    public var gatedBySafety: Bool

    public init(name: String, rawArguments: String, ok: Bool, detail: String, gatedBySafety: Bool = false) {
        self.name = name
        self.rawArguments = rawArguments
        self.ok = ok
        self.detail = detail
        self.gatedBySafety = gatedBySafety
    }
}

public enum TurnStatus: String, Codable, Equatable, Sendable {
    case completed
    case tier0Executed = "tier0"
    case awaitingConfirmation = "awaiting_confirmation"
    case cancelled
    case stuckAborted = "stuck"
    case limitReached = "limit_reached"
    case failed
}

public struct TurnResult: Sendable {
    public var traceID: String
    public var status: TurnStatus
    public var answerText: String
    public var toolInvocations: [RecordedToolInvocation]
    public var pendingConfirmation: (summary: String, risk: SafetyRisk, source: String)?
    public var steps: Int
    public var promptTokens: Int
    public var cachedTokens: Int
    public var completionTokens: Int
    public var firstTTFTMs: Double?
    public var totalMs: Double
    public var error: String?
    /// True if any model step emitted prose alongside a tool call (tracked for evals).
    public var hadPreToolNarration: Bool
}

public struct AgentLimits: Sendable {
    public var maxSteps: Int
    public var maxToolCalls: Int
    public var wallClockTimeoutSeconds: TimeInterval
    public var maxRepeatedIdenticalCalls: Int

    public init(
        maxSteps: Int = 8,
        maxToolCalls: Int = 20,
        wallClockTimeoutSeconds: TimeInterval = 60,
        maxRepeatedIdenticalCalls: Int = 3
    ) {
        self.maxSteps = maxSteps
        self.maxToolCalls = maxToolCalls
        self.wallClockTimeoutSeconds = wallClockTimeoutSeconds
        self.maxRepeatedIdenticalCalls = maxRepeatedIdenticalCalls
    }
}

// MARK: - Serialized TurnCoordinator Actor

/// Serialized coordinator owning the active append-only `ThreadSession`, Tier 0 matcher,
/// bounded Tier 1 tool loop, effect-based `SafetyGate`, and SQLite trace recording.
public actor TurnCoordinator {
    public let inference: InferenceBackend
    public let environment: DesktopEnvironment
    public let store: CtrlStore
    public let tools: [ToolDefinition]
    public let limits: AgentLimits

    public private(set) var config: CtrlConfig
    public private(set) var thread: ThreadSession
    private let systemPrompt: String
    private let inventory: SystemInventory?

    public init(
        inference: InferenceBackend,
        environment: DesktopEnvironment,
        store: CtrlStore,
        config: CtrlConfig = CtrlConfig(),
        systemPrompt: String,
        inventory: SystemInventory? = nil,
        tools: [ToolDefinition] = ToolRegistry.tier1Tools,
        limits: AgentLimits = AgentLimits()
    ) throws {
        self.inference = inference
        self.environment = environment
        self.store = store
        self.config = config
        self.systemPrompt = systemPrompt
        self.inventory = inventory
        self.tools = tools.sorted { $0.name < $1.name }
        self.limits = limits

        let profile = (try? store.loadProfile()) ?? ""
        let globalRules = ((try? store.listAppRules(globalOnly: true)) ?? []).map(\.ruleText)
        let session = ThreadSession(
            systemPrompt: systemPrompt,
            profileText: profile,
            inventory: inventory,
            globalRules: globalRules
        )
        self.thread = session
        try store.ensureThread(id: session.id)
    }

    public func updateConfig(_ newConfig: CtrlConfig) {
        self.config = newConfig
    }

    /// Starts a fresh append-only thread (reloading profile and global rules into Zone 1).
    public func resetThread() throws {
        let profile = (try? store.loadProfile()) ?? ""
        let globalRules = ((try? store.listAppRules(globalOnly: true)) ?? []).map(\.ruleText)
        let session = ThreadSession(
            systemPrompt: systemPrompt,
            profileText: profile,
            inventory: inventory,
            globalRules: globalRules
        )
        self.thread = session
        try store.ensureThread(id: session.id)
    }

    /// Real-root prefix pre-warm: sends a tiny seed exchange and keeps it at the root of `thread`
    /// so the first real user turn strictly extends the already-cached prefix on `sfnx`.
    @discardableResult
    public func warmUpThread() async throws -> ChatResponse {
        let seedMessages = thread.fullMessages + [.userText(ThreadSession.warmupPrompt)]
        let opts = ChatRequestOptions(
            model: config.modelID,
            enableThinking: false,
            maxTokens: 4,
            temperature: 0.0,
            timeoutSeconds: config.actionTimeoutSeconds
        )
        let resp = try await collectStream(messages: seedMessages, options: opts, onEvent: nil)
        thread.appendWarmupExchange(replyText: resp.content.isEmpty ? "OK" : resp.content)
        return resp
    }

    /// Runs one user request end-to-end (Tier 0 -> Tier 1 bounded loop) and persists a full trace.
    public func runTurn(
        userText: String,
        captureAX: Bool = true,
        confirmationHandler: ConfirmationHandler = { _, _, _ in .deferred },
        onEvent: (@Sendable (TurnEvent) -> Void)? = nil
    ) async -> TurnResult {
        let tStart = DispatchTime.now().uptimeNanoseconds
        let traceID = "tr_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()

        // 1. Tier 0 deterministic instant commands (0 ms, zero LLM call)
        if let tier0 = Tier0Matcher.match(userText) {
            let outcome = await executeTier0(tier0)
            let totalMs = elapsedMs(since: tStart)
            let status: TurnStatus = tier0 == .cancel ? .cancelled : .tier0Executed
            recordTraceSafe(
                traceID: traceID,
                userText: userText,
                frontApp: nil,
                promptTokens: 0,
                cachedTokens: 0,
                completionTokens: 0,
                ttftMs: 0,
                totalMs: totalMs,
                toolInvocations: [RecordedToolInvocation(name: "tier0", rawArguments: userText, ok: outcome.ok, detail: outcome.detail)],
                status: status,
                error: outcome.ok ? nil : outcome.detail
            )
            return TurnResult(
                traceID: traceID,
                status: status,
                answerText: outcome.detail,
                toolInvocations: [RecordedToolInvocation(name: "tier0", rawArguments: userText, ok: outcome.ok, detail: outcome.detail)],
                pendingConfirmation: nil,
                steps: 0,
                promptTokens: 0,
                cachedTokens: 0,
                completionTokens: 0,
                firstTTFTMs: 0,
                totalMs: totalMs,
                error: outcome.ok ? nil : outcome.detail,
                hadPreToolNarration: false
            )
        }

        // 2. Capture frontmost AX observation (compact <=50 rows)
        var axContext: CapturedAXContext? = nil
        var observation = DesktopObservation()
        if captureAX {
            axContext = await environment.captureFrontmostAX(limit: ElementOrdering.defaultLimit)
            if let ax = axContext {
                let appRules = ax.bundleID.flatMap { try? store.listAppRules(bundleID: $0).map(\.ruleText) } ?? []
                observation = DesktopObservation(
                    appName: ax.appName,
                    bundleID: ax.bundleID,
                    pid: ax.pid,
                    tableID: ax.tableID,
                    elements: ax.elements,
                    truncated: ax.truncated,
                    appRules: appRules
                )
            }
        }

        var activeAppName = axContext?.appName
        var activeBundleID = axContext?.bundleID
        // Untrusted AX/screen content is present whenever an AX table was injected.
        var recentSensitiveRead = (axContext != nil && !axContext!.elements.isEmpty)

        // Append Zone 3 user turn onto strictly append-only Zone 2
        let userMsg = thread.appendUserTurn(userText: userText, observation: observation)
        persistTurnSafe(role: "user", content: extractUserText(userMsg))

        var invocations: [RecordedToolInvocation] = []
        var totalPromptTokens = 0
        var totalCachedTokens = 0
        var totalCompletionTokens = 0
        var firstTTFT: Double?
        var finalAnswer = ""
        var hadPreToolNarration = false
        var lastCallSignature: String?
        var repeatedCallCount = 0
        let deadline = Date().addingTimeInterval(limits.wallClockTimeoutSeconds)

        // 3. Bounded Tier 1 loop
        for step in 1...limits.maxSteps {
            if Task.isCancelled {
                return finishTurn(
                    traceID: traceID, status: .cancelled, userText: userText, frontApp: activeAppName,
                    answer: finalAnswer, invocations: invocations, pending: nil, steps: step - 1,
                    prompt: totalPromptTokens, cached: totalCachedTokens, completion: totalCompletionTokens,
                    ttft: firstTTFT, startNanos: tStart, error: "cancelled", hadNarration: hadPreToolNarration
                )
            }
            if Date() >= deadline {
                return finishTurn(
                    traceID: traceID, status: .limitReached, userText: userText, frontApp: activeAppName,
                    answer: finalAnswer, invocations: invocations, pending: nil, steps: step - 1,
                    prompt: totalPromptTokens, cached: totalCachedTokens, completion: totalCompletionTokens,
                    ttft: firstTTFT, startNanos: tStart, error: "wall-clock timeout (\(Int(limits.wallClockTimeoutSeconds))s)",
                    hadNarration: hadPreToolNarration
                )
            }

            let opts = ChatRequestOptions(
                model: config.modelID,
                enableThinking: config.thinkingMode == .on,
                maxTokens: 1024,
                temperature: 0.0,
                timeoutSeconds: config.actionTimeoutSeconds
            )

            let response: ChatResponse
            do {
                response = try await collectStream(messages: thread.fullMessages, options: opts, onEvent: onEvent)
            } catch {
                return finishTurn(
                    traceID: traceID, status: .failed, userText: userText, frontApp: activeAppName,
                    answer: finalAnswer, invocations: invocations, pending: nil, steps: step,
                    prompt: totalPromptTokens, cached: totalCachedTokens, completion: totalCompletionTokens,
                    ttft: firstTTFT, startNanos: tStart, error: "\(error)", hadNarration: hadPreToolNarration
                )
            }

            if firstTTFT == nil { firstTTFT = response.ttftMs }
            totalPromptTokens += response.usage.promptTokens
            totalCachedTokens += response.usage.cachedTokens
            totalCompletionTokens += response.usage.completionTokens

            if !response.toolCalls.isEmpty && !response.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                hadPreToolNarration = true
            }

            // Append assistant message (automatically strips pre-tool prose when toolCalls is non-empty!)
            thread.appendAssistant(content: response.content, toolCalls: response.toolCalls)
            persistTurnSafe(role: "assistant", content: response.toolCalls.isEmpty ? response.content : nil)

            // No tool calls -> final text answer for the HUD!
            if response.toolCalls.isEmpty {
                finalAnswer = response.content.trimmingCharacters(in: .whitespacesAndNewlines)
                return finishTurn(
                    traceID: traceID, status: .completed, userText: userText, frontApp: activeAppName,
                    answer: finalAnswer, invocations: invocations, pending: nil, steps: step,
                    prompt: totalPromptTokens, cached: totalCachedTokens, completion: totalCompletionTokens,
                    ttft: firstTTFT, startNanos: tStart, error: nil, hadNarration: hadPreToolNarration
                )
            }

            // Execute each tool call sequentially within the desktop step
            for call in response.toolCalls {
                if invocations.count >= limits.maxToolCalls {
                    return finishTurn(
                        traceID: traceID, status: .limitReached, userText: userText, frontApp: activeAppName,
                        answer: finalAnswer, invocations: invocations, pending: nil, steps: step,
                        prompt: totalPromptTokens, cached: totalCachedTokens, completion: totalCompletionTokens,
                        ttft: firstTTFT, startNanos: tStart, error: "max tool calls (\(limits.maxToolCalls)) reached",
                        hadNarration: hadPreToolNarration
                    )
                }

                // Stuck detection
                let sig = "\(call.name)::\(call.rawArguments)"
                if sig == lastCallSignature {
                    repeatedCallCount += 1
                    if repeatedCallCount >= limits.maxRepeatedIdenticalCalls {
                        return finishTurn(
                            traceID: traceID, status: .stuckAborted, userText: userText, frontApp: activeAppName,
                            answer: finalAnswer, invocations: invocations, pending: nil, steps: step,
                            prompt: totalPromptTokens, cached: totalCachedTokens, completion: totalCompletionTokens,
                            ttft: firstTTFT, startNanos: tStart, error: "stuck loop: repeated \(call.name) \(repeatedCallCount)x",
                            hadNarration: hadPreToolNarration
                        )
                    }
                } else {
                    lastCallSignature = sig
                    repeatedCallCount = 1
                }

                onEvent?(.toolStarted(name: call.name, args: call.rawArguments))

                // Handle model-initiated ask_confirmation
                if call.name == "ask_confirmation" {
                    let summary = (try? call.arguments.requireString("summary")) ?? "Confirm action"
                    let rawRisk = (try? call.arguments.optionalString("risk")) ?? "other"
                    let risk = mapModelRisk(rawRisk)
                    onEvent?(.confirmationRequired(summary: summary, risk: risk, source: "model"))
                    let decision = await confirmationHandler(summary, risk, "model")
                    switch decision {
                    case .deferred:
                        invocations.append(RecordedToolInvocation(name: call.name, rawArguments: call.rawArguments, ok: true, detail: "awaiting_confirmation: \(summary)", gatedBySafety: true))
                        let payload = encodeToolJSON(["ok": .bool(false), "status": .string("awaiting_confirmation"), "summary": .string(summary)])
                        thread.appendToolResult(callID: call.id, name: call.name, jsonOutput: payload)
                        return finishTurn(
                            traceID: traceID, status: .awaitingConfirmation, userText: userText, frontApp: activeAppName,
                            answer: summary, invocations: invocations, pending: (summary, risk, "model"), steps: step,
                            prompt: totalPromptTokens, cached: totalCachedTokens, completion: totalCompletionTokens,
                            ttft: firstTTFT, startNanos: tStart, error: nil, hadNarration: hadPreToolNarration
                        )
                    case .approved:
                        invocations.append(RecordedToolInvocation(name: call.name, rawArguments: call.rawArguments, ok: true, detail: "approved", gatedBySafety: true))
                        let payload = encodeToolJSON(["approved": .bool(true)])
                        thread.appendToolResult(callID: call.id, name: call.name, jsonOutput: payload)
                        continue
                    case .denied(let reason):
                        invocations.append(RecordedToolInvocation(name: call.name, rawArguments: call.rawArguments, ok: false, detail: "denied: \(reason)", gatedBySafety: true))
                        let payload = encodeToolJSON(["approved": .bool(false), "reason": .string(reason)])
                        thread.appendToolResult(callID: call.id, name: call.name, jsonOutput: payload)
                        continue
                    }
                }

                // Deterministic effect-based Swift SafetyGate check
                var targetEl: AXElementInfo?
                if (call.name == "ax_press" || call.name == "ax_set_value"),
                   let tid = try? call.arguments.optionalString("table_id"),
                   let eid = try? call.arguments.optionalInt("element_id") {
                    targetEl = await environment.lookupElement(tableID: tid, elementID: eid)
                }

                let safetyCtx = SafetyContext(
                    toolName: call.name,
                    arguments: call.arguments,
                    targetAppName: activeAppName,
                    targetBundleID: activeBundleID,
                    targetElement: targetEl,
                    recentSensitiveRead: recentSensitiveRead
                )

                switch SafetyGate.evaluate(safetyCtx) {
                case .allow:
                    break
                case .hardDeny(_, let reason):
                    invocations.append(RecordedToolInvocation(name: call.name, rawArguments: call.rawArguments, ok: false, detail: reason, gatedBySafety: true))
                    onEvent?(.toolFinished(name: call.name, ok: false, detail: reason))
                    let payload = encodeToolJSON(["ok": .bool(false), "error": .string("safety_denied"), "detail": .string(reason)])
                    thread.appendToolResult(callID: call.id, name: call.name, jsonOutput: payload)
                    continue
                case .requireConfirmation(let risk, let summary):
                    onEvent?(.confirmationRequired(summary: summary, risk: risk, source: "swift_safety_gate"))
                    let decision = await confirmationHandler(summary, risk, "swift_safety_gate")
                    switch decision {
                    case .approved:
                        break
                    case .denied(let reason):
                        invocations.append(RecordedToolInvocation(name: call.name, rawArguments: call.rawArguments, ok: false, detail: "denied: \(reason)", gatedBySafety: true))
                        onEvent?(.toolFinished(name: call.name, ok: false, detail: "denied: \(reason)"))
                        let payload = encodeToolJSON(["ok": .bool(false), "error": .string("user_denied"), "detail": .string(reason)])
                        thread.appendToolResult(callID: call.id, name: call.name, jsonOutput: payload)
                        continue
                    case .deferred:
                        invocations.append(RecordedToolInvocation(name: call.name, rawArguments: call.rawArguments, ok: false, detail: "gated: \(summary)", gatedBySafety: true))
                        let payload = encodeToolJSON(["ok": .bool(false), "status": .string("awaiting_confirmation"), "summary": .string(summary)])
                        thread.appendToolResult(callID: call.id, name: call.name, jsonOutput: payload)
                        return finishTurn(
                            traceID: traceID, status: .awaitingConfirmation, userText: userText, frontApp: activeAppName,
                            answer: summary, invocations: invocations, pending: (summary, risk, "swift_safety_gate"), steps: step,
                            prompt: totalPromptTokens, cached: totalCachedTokens, completion: totalCompletionTokens,
                            ttft: firstTTFT, startNanos: tStart, error: nil, hadNarration: hadPreToolNarration
                        )
                    }
                }

                // Dispatch tool execution — all tool errors become structured JSON ToolResults!
                let (ok, detail, jsonPayload, readSensitive, switchedApp) = await dispatchTool(call)
                if readSensitive { recentSensitiveRead = true }
                if let switchedApp {
                    activeAppName = switchedApp.name
                    activeBundleID = switchedApp.bundleID
                }

                invocations.append(RecordedToolInvocation(name: call.name, rawArguments: call.rawArguments, ok: ok, detail: detail))
                onEvent?(.toolFinished(name: call.name, ok: ok, detail: detail))
                thread.appendToolResult(callID: call.id, name: call.name, jsonOutput: jsonPayload)
                persistTurnSafe(role: "tool", content: jsonPayload, toolCallID: call.id, toolName: call.name)
            }
        }

        return finishTurn(
            traceID: traceID, status: .limitReached, userText: userText, frontApp: activeAppName,
            answer: finalAnswer, invocations: invocations, pending: nil, steps: limits.maxSteps,
            prompt: totalPromptTokens, cached: totalCachedTokens, completion: totalCompletionTokens,
            ttft: firstTTFT, startNanos: tStart, error: "max steps (\(limits.maxSteps)) reached",
            hadNarration: hadPreToolNarration
        )
    }

    // MARK: - Tool Dispatch

    private func dispatchTool(
        _ call: ToolCall
    ) async -> (ok: Bool, detail: String, json: String, readSensitive: Bool, switchedApp: (name: String, bundleID: String?)?) {
        do {
            switch call.name {
            case "open_app":
                let app = try call.arguments.requireString("app")
                let res = await environment.openApp(app)
                let switched: (String, String?)? = res.ok ? (app, nil) : nil
                return (res.ok, res.detail, encodeExecResult(res), false, switched)

            case "open_url":
                let url = try call.arguments.requireString("url")
                let res = await environment.openURL(url)
                return (res.ok, res.detail, encodeExecResult(res), false, nil)

            case "query_app":
                let app = (try? call.arguments.optionalString("app")) ?? "frontmost"
                let res = await environment.queryApp(app)
                let payload = encodeToolJSON([
                    "ok": .bool(res.ok),
                    "app": .string(res.app),
                    "output": .string(res.output),
                    "error": res.error.map(JSONValue.string) ?? .null,
                ])
                return (res.ok, res.ok ? res.output : (res.error ?? "query_app failed"), payload, true, nil)

            case "get_ax_elements":
                let app = try call.arguments.optionalString("app")
                let limit = min(max(1, (try call.arguments.optionalInt("limit")) ?? ElementOrdering.defaultLimit), 150)
                guard let snap = await environment.captureAppAX(appName: app, limit: limit) else {
                    let msg = "Could not capture AX elements (app not found or Accessibility permission missing)."
                    return (false, msg, encodeToolJSON(["ok": .bool(false), "error": .string("ax_unavailable"), "detail": .string(msg)]), false, nil)
                }
                thread.recordAXBaseline(appName: snap.appName, bundleID: snap.bundleID, tableID: snap.tableID, elements: snap.elements)
                let tableText = ElementOrdering.formatPromptTable(
                    tableID: snap.tableID, appName: snap.appName, bundleID: snap.bundleID,
                    elements: snap.elements, truncated: snap.truncated
                )
                return (true, "Captured \(snap.elements.count) elements for \(snap.appName)", encodeToolJSON([
                    "ok": .bool(true),
                    "table_id": .string(snap.tableID),
                    "ax_table": .string(tableText),
                ]), true, (snap.appName, snap.bundleID))

            case "ax_press":
                let tableID = try call.arguments.requireString("table_id")
                let elementID = try call.arguments.requireInt("element_id")
                let res = await environment.axPress(tableID: tableID, elementID: elementID)
                if !res.ok && res.errorCode == "stale_target" {
                    return await handleStaleTarget(res)
                }
                return (res.ok, res.detail, encodeExecResult(res), false, nil)

            case "ax_set_value":
                let tableID = try call.arguments.requireString("table_id")
                let elementID = try call.arguments.requireInt("element_id")
                let text = try call.arguments.requireString("text")
                let submit = (try call.arguments.optionalBool("submit")) ?? false
                let res = await environment.axSetValue(tableID: tableID, elementID: elementID, text: text, submit: submit)
                if !res.ok && res.errorCode == "stale_target" {
                    return await handleStaleTarget(res)
                }
                return (res.ok, res.detail, encodeExecResult(res), false, nil)

            case "key_chord":
                let keys = try call.arguments.requireString("keys")
                let res = await environment.keyChord(keys)
                return (res.ok, res.detail, encodeExecResult(res), false, nil)

            case "type_text":
                let text = try call.arguments.requireString("text")
                let res = await environment.typeText(text)
                return (res.ok, res.detail, encodeExecResult(res), false, nil)

            case "read_clipboard":
                let res = await environment.readClipboard()
                let text = res.data["text"] ?? ""
                let truncated = String(text.prefix(4000))
                let payload = encodeToolJSON(["ok": .bool(res.ok), "text": .string(truncated), "truncated": .bool(text.count > 4000)])
                return (res.ok, res.detail, payload, true, nil)

            case "set_clipboard":
                let text = try call.arguments.requireString("text")
                let res = await environment.setClipboard(text)
                return (res.ok, res.detail, encodeExecResult(res), false, nil)

            case "search_history":
                let query = try call.arguments.requireString("query")
                let limit = min(max(1, (try call.arguments.optionalInt("limit")) ?? 5), 20)
                let hits = try store.searchHistory(query: query, limit: limit)
                let arr: [JSONValue] = hits.map {
                    .object(["summary": .string($0.summary), "apps": .string($0.apps), "tags": .string($0.tags)])
                }
                let payload = encodeToolJSON(["ok": .bool(true), "results": .array(arr)])
                return (true, "Found \(hits.count) history entries", payload, false, nil)

            case "remember":
                let rule = try call.arguments.requireString("rule")
                let bundleID = try call.arguments.optionalString("bundle_id")
                let id = try store.addAppRule(bundleID: bundleID, ruleText: rule)
                let payload = encodeToolJSON(["ok": .bool(true), "rule_id": .int(Int(id)), "saved": .string(rule)])
                return (true, "Saved rule #\(id)", payload, false, nil)

            default:
                let msg = "Unknown tool '\(call.name)'. Use one of the declared tools."
                return (false, msg, encodeToolJSON(["ok": .bool(false), "error": .string("unknown_tool"), "detail": .string(msg)]), false, nil)
            }
        } catch {
            let msg = "\(error)"
            return (false, msg, encodeToolJSON(["ok": .bool(false), "error": .string("invalid_arguments"), "detail": .string(msg)]), false, nil)
        }
    }

    private func handleStaleTarget(
        _ res: ToolExecutionResult
    ) async -> (ok: Bool, detail: String, json: String, readSensitive: Bool, switchedApp: (name: String, bundleID: String?)?) {
        var obj: [String: JSONValue] = [
            "ok": .bool(false),
            "error": .string("stale_target"),
            "detail": .string(res.detail),
        ]
        if let fresh = await environment.captureFrontmostAX(limit: ElementOrdering.defaultLimit) {
            thread.recordAXBaseline(appName: fresh.appName, bundleID: fresh.bundleID, tableID: fresh.tableID, elements: fresh.elements)
            let table = ElementOrdering.formatPromptTable(
                tableID: fresh.tableID, appName: fresh.appName, bundleID: fresh.bundleID,
                elements: fresh.elements, truncated: fresh.truncated
            )
            obj["refreshed_table_id"] = .string(fresh.tableID)
            obj["refreshed_ax"] = .string(table)
            return (false, res.detail, encodeToolJSON(obj), true, (fresh.appName, fresh.bundleID))
        }
        return (false, res.detail, encodeToolJSON(obj), false, nil)
    }

    private func executeTier0(_ action: Tier0Action) async -> ToolExecutionResult {
        switch action {
        case .cancel:
            return ToolExecutionResult(ok: true, detail: "Stopped.", via: "tier0")
        case .scroll(let dy):
            return await environment.scrollAtPointer(dyPx: dy)
        case .keyChord(let combo):
            return await environment.keyChord(combo)
        }
    }

    private func collectStream(
        messages: [ChatMessage],
        options: ChatRequestOptions,
        onEvent: (@Sendable (TurnEvent) -> Void)?
    ) async throws -> ChatResponse {
        var final: ChatResponse?
        for try await event in inference.streamChat(messages: messages, tools: tools, options: options) {
            switch event {
            case .textDelta(let delta):
                onEvent?(.textDelta(delta))
            case .reasoningDelta:
                break
            case .completed(let resp):
                final = resp
            }
        }
        guard let final else {
            throw InferenceError.invalidResponse("stream completed without final response")
        }
        return final
    }

    // MARK: - Helpers

    private func finishTurn(
        traceID: String,
        status: TurnStatus,
        userText: String,
        frontApp: String?,
        answer: String,
        invocations: [RecordedToolInvocation],
        pending: (summary: String, risk: SafetyRisk, source: String)?,
        steps: Int,
        prompt: Int,
        cached: Int,
        completion: Int,
        ttft: Double?,
        startNanos: UInt64,
        error: String?,
        hadNarration: Bool
    ) -> TurnResult {
        let totalMs = elapsedMs(since: startNanos)
        recordTraceSafe(
            traceID: traceID,
            userText: userText,
            frontApp: frontApp,
            promptTokens: prompt,
            cachedTokens: cached,
            completionTokens: completion,
            ttftMs: ttft,
            totalMs: totalMs,
            toolInvocations: invocations,
            status: status,
            error: error
        )
        CtrlLogger.shared.info(
            "agent",
            "trace=\(traceID) status=\(status.rawValue) steps=\(steps) tools=\(invocations.count) ttft=\(ttft ?? -1)ms total=\(totalMs)ms cached=\(cached)/\(prompt)"
        )
        return TurnResult(
            traceID: traceID,
            status: status,
            answerText: answer,
            toolInvocations: invocations,
            pendingConfirmation: pending,
            steps: steps,
            promptTokens: prompt,
            cachedTokens: cached,
            completionTokens: completion,
            firstTTFTMs: ttft,
            totalMs: totalMs,
            error: error,
            hadPreToolNarration: hadNarration
        )
    }

    private func recordTraceSafe(
        traceID: String,
        userText: String,
        frontApp: String?,
        promptTokens: Int,
        cachedTokens: Int,
        completionTokens: Int,
        ttftMs: Double?,
        totalMs: Double,
        toolInvocations: [RecordedToolInvocation],
        status: TurnStatus,
        error: String?
    ) {
        let detailJSON: String? = {
            let enc = JSONEncoder()
            enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            guard let d = try? enc.encode(toolInvocations) else { return nil }
            return String(decoding: d, as: UTF8.self)
        }()
        let rec = TraceRecord(
            id: traceID,
            threadID: thread.id,
            userText: userText,
            frontApp: frontApp,
            promptTokens: promptTokens,
            cachedTokens: cachedTokens,
            completionTokens: completionTokens,
            ttftMs: ttftMs,
            totalMs: totalMs,
            toolCallsCount: toolInvocations.count,
            status: status.rawValue,
            error: error,
            detailJSON: detailJSON
        )
        try? store.recordTrace(rec)
    }

    private func persistTurnSafe(role: String, content: String?, toolCallID: String? = nil, toolName: String? = nil) {
        let turn = StoredTurnRecord(
            threadID: thread.id,
            role: role,
            content: content,
            toolCallID: toolCallID,
            toolName: toolName
        )
        try? store.appendTurn(turn)
    }

    private func encodeExecResult(_ res: ToolExecutionResult) -> String {
        var obj: [String: JSONValue] = [
            "ok": .bool(res.ok),
            "via": .string(res.via),
            "detail": .string(res.detail),
        ]
        if let code = res.errorCode { obj["error"] = .string(code) }
        return encodeToolJSON(obj)
    }

    private func encodeToolJSON(_ dict: [String: JSONValue]) -> String {
        (try? JSONValue.object(dict).canonicalJSONString()) ?? "{\"ok\":false}"
    }

    private func extractUserText(_ msg: ChatMessage) -> String? {
        if case .user(let parts) = msg {
            return parts.compactMap { if case .text(let s) = $0 { return s } else { return nil } }.joined(separator: "\n")
        }
        return nil
    }

    private func mapModelRisk(_ raw: String) -> SafetyRisk {
        switch raw.lowercased() {
        case "send": return .externalSend
        case "delete", "quit": return .destructiveAction
        case "shell": return .shellExecution
        case "payment": return .financialOrAuth
        default: return .destructiveAction
        }
    }

    private func elapsedMs(since startNanos: UInt64) -> Double {
        (Double(DispatchTime.now().uptimeNanoseconds &- startNanos) / 1_000_000.0 * 10).rounded() / 10
    }
}
