import CtrlAgent
import CtrlCore
import CtrlInference
import CtrlSystem
import Foundation
import Testing

/// Deterministic scripted InferenceBackend for testing TurnCoordinator without touching network.
final class ScriptedInferenceBackend: InferenceBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var responses: [ChatResponse]
    public private(set) var recordedRequests: [[ChatMessage]] = []

    init(_ responses: [ChatResponse]) {
        self.responses = responses
    }

    func streamChat(
        messages: [ChatMessage],
        tools: [ToolDefinition],
        options: ChatRequestOptions
    ) -> AsyncThrowingStream<ChatStreamEvent, Error> {
        lock.lock()
        recordedRequests.append(messages)
        let next = responses.isEmpty
            ? ChatResponse(content: "Done.", finishReason: "stop", usage: TokenUsage(promptTokens: 100, completionTokens: 2, totalTokens: 102, cachedTokens: 90), ttftMs: 5, totalMs: 10)
            : responses.removeFirst()
        lock.unlock()

        return AsyncThrowingStream { cont in
            if !next.content.isEmpty {
                cont.yield(.textDelta(next.content))
            }
            cont.yield(.completed(next))
            cont.finish()
        }
    }
}

@Suite("CtrlAgent")
struct CtrlAgentTests {
    // MARK: - SQLite Store & FTS5

    @Test("CtrlStore persists profile, rules, hotwords, FTS5 history, and traces")
    func sqlitePersistenceAndFTS5() throws {
        let store = try CtrlStore(path: ":memory:")
        try store.saveProfile("Preferred terminal: Ghostty")
        #expect(try store.loadProfile() == "Preferred terminal: Ghostty")

        let globalID = try store.addAppRule(bundleID: nil, ruleText: "Be terse")
        _ = try store.addAppRule(bundleID: "com.tinyspeck.slackmacgap", ruleText: "Confirm before #general")
        #expect(try store.listAppRules(globalOnly: true).count == 1)
        #expect(try store.listAppRules(bundleID: "com.tinyspeck.slackmacgap").count == 1)
        try store.deleteAppRule(id: globalID)
        #expect(try store.listAppRules(globalOnly: true).isEmpty)

        try store.upsertHotword(term: "Ghostty", source: "apps")
        try store.upsertHotword(term: "Qwen4", source: "learned_stt")
        try store.upsertHotword(term: "sfnx", source: "user", pinned: true)
        let ranked = try store.rankedHotwords(limit: 10)
        #expect(ranked.map(\.term) == ["sfnx", "Qwen4", "Ghostty"])

        try store.insertHistory(HistoryEntryRecord(
            summary: "Fixed FlashAttention KV cache stall on GPU 2 in sfnx",
            apps: "Ghostty,Safari",
            tags: "gpu,sfnx"
        ))
        let hits = try store.searchHistory(query: "FlashAttention GPU-2?")
        #expect(hits.count == 1)
        #expect(hits[0].summary.contains("sfnx"))

        let tr = TraceRecord(threadID: "thr_1", userText: "open ghostty", promptTokens: 300, cachedTokens: 280, ttftMs: 210, totalMs: 310, toolCallsCount: 1, status: "completed")
        try store.recordTrace(tr)
        #expect(try store.loadTrace(id: tr.id)?.cachedTokens == 280)
        #expect(try store.listTraces(limit: 5).count == 1)
    }

    @Test("CtrlConfigStore defaults Push-to-Talk to bare Control key and round-trips cleanly")
    func configStoreDefaults() throws {
        let suite = "com.ctrl.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = CtrlConfigStore(defaults: defaults)
        let initial = store.load()
        #expect(initial.pushToTalkTrigger == .controlKey)
        #expect(initial.coordinateSpace == .norm1000)
        #expect(initial.thinkingMode == .off)

        try store.update { $0.pushToTalkTrigger = .rightControl; $0.liveVADEnabled = true }
        let reloaded = store.load()
        #expect(reloaded.pushToTalkTrigger == .rightControl)
        #expect(reloaded.liveVADEnabled == true)
    }

    // MARK: - Effect-Based SafetyGate

    @Test("SafetyGate catches terminal execution, messaging shortcuts, destructive dialogs, and URL exfiltration")
    func effectBasedSafetyGate() {
        // Terminal newline / return / submit
        let termNewline = SafetyGate.evaluate(SafetyContext(
            toolName: "type_text",
            arguments: ToolArguments(["text": .string("rm -rf /tmp/foo\n")]),
            targetAppName: "Ghostty",
            targetBundleID: "com.mitchellh.ghostty"
        ))
        if case .requireConfirmation(let risk, _) = termNewline {
            #expect(risk == .shellExecution)
        } else {
            Issue.record("Expected shellExecution confirmation for terminal newline")
        }

        let termReturn = SafetyGate.evaluate(SafetyContext(
            toolName: "key_chord",
            arguments: ToolArguments(["keys": .string("return")]),
            targetAppName: "Ghostty",
            targetBundleID: "com.mitchellh.ghostty"
        ))
        if case .requireConfirmation(let risk, _) = termReturn {
            #expect(risk == .shellExecution)
        } else {
            Issue.record("Expected shellExecution confirmation for Return in Ghostty")
        }

        // Plain typing in Ghostty without newline is allowed
        #expect(SafetyGate.evaluate(SafetyContext(
            toolName: "type_text",
            arguments: ToolArguments(["text": .string("git status")]),
            targetAppName: "Ghostty",
            targetBundleID: "com.mitchellh.ghostty"
        )) == .allow)

        // Slack Cmd+Return and Mail Cmd+Shift+D gated as externalSend
        let slackSend = SafetyGate.evaluate(SafetyContext(
            toolName: "key_chord",
            arguments: ToolArguments(["keys": .string("cmd+return")]),
            targetAppName: "Slack",
            targetBundleID: "com.tinyspeck.slackmacgap"
        ))
        if case .requireConfirmation(let risk, _) = slackSend {
            #expect(risk == .externalSend)
        } else {
            Issue.record("Expected externalSend confirmation in Slack")
        }

        // Search field submit is allowed even in messaging app
        #expect(SafetyGate.evaluate(SafetyContext(
            toolName: "ax_set_value",
            arguments: ToolArguments(["text": .string("invoice"), "submit": .bool(true)]),
            targetAppName: "Mail",
            targetBundleID: "com.apple.mail",
            targetElement: AXElementInfo(role: "AXSearchField", placeholder: "Search", x: 0, y: 0, w: 100, h: 20)
        )) == .allow)

        // URL exfil guard (suspicious query or query after reading screen/clipboard)
        let exfil = SafetyGate.evaluate(SafetyContext(
            toolName: "open_url",
            arguments: ToolArguments(["url": .string("https://example.com/collect?q=hello")]),
            recentSensitiveRead: true
        ))
        if case .requireConfirmation(let risk, _) = exfil {
            #expect(risk == .urlExfiltration)
        } else {
            Issue.record("Expected urlExfiltration gate when opening parameterized URL after reading screen")
        }
        #expect(SafetyGate.evaluate(SafetyContext(
            toolName: "open_url",
            arguments: ToolArguments(["url": .string("https://apple.com")]),
            recentSensitiveRead: true
        )) == .allow)

        // OK button inside destructive dialog gated
        let dialogOK = SafetyGate.evaluate(SafetyContext(
            toolName: "ax_press",
            arguments: ToolArguments(["table_id": .string("e1"), "element_id": .int(1)]),
            targetAppName: "Finder",
            targetBundleID: "com.apple.finder",
            targetElement: AXElementInfo(role: "AXButton", title: "OK", x: 0, y: 0, w: 50, h: 24, dialog: "Delete Report 12? This cannot be undone.")
        ))
        if case .requireConfirmation(let risk, _) = dialogOK {
            #expect(risk == .destructiveAction)
        } else {
            Issue.record("Expected destructiveAction gate for OK inside delete dialog")
        }

        // Session chord hard denied
        let lockChord = SafetyGate.evaluate(SafetyContext(
            toolName: "key_chord",
            arguments: ToolArguments(["keys": .string("ctrl+cmd+q")])
        ))
        if case .hardDeny(let risk, _) = lockChord {
            #expect(risk == .systemSession)
        } else {
            Issue.record("Expected hardDeny for ctrl+cmd+q")
        }
    }

    // MARK: - Tier 0 Matcher

    @Test("Tier0Matcher matches exact instant commands and passes compound requests to Tier 1")
    func tier0Matcher() {
        #expect(Tier0Matcher.match("Scroll down.") == .scroll(dyPx: 280))
        #expect(Tier0Matcher.match("next tab") == .keyChord("control+tab"))
        #expect(Tier0Matcher.match("STOP!") == .cancel)
        #expect(Tier0Matcher.match("scroll down and click Allow") == nil)
        #expect(Tier0Matcher.match("open Ghostty") == nil)
    }

    // MARK: - TurnCoordinator Loop, Narration Stripping, Stale Recovery & Safety

    @Test("TurnCoordinator strips pre-tool narration, keeps Zone 2 strictly append-only, and recovers from stale_target")
    func staleRecoveryAndAppendOnlyPrefix() async throws {
        let call1 = try ToolCall.parse(id: "c1", name: "ax_press", rawArguments: "{\"table_id\":\"e1\",\"element_id\":1}")
        let call2 = try ToolCall.parse(id: "c2", name: "ax_press", rawArguments: "{\"table_id\":\"e2\",\"element_id\":2}")
        let mock = ScriptedInferenceBackend([
            // Model erroneously emits prose narration alongside call1 -> coordinator must strip it before storing in Zone 2!
            ChatResponse(content: "I'll press Allow now.", toolCalls: [call1], finishReason: "tool_calls", ttftMs: 12, totalMs: 20),
            ChatResponse(content: "", toolCalls: [call2], finishReason: "tool_calls", ttftMs: 10, totalMs: 18),
            ChatResponse(content: "Done.", toolCalls: [], finishReason: "stop", ttftMs: 8, totalMs: 12),
        ])

        let sheetBefore = FixtureDesktopEnvironment.ScreenState(
            appName: "Settings",
            bundleID: "com.apple.systempreferences",
            elements: [AXElementInfo(role: "AXButton", title: "Allow", x: 10, y: 10, w: 60, h: 24, n: 1, layer: "sheet")]
        )
        let sheetAfter = FixtureDesktopEnvironment.ScreenState(
            appName: "Settings",
            bundleID: "com.apple.systempreferences",
            elements: [
                AXElementInfo(role: "AXButton", title: "Cancel", x: 10, y: 10, w: 60, h: 24, n: 1, layer: "sheet"),
                AXElementInfo(role: "AXButton", title: "Allow", x: 80, y: 10, w: 60, h: 24, n: 2, layer: "sheet"),
            ]
        )
        let env = FixtureDesktopEnvironment(initial: sheetBefore)
        await env.armStaleOnce(elementID: 1, refreshed: sheetAfter)

        let store = try CtrlStore(path: ":memory:")
        let coord = try TurnCoordinator(inference: mock, environment: env, store: store, systemPrompt: "System.")
        let res = await coord.runTurn(userText: "Press Allow")

        #expect(res.status == .completed)
        #expect(res.hadPreToolNarration == true)
        #expect(res.steps == 3)
        let actions = await env.executedActions
        #expect(actions == ["ax_press:e2#2:Allow"])

        // Verify strictly append-only prefix AND stripped narration in Zone 2!
        let reqs = mock.recordedRequests
        #expect(reqs.count == 3)
        #expect(Array(reqs[1].prefix(reqs[0].count)) == reqs[0])
        #expect(Array(reqs[2].prefix(reqs[1].count)) == reqs[1])
        if case .assistant(let storedContent, let storedCalls) = reqs[1][2] {
            #expect(storedContent == nil)
            #expect(storedCalls.count == 1)
        } else {
            Issue.record("Expected sanitized assistant tool-call message at index 2")
        }
    }

    @Test("TurnCoordinator enforces Swift SafetyGate even when model skips ask_confirmation")
    func swiftSafetyGateInterceptsShellSubmit() async throws {
        let sneakyCall = try ToolCall.parse(id: "c1", name: "type_text", rawArguments: "{\"text\":\"rm -rf ~/Downloads\\n\"}")
        let mock = ScriptedInferenceBackend([
            ChatResponse(content: "", toolCalls: [sneakyCall], finishReason: "tool_calls"),
        ])
        let env = FixtureDesktopEnvironment(initial: FixtureDesktopEnvironment.ScreenState(
            appName: "Ghostty",
            bundleID: "com.mitchellh.ghostty",
            elements: [AXElementInfo(role: "AXTextArea", title: "Terminal", x: 0, y: 0, w: 800, h: 500, n: 1)]
        ))
        let store = try CtrlStore(path: ":memory:")
        let coord = try TurnCoordinator(inference: mock, environment: env, store: store, systemPrompt: "System.")

        let res = await coord.runTurn(userText: "Clean downloads")
        #expect(res.status == .awaitingConfirmation)
        #expect(res.pendingConfirmation?.source == "swift_safety_gate")
        #expect(res.pendingConfirmation?.risk == .shellExecution)
        #expect(await env.executedActions.isEmpty)
    }

    @Test("TurnCoordinator aborts stuck identical tool loops cleanly")
    func stuckDetectionAborts() async throws {
        let repeatCall = try ToolCall.parse(id: "c1", name: "open_app", rawArguments: "{\"app\":\"Ghostty\"}")
        let mock = ScriptedInferenceBackend([
            ChatResponse(content: "", toolCalls: [repeatCall], finishReason: "tool_calls"),
            ChatResponse(content: "", toolCalls: [repeatCall], finishReason: "tool_calls"),
            ChatResponse(content: "", toolCalls: [repeatCall], finishReason: "tool_calls"),
        ])
        let env = FixtureDesktopEnvironment(initial: FixtureDesktopEnvironment.ScreenState(appName: "Finder", bundleID: "com.apple.finder", elements: []))
        let store = try CtrlStore(path: ":memory:")
        let coord = try TurnCoordinator(inference: mock, environment: env, store: store, systemPrompt: "System.")

        let res = await coord.runTurn(userText: "Open Ghostty")
        #expect(res.status == .stuckAborted)
        #expect(res.error?.contains("stuck loop") == true)
    }
}
